#!/usr/bin/env bash
# Run a headless OpenAI Codex CLI code review with a strict JSON pass/fail verdict
# and stateful multi-round convergence (incremental delta re-review, no repeats, round cap).
#
# Exit codes:
#   0  Review approved (approved == true and blocking_issues is empty)
#   1  Changes requested (blocking issues found; more rounds remain)
#   2  Usage, environment, git, or Codex execution error
#   3  Round cap reached (blocking issues remain at max rounds — step back or escalate)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCHEMA_PATH="${SKILL_DIR}/resources/review-schema.json"

SCOPE="uncommitted"
BASE_BRANCH=""
TASK_CONTEXT=""
MODEL=""
EFFORT="${CODEX_REVIEW_EFFORT:-medium}"
MAX_DIFF_BYTES=60000
MAX_REVIEW_MD_BYTES=12000
MAX_ROUNDS="${CODEX_REVIEW_MAX_ROUNDS:-3}"
IGNORE_USER_CONFIG=1
OUT_FILE=""
USE_LOCK=1
USE_STATE=1
RESET_STATE=0
VERBOSE=0
WRITE_STAMP=0
LOCK_TIMEOUT=600
DISMISSED_NOTES=()

usage() {
  cat <<'EOF'
Usage: codex-review.sh [OPTIONS]

Run a read-only, non-interactive Codex CLI code review and output a strict JSON verdict.
Automatically tracks rounds per worktree/branch in .git/codex-review-state/ so follow-up
rounds perform delta-only re-review with prior findings and enforce a round cap.

Scope options (choose at most one; default: --uncommitted):
  --uncommitted         Review staged, unstaged, and untracked changes vs HEAD
  --staged              Review only staged changes (git diff --cached)
  --base <branch>       Review branch diff (<branch>...HEAD) plus uncommitted changes

Review & convergence options:
  --task <text>         Subtask description / acceptance criteria for Codex to verify
  --dismissed <text>    Verified false positive or declined finding (repeatable; carried
                        across rounds so Codex does not repeat it)
  --max-rounds <n>      Maximum review rounds before capping (default: 3)
  --reset               Clear saved round state and start fresh at round 1
  --no-state            Run stateless single-shot review (always round 1)
  --model <model>       Override the Codex model (defaults to Codex CLI default)
  --effort <level>      Reasoning effort: minimal, low, medium (default), high, xhigh
  --use-user-config     Load ~/.codex/config.toml (MCPs/plugins); skipped by default to save tokens
  --out <file>          Also write the JSON verdict to <file>
  --stamp               Write approved diff hash to .git/codex-review-approved on pass
  --no-lock             Skip cross-worker serialization lock (not recommended in swarms)
  --verbose             Stream Codex progress logs to stderr
  -h, --help            Show this help message

Exit codes:
  0  Approved (ready to commit; session state cleared)
  1  Changes requested (blocking issues found; fix and re-run)
  2  Error (missing CLI/auth, empty diff, no changes since prior round, or Codex failure)
  3  Round cap reached (blocking issues still open at max rounds — step back or escalate)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --uncommitted)
      SCOPE="uncommitted"
      shift
      ;;
    --staged)
      SCOPE="staged"
      shift
      ;;
    --base)
      [[ $# -ge 2 ]] || { echo "Error: --base requires a branch argument" >&2; exit 2; }
      SCOPE="base"
      BASE_BRANCH="$2"
      shift 2
      ;;
    --task)
      [[ $# -ge 2 ]] || { echo "Error: --task requires a text argument" >&2; exit 2; }
      TASK_CONTEXT="$2"
      shift 2
      ;;
    --dismissed)
      [[ $# -ge 2 ]] || { echo "Error: --dismissed requires a text argument" >&2; exit 2; }
      DISMISSED_NOTES+=("$2")
      shift 2
      ;;
    --max-rounds)
      [[ $# -ge 2 ]] || { echo "Error: --max-rounds requires a positive integer" >&2; exit 2; }
      MAX_ROUNDS="$2"
      shift 2
      ;;
    --reset)
      RESET_STATE=1
      shift
      ;;
    --no-state)
      USE_STATE=0
      shift
      ;;
    --model)
      [[ $# -ge 2 ]] || { echo "Error: --model requires a model name" >&2; exit 2; }
      MODEL="$2"
      shift 2
      ;;
    --effort)
      [[ $# -ge 2 ]] || { echo "Error: --effort requires a level (minimal|low|medium|high|xhigh)" >&2; exit 2; }
      EFFORT="$2"
      shift 2
      ;;
    --use-user-config)
      IGNORE_USER_CONFIG=0
      shift
      ;;
    --out)
      [[ $# -ge 2 ]] || { echo "Error: --out requires a file path" >&2; exit 2; }
      OUT_FILE="$2"
      shift 2
      ;;
    --stamp)
      WRITE_STAMP=1
      shift
      ;;
    --no-lock)
      USE_LOCK=0
      shift
      ;;
    --verbose)
      VERBOSE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown argument '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$EFFORT" in
  minimal|low|medium|high|xhigh)
    ;;
  *)
    echo "Error: invalid effort '$EFFORT' (expected minimal, low, medium, high, or xhigh)" >&2
    exit 2
    ;;
esac

if ! [[ "$MAX_ROUNDS" =~ ^[1-9][0-9]*$ ]]; then
  echo "Error: invalid --max-rounds '$MAX_ROUNDS' (expected positive integer)" >&2
  exit 2
fi

# --- Preflight checks ---

if ! command -v codex >/dev/null 2>&1; then
  echo "Error: 'codex' CLI not found on PATH. Install @openai/codex and run 'codex login'." >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "Error: 'python3' is required to parse the Codex JSON verdict." >&2
  exit 2
fi

if [[ ! -f "$SCHEMA_PATH" ]]; then
  echo "Error: schema file missing at $SCHEMA_PATH" >&2
  exit 2
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Error: current directory is not inside a git repository." >&2
  exit 2
fi

if ! codex login status >/dev/null 2>&1; then
  echo "Error: Codex CLI is not authenticated. Run 'codex login' first." >&2
  exit 2
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
GIT_DIR="$(cd "$(git rev-parse --git-dir)" && pwd)"
STATE_DIR="${GIT_DIR}/codex-review-state"

# Ensure there are actual changes to review
has_changes() {
  case "$SCOPE" in
    staged)
      ! git diff --cached --quiet
      ;;
    uncommitted)
      if ! git diff --quiet || ! git diff --cached --quiet; then
        return 0
      fi
      [[ -n "$(git ls-files --others --exclude-standard)" ]]
      ;;
    base)
      if ! git rev-parse --verify "$BASE_BRANCH" >/dev/null 2>&1; then
        echo "Error: base branch '$BASE_BRANCH' does not exist." >&2
        exit 2
      fi
      if ! git diff --quiet "${BASE_BRANCH}...HEAD" || ! git diff --quiet || ! git diff --cached --quiet; then
        return 0
      fi
      [[ -n "$(git ls-files --others --exclude-standard)" ]]
      ;;
  esac
}

if ! has_changes; then
  echo "Error: no changes found to review for scope '$SCOPE'." >&2
  exit 2
fi

# --- Temp files & cross-worker lock ---

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codex-review.XXXXXX")"
VERDICT_FILE="${TMP_DIR}/verdict.json"
LOG_FILE="${TMP_DIR}/codex.log"
PROMPT_FILE="${TMP_DIR}/prompt.txt"
PREPARED_META="${TMP_DIR}/prepared.json"
NEW_SNAPSHOT="${TMP_DIR}/snapshot.json"
DISMISSED_FILE="${TMP_DIR}/dismissed.json"
LOCK_DIR="${TMPDIR:-/tmp}/codex-review-gate.lock"
LOCK_ACQUIRED=0

cleanup() {
  if [[ "$LOCK_ACQUIRED" -eq 1 ]]; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

acquire_lock() {
  local waited=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    # Clear stale lock if owning PID is no longer alive
    if [[ -f "${LOCK_DIR}/pid" ]]; then
      local owner_pid
      owner_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
      if [[ -n "$owner_pid" ]] && ! kill -0 "$owner_pid" 2>/dev/null; then
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        continue
      fi
    fi
    if [[ "$waited" -ge "$LOCK_TIMEOUT" ]]; then
      echo "Error: timed out waiting for Codex review lock (${LOCK_DIR})." >&2
      exit 2
    fi
    sleep 1
    waited=$((waited + 1))
  done
  echo "$$" > "${LOCK_DIR}/pid"
  LOCK_ACQUIRED=1
}

if [[ "$USE_LOCK" -eq 1 ]]; then
  acquire_lock
fi

# Serialize --dismissed args safely to JSON
python3 - "$DISMISSED_FILE" "${DISMISSED_NOTES[@]+"${DISMISSED_NOTES[@]}"}" <<'PY'
import json
import sys

out_path = sys.argv[1]
notes = [arg.strip() for arg in sys.argv[2:] if arg.strip()]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(notes, fh)
PY

if [[ "$USE_STATE" -eq 1 && "$RESET_STATE" -eq 1 ]]; then
  rm -rf "$STATE_DIR"
fi

# --- Prepare review context, round state, delta diff, and reviewer prompt ---

set +e
python3 - \
  "$REPO_ROOT" \
  "$STATE_DIR" \
  "$SCOPE" \
  "$BASE_BRANCH" \
  "$TASK_CONTEXT" \
  "$MAX_DIFF_BYTES" \
  "$MAX_REVIEW_MD_BYTES" \
  "$MAX_ROUNDS" \
  "$USE_STATE" \
  "$DISMISSED_FILE" \
  "$PROMPT_FILE" \
  "$NEW_SNAPSHOT" \
  "$PREPARED_META" <<'PY'
import difflib
import json
import os
import subprocess
import sys

(
    repo_root,
    state_dir,
    scope,
    base_branch,
    task_context,
    max_diff_bytes_s,
    max_review_md_bytes_s,
    max_rounds_s,
    use_state_s,
    dismissed_path,
    prompt_path,
    new_snapshot_path,
    prepared_meta_path,
) = sys.argv[1:14]

max_diff_bytes = int(max_diff_bytes_s)
max_review_md_bytes = int(max_review_md_bytes_s)
max_rounds = int(max_rounds_s)
use_state = use_state_s == "1"

LOCKFILE_NAMES = {
    "uv.lock",
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "Cargo.lock",
    "poetry.lock",
    "Gemfile.lock",
    "go.sum",
}
LOCKFILE_EXCLUDES = [f":!{name}" for name in sorted(LOCKFILE_NAMES)]
MAX_SNAPSHOT_FILE_BYTES = 512 * 1024


def run_git(args, check=True):
    res = subprocess.run(
        ["git", "-C", repo_root, *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if check and res.returncode != 0:
        raise subprocess.CalledProcessError(res.returncode, res.args, res.stdout, res.stderr)
    return res


def run_git_text(args):
    return run_git(args).stdout.decode("utf-8", errors="replace")


def is_lockfile(rel_path):
    return os.path.basename(rel_path) in LOCKFILE_NAMES


def compute_session_key():
    head_res = run_git(["rev-parse", "--verify", "HEAD"], check=False)
    head_sha = head_res.stdout.decode().strip() if head_res.returncode == 0 else "UNBORN"
    if scope == "base":
        mb_res = run_git(["merge-base", base_branch, "HEAD"], check=False)
        mb_sha = mb_res.stdout.decode().strip() if mb_res.returncode == 0 else head_sha
        return f"base:{base_branch}:{mb_sha}"
    return f"worktree:{head_sha}"


def get_changed_files():
    files = set()
    if scope == "staged":
        out = run_git_text(["diff", "--cached", "--name-only", "-z"])
        files.update(p for p in out.split("\0") if p)
    elif scope == "uncommitted":
        for cmd in (
            ["diff", "--cached", "--name-only", "-z"],
            ["diff", "--name-only", "-z"],
            ["ls-files", "--others", "--exclude-standard", "-z"],
        ):
            out = run_git_text(cmd)
            files.update(p for p in out.split("\0") if p)
    else:
        for cmd in (
            ["diff", f"{base_branch}...HEAD", "--name-only", "-z"],
            ["diff", "--cached", "--name-only", "-z"],
            ["diff", "--name-only", "-z"],
            ["ls-files", "--others", "--exclude-standard", "-z"],
        ):
            out = run_git_text(cmd)
            files.update(p for p in out.split("\0") if p)
    return sorted(p for p in files if not is_lockfile(p))


def read_blob_from_git(spec):
    res = run_git(["show", spec], check=False)
    if res.returncode != 0:
        return {"status": "missing"}
    raw = res.stdout
    if len(raw) > MAX_SNAPSHOT_FILE_BYTES or b"\x00" in raw:
        return {"status": "binary_or_large", "size": len(raw)}
    return {"status": "text", "content": raw.decode("utf-8", errors="replace")}


def read_current_file(rel_path):
    if scope == "staged":
        return read_blob_from_git(f":{rel_path}")
    full_path = os.path.join(repo_root, rel_path)
    if not os.path.isfile(full_path):
        return {"status": "missing"}
    try:
        size = os.path.getsize(full_path)
        if size > MAX_SNAPSHOT_FILE_BYTES:
            return {"status": "binary_or_large", "size": size}
        with open(full_path, "rb") as fh:
            raw = fh.read()
        if b"\x00" in raw:
            return {"status": "binary_or_large", "size": len(raw)}
        return {"status": "text", "content": raw.decode("utf-8", errors="replace")}
    except OSError:
        return {"status": "missing"}


def read_baseline_file(rel_path):
    if scope == "base":
        mb_res = run_git(["merge-base", base_branch, "HEAD"], check=False)
        if mb_res.returncode == 0:
            return read_blob_from_git(f"{mb_res.stdout.decode().strip()}:{rel_path}")
    return read_blob_from_git(f"HEAD:{rel_path}")


def read_untracked_snippets(paths):
    snippets = []
    for rel_path in paths:
        if is_lockfile(rel_path):
            continue
        full_path = os.path.join(repo_root, rel_path)
        try:
            with open(full_path, "r", encoding="utf-8", errors="replace") as fh:
                content = fh.read(8000)
            snippets.append(f"# New untracked file: {rel_path}\n{content}")
        except OSError:
            pass
    return snippets


def build_full_diff_bundle():
    sections = []
    if scope == "staged":
        stat = run_git_text(["diff", "--cached", "--stat"]).strip()
        diff = run_git_text(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        sections.append(("Diff Stat (staged)", stat, ""))
        sections.append(("Staged Diff (lockfile bodies omitted)", diff, "diff"))
    elif scope == "uncommitted":
        stat_parts = []
        staged_stat = run_git_text(["diff", "--cached", "--stat"]).strip()
        unstaged_stat = run_git_text(["diff", "--stat"]).strip()
        untracked = [
            p for p in run_git_text(["ls-files", "--others", "--exclude-standard"]).splitlines() if p
        ]
        if staged_stat:
            stat_parts.append("Staged:\n" + staged_stat)
        if unstaged_stat:
            stat_parts.append("Unstaged:\n" + unstaged_stat)
        if untracked:
            stat_parts.append("Untracked:\n" + "\n".join(f"  {p}" for p in untracked))
        sections.append(("Change Summary", "\n\n".join(stat_parts), ""))

        diff_parts = []
        staged_diff = run_git_text(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        unstaged_diff = run_git_text(["diff", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        if staged_diff:
            diff_parts.append("# Staged diff\n" + staged_diff)
        if unstaged_diff:
            diff_parts.append("# Unstaged diff\n" + unstaged_diff)
        diff_parts.extend(read_untracked_snippets(untracked))
        sections.append(("Uncommitted Diff (lockfile bodies omitted)", "\n\n".join(diff_parts), "diff"))
    else:
        stat = run_git_text(["diff", "--stat", f"{base_branch}...HEAD"]).strip()
        staged_stat = run_git_text(["diff", "--cached", "--stat"]).strip()
        unstaged_stat = run_git_text(["diff", "--stat"]).strip()
        untracked = [
            p for p in run_git_text(["ls-files", "--others", "--exclude-standard"]).splitlines() if p
        ]
        summary = [s for s in (stat, staged_stat, unstaged_stat) if s]
        if untracked:
            summary.append("Untracked:\n" + "\n".join(f"  {p}" for p in untracked))
        sections.append((f"Change Summary (since {base_branch})", "\n\n".join(summary), ""))

        branch_diff = run_git_text(["diff", f"{base_branch}...HEAD", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        staged_diff = run_git_text(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        wt_diff = run_git_text(["diff", "--", ".", *LOCKFILE_EXCLUDES]).strip()
        diff_parts = [p for p in (branch_diff, staged_diff, wt_diff) if p]
        diff_parts.extend(read_untracked_snippets(untracked))
        sections.append(("Diff (lockfile bodies omitted)", "\n\n".join(diff_parts), "diff"))
    return format_sections(sections)


def format_sections(sections):
    fence = "`" * 3
    out_chunks = []
    for title, body, lang in sections:
        if body:
            out_chunks.append(f"### {title}\n{fence}{lang}\n{body}\n{fence}")
    bundle = "\n\n".join(out_chunks)
    encoded = bundle.encode("utf-8")
    if len(encoded) > max_diff_bytes:
        truncated = encoded[:max_diff_bytes].decode("utf-8", errors="ignore")
        bundle = (
            f"{truncated}\n{fence}\n\n"
            f"[Diff truncated at {max_diff_bytes} bytes. Inspect remaining files directly with targeted read-only commands if needed.]"
        )
    return bundle


def load_review_md():
    candidates = [
        os.path.join(repo_root, "REVIEW.md"),
        os.path.join(repo_root, ".agents", "REVIEW.md"),
    ]
    for path in candidates:
        if os.path.isfile(path):
            try:
                with open(path, "rb") as fh:
                    raw = fh.read(max_review_md_bytes + 1)
                truncated = len(raw) > max_review_md_bytes
                text = raw[:max_review_md_bytes].decode("utf-8", errors="replace").strip()
                if text:
                    rel = os.path.relpath(path, repo_root)
                    suffix = "\n[REVIEW.md truncated]" if truncated else ""
                    return rel, text + suffix
            except OSError:
                pass
    return None, ""


# Load new dismissed notes from CLI
with open(dismissed_path, "r", encoding="utf-8") as fh:
    new_dismissed = json.load(fh)

session_key = compute_session_key()
state_file = os.path.join(state_dir, "state.json")
prev_snapshot_file = os.path.join(state_dir, "snapshot.json")

prev_state = None
prev_snapshot = {}
if use_state and os.path.isfile(state_file):
    try:
        with open(state_file, "r", encoding="utf-8") as fh:
            loaded = json.load(fh)
        if loaded.get("session_key") == session_key:
            prev_state = loaded
            if os.path.isfile(prev_snapshot_file):
                with open(prev_snapshot_file, "r", encoding="utf-8") as sf:
                    prev_snapshot = json.load(sf)
    except Exception:
        prev_state = None
        prev_snapshot = {}

prev_round = int(prev_state.get("round", 0)) if prev_state else 0
current_round = prev_round + 1

# Hard cap check BEFORE invoking Codex again
if use_state and current_round > max_rounds:
    sys.stderr.write(
        f"Round cap reached ({max_rounds}/{max_rounds} rounds already completed for this change). "
        "Step back and reconsider the approach or escalate to the coordinator/user. "
        "Pass --reset to intentionally start a new review cycle.\n"
    )
    sys.exit(3)

# Build current file snapshot
changed_files = get_changed_files()
current_snapshot = {path: read_current_file(path) for path in changed_files}
with open(new_snapshot_path, "w", encoding="utf-8") as fh:
    json.dump(current_snapshot, fh)

# Merge dismissed notes (deduplicated, preserving order)
all_dismissed = list(prev_state.get("dismissed", [])) if prev_state else []
for note in new_dismissed:
    if note not in all_dismissed:
        all_dismissed.append(note)

history = list(prev_state.get("history", [])) if prev_state else []

# Build diff section (full on Round 1; incremental delta on Round 2+)
is_followup = use_state and current_round > 1 and bool(history)
delta_chunks = []
changed_since_prev = []

if is_followup:
    union_files = sorted(set(prev_snapshot.keys()) | set(current_snapshot.keys()))
    for rel_path in union_files:
        before = prev_snapshot[rel_path] if rel_path in prev_snapshot else read_baseline_file(rel_path)
        after = current_snapshot[rel_path] if rel_path in current_snapshot else read_current_file(rel_path)
        if before == after:
            continue
        changed_since_prev.append(rel_path)
        if before.get("status") == "binary_or_large" or after.get("status") == "binary_or_large":
            delta_chunks.append(f"# Binary or large file changed since round {prev_round}: {rel_path}")
            continue
        before_lines = before.get("content", "").splitlines(keepends=True) if before.get("status") == "text" else []
        after_lines = after.get("content", "").splitlines(keepends=True) if after.get("status") == "text" else []
        udiff = "".join(
            difflib.unified_diff(
                before_lines,
                after_lines,
                fromfile=f"round-{prev_round}/{rel_path}",
                tofile=f"round-{current_round}/{rel_path}",
                n=3,
            )
        ).strip()
        if udiff:
            delta_chunks.append(udiff)

    if not changed_since_prev and not new_dismissed:
        sys.stderr.write(
            f"Error: no code changes since round {prev_round} (and no new --dismissed notes). "
            "Fix the prior blocking issues, pass --dismissed \"<file:line - verified reason>\", "
            "or pass --reset for a fresh review.\n"
        )
        sys.exit(2)

    sections = [
        (
            f"All Files Currently Changed in Scope ({len(changed_files)} files)",
            "\n".join(f"  {p}" for p in changed_files) or "(none)",
            "",
        ),
        (
            f"Delta Diff Since Round {prev_round} ({len(changed_since_prev)} files touched)",
            "\n\n".join(delta_chunks) if delta_chunks else "(no code changes; author provided new dismissed invariants)",
            "diff" if delta_chunks else "",
        ),
    ]
    diff_bundle = format_sections(sections)
else:
    diff_bundle = build_full_diff_bundle()

# Scope description
if scope == "staged":
    scope_instructions = "Review ONLY the currently staged changes (`git diff --cached`). Limit findings to the staged diff and its direct interactions."
elif scope == "uncommitted":
    scope_instructions = "Review all uncommitted changes in this repository (staged, unstaged, and untracked files)."
else:
    scope_instructions = f"Review all changes introduced since `{base_branch}` plus any uncommitted or untracked changes in the working tree."

review_md_rel, review_md_body = load_review_md()

prompt_parts = [
    "You are acting as a strict, pragmatic senior code reviewer evaluating changes before a git commit.",
    f"\nReview Round: {current_round} of {max_rounds}" + (" (incremental re-review)" if is_followup else " (initial full review)"),
    f"\nScope:\n{scope_instructions}",
]

if task_context.strip():
    prompt_parts.append(f"\nSubtask / Acceptance Criteria:\n{task_context.strip()}")

if review_md_body:
    prompt_parts.append(f"\nRepository Review Guidelines ({review_md_rel}):\n{review_md_body}")

if is_followup:
    last_entry = history[-1]
    prior_blocking = last_entry.get("blocking_issues") or []
    prior_notes = []
    for entry in history:
        for note in entry.get("non_blocking_notes") or []:
            if note not in prior_notes:
                prior_notes.append(note)

    prior_lines = [f"\nPrior Round Context (Round {prev_round} blocking issues to verify):"]
    if prior_blocking:
        prior_lines.append(json.dumps(prior_blocking, indent=2))
    else:
        prior_lines.append("(none)")

    if prior_notes:
        prior_lines.append("\nPreviously posted non-blocking notes (DO NOT repeat or promote to blocking):")
        for note in prior_notes[:20]:
            prior_lines.append(f"- {note}")

    if all_dismissed:
        prior_lines.append("\nAuthor-dismissed findings / verified invariants (DO NOT re-flag unless new delta code breaks the stated invariant):")
        for note in all_dismissed:
            prior_lines.append(f"- {note}")

    prompt_parts.append("\n".join(prior_lines))

elif all_dismissed:
    lines = ["\nVerified Invariants / Known Intentional Decisions (DO NOT flag unless violated):"]
    for note in all_dismissed:
        lines.append(f"- {note}")
    prompt_parts.append("\n".join(lines))

if is_followup:
    policy = f"""
Review Policy (Incremental Re-Review — Round {current_round} of {max_rounds}):
1. Focus on convergence:
   - Verify whether each prior blocking issue from Round {prev_round} has been resolved.
   - Inspect ONLY the Delta Diff since Round {prev_round} (plus targeted surrounding lines when verifying a fix) for regressions, incomplete fixes, or newly introduced bugs.
   - Do NOT surface brand-new findings on untouched lines from earlier rounds unless you uncover a severe crash, data-loss, or security vulnerability that was genuinely missed.
   - Do NOT repeat previously resolved findings, prior non-blocking notes, or author-dismissed items unless the new delta breaks the stated invariant.
2. Be token-efficient and fast:
   - Start from the inline delta diff below; only inspect targeted surrounding lines of modified files when needed to verify a concrete fix or bug.
   - Do NOT re-run `git diff` across the whole repo unless the diff was truncated.
   - Do NOT run full test suites, linters, or live network/web lookups (the caller already runs tests locally).
   - Do NOT read large unrelated files.
3. Verify every blocking issue directly against actual file contents — never guess a bug from a function, variable, or file name alone.
4. When you find a defect pattern, scan the modified files in scope and report the entire class of bug with all affected file:line locations in a single finding rather than flagging one line per round.
5. Never block on pre-existing bugs in untouched code outside the diff; record them in `non_blocking_notes` prefixed with `[pre-existing]`.
6. Put subjective style preferences, minor naming opinions, and optional micro-cleanups in `non_blocking_notes` — NEVER block on style nits or ask for clever one-liners that hurt readability.
7. Set `approved: true` if and only if `blocking_issues` is empty. Start `summary` with the blocking count (e.g., "0 blocking issues — ready to commit.").
"""
else:
    policy = f"""
Review Policy (Initial Review — Round 1 of {max_rounds}):
1. The change summary and diff are provided inline below. Start from the inline diff; only inspect targeted surrounding lines of modified files when needed to verify a concrete bug or invariant.
2. Be token-efficient and fast:
   - Do NOT re-run `git diff` across the whole repo unless the inline diff was truncated.
   - Do NOT run full test suites, linters, or live network/web lookups (the caller already runs tests locally).
   - Do NOT read large unrelated files.
3. Verify every blocking issue directly against actual file contents — never guess a bug from a function, variable, or file name alone.
4. Only add items to `blocking_issues` (and set `approved: false`) for real, concrete problems introduced by this diff:
   - Bugs, logic errors, race conditions, crashes, or regressions
   - Security vulnerabilities, injection risks, secret leaks, or broken access controls
   - Missed requirements from the subtask acceptance criteria
   - Missing tests for non-trivial new logic or critical edge cases
   - Clear bloat or over-engineering (`category: "bloat"`): dead/unused code, speculative abstractions or config flags not needed by the task, unnecessary wrapper/pass-through layers, duplicating helpers that already exist in the repo, or unrelated scope-creep edits
5. Flag the class of bug, not just one line: when you find a defect pattern (e.g., missing validation, unchecked error, duplicated helper), scan the entire diff and list all affected file:line locations in ONE finding so the author can fix every instance in a single pass.
6. Never block on pre-existing bugs in untouched code outside the diff; if you spot one while reading surrounding context, put it in `non_blocking_notes` prefixed with `[pre-existing]`.
7. Put subjective style preferences, minor naming opinions, and optional micro-cleanups in `non_blocking_notes` — NEVER block a commit on style nits or ask for clever one-liners that hurt readability.
8. Every blocking issue must cite the exact repo-relative file path, an approximate line number (or null), and a concrete suggested fix.
9. Set `approved: true` if and only if `blocking_issues` is empty. Start `summary` with the blocking count (e.g., "0 blocking issues — ready to commit.").
"""

prompt_parts.append(policy.strip())
prompt_parts.append("\nReturn ONLY valid JSON conforming strictly to the provided output schema.\n")
prompt_parts.append(diff_bundle)

with open(prompt_path, "w", encoding="utf-8") as fh:
    fh.write("\n".join(prompt_parts) + "\n")

with open(prepared_meta_path, "w", encoding="utf-8") as fh:
    json.dump(
        {
            "session_key": session_key,
            "round": current_round,
            "max_rounds": max_rounds,
            "is_followup": is_followup,
            "dismissed": all_dismissed,
            "history": history,
        },
        fh,
    )
PY
PREP_EXIT=$?
set -e

if [[ "$PREP_EXIT" -ne 0 ]]; then
  exit "$PREP_EXIT"
fi

# --- Invoke Codex CLI ---

CODEX_ARGS=(
  exec
  --cd "$REPO_ROOT"
  --sandbox read-only
  --ephemeral
  --color never
  --disable multi_agent
  -c "model_reasoning_effort=${EFFORT}"
  --output-schema "$SCHEMA_PATH"
  -o "$VERDICT_FILE"
)

if [[ "$IGNORE_USER_CONFIG" -eq 1 ]]; then
  CODEX_ARGS+=(--ignore-user-config --ignore-rules)
fi

if [[ -n "$MODEL" ]]; then
  CODEX_ARGS+=(--model "$MODEL")
fi

CODEX_ARGS+=(-)

if [[ "$VERBOSE" -eq 1 ]]; then
  if ! codex "${CODEX_ARGS[@]}" < "$PROMPT_FILE" >&2; then
    echo "Error: codex exec failed." >&2
    exit 2
  fi
else
  if ! codex "${CODEX_ARGS[@]}" < "$PROMPT_FILE" >"$LOG_FILE" 2>&1; then
    echo "Error: codex exec failed. Log output:" >&2
    tail -n 60 "$LOG_FILE" >&2
    exit 2
  fi
fi

if [[ ! -s "$VERDICT_FILE" ]]; then
  echo "Error: Codex did not produce a verdict file." >&2
  [[ -f "$LOG_FILE" ]] && tail -n 40 "$LOG_FILE" >&2
  exit 2
fi

# --- Validate JSON verdict, update convergence state & determine exit code ---

set +e
PARSED_JSON="$(python3 - \
  "$VERDICT_FILE" \
  "$PREPARED_META" \
  "$NEW_SNAPSHOT" \
  "$STATE_DIR" \
  "$USE_STATE" <<'PY'
import json
import os
import shutil
import sys

verdict_path, meta_path, new_snapshot_path, state_dir, use_state_s = sys.argv[1:6]
use_state = use_state_s == "1"

try:
    with open(verdict_path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write(f"Error: invalid JSON verdict from Codex: {exc}\n")
    sys.exit(2)

if not isinstance(data, dict) or "approved" not in data or "blocking_issues" not in data:
    sys.stderr.write("Error: verdict JSON missing required fields.\n")
    sys.exit(2)

with open(meta_path, "r", encoding="utf-8") as f:
    meta = json.load(f)

blocking = data.get("blocking_issues") or []
# Enforce consistency: non-empty blocking_issues always means not approved
if len(blocking) > 0:
    data["approved"] = False

current_round = int(meta["round"])
max_rounds = int(meta["max_rounds"])
approved = bool(data["approved"])
cap_reached = (not approved) and (current_round >= max_rounds)

data["round"] = current_round
data["max_rounds"] = max_rounds
data["round_cap_reached"] = cap_reached

if use_state:
    if approved:
        shutil.rmtree(state_dir, ignore_errors=True)
    else:
        os.makedirs(state_dir, exist_ok=True)
        history = list(meta.get("history", []))
        history.append(
            {
                "round": current_round,
                "summary": data.get("summary", ""),
                "blocking_issues": blocking,
                "non_blocking_notes": data.get("non_blocking_notes") or [],
            }
        )
        new_state = {
            "session_key": meta["session_key"],
            "round": current_round,
            "dismissed": meta.get("dismissed", []),
            "history": history,
        }
        with open(os.path.join(state_dir, "state.json"), "w", encoding="utf-8") as sf:
            json.dump(new_state, sf, indent=2)
        shutil.copyfile(new_snapshot_path, os.path.join(state_dir, "snapshot.json"))

print(json.dumps(data, indent=2))
if approved:
    sys.exit(0)
if cap_reached:
    sys.stderr.write(
        f"Round cap reached ({current_round}/{max_rounds}) with {len(blocking)} blocking issue(s) remaining. "
        "Step back and reconsider the approach or escalate to the coordinator/user.\n"
    )
    sys.exit(3)
sys.exit(1)
PY
)"
VERDICT_EXIT=$?
set -e

if [[ "$VERDICT_EXIT" -eq 2 ]]; then
  exit 2
fi

if [[ -n "$OUT_FILE" ]]; then
  printf '%s\n' "$PARSED_JSON" > "$OUT_FILE"
fi

if [[ "$VERDICT_EXIT" -eq 0 && "$WRITE_STAMP" -eq 1 ]]; then
  DIFF_HASH="$(python3 - "$SCOPE" "$BASE_BRANCH" <<'PY'
import hashlib
import subprocess
import sys

scope, base = sys.argv[1], sys.argv[2]
h = hashlib.sha256()

def feed_cmd(cmd):
    out = subprocess.check_output(cmd)
    h.update(out)

def feed_untracked():
    untracked = subprocess.check_output(
        ["git", "ls-files", "--others", "--exclude-standard", "-z"]
    ).split(b"\0")
    for raw_path in sorted(p for p in untracked if p):
        h.update(b"\0FILE:" + raw_path + b"\0")
        try:
            with open(raw_path, "rb") as fh:
                h.update(fh.read())
        except OSError:
            pass

if scope == "staged":
    feed_cmd(["git", "diff", "--cached"])
elif scope == "uncommitted":
    feed_cmd(["git", "diff", "--cached"])
    feed_cmd(["git", "diff"])
    feed_untracked()
elif scope == "base":
    feed_cmd(["git", "diff", f"{base}...HEAD"])
    feed_cmd(["git", "diff", "--cached"])
    feed_cmd(["git", "diff"])
    feed_untracked()

print(h.hexdigest())
PY
)"
  printf '%s %s\n' "$SCOPE" "$DIFF_HASH" > "${GIT_DIR}/codex-review-approved"
fi

printf '%s\n' "$PARSED_JSON"
exit "$VERDICT_EXIT"
