#!/usr/bin/env bash
# Run a headless OpenAI Codex CLI code review with a strict JSON pass/fail verdict.
#
# Exit codes:
#   0  Review approved (approved == true and blocking_issues is empty)
#   1  Changes requested (approved == false or blocking_issues is non-empty)
#   2  Usage, environment, git, or Codex execution error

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
IGNORE_USER_CONFIG=1
OUT_FILE=""
USE_LOCK=1
VERBOSE=0
WRITE_STAMP=0
LOCK_TIMEOUT=600

usage() {
  cat <<'EOF'
Usage: codex-review.sh [OPTIONS]

Run a read-only, non-interactive Codex CLI code review and output a strict JSON verdict.

Scope options (choose at most one; default: --uncommitted):
  --uncommitted         Review staged, unstaged, and untracked changes vs HEAD
  --staged              Review only staged changes (git diff --cached)
  --base <branch>       Review branch diff (<branch>...HEAD) plus uncommitted changes

Review options:
  --task <text>         Subtask description / acceptance criteria for Codex to verify
  --model <model>       Override the Codex model (defaults to Codex CLI default)
  --effort <level>      Reasoning effort: minimal, low, medium (default), high, xhigh
  --use-user-config     Load ~/.codex/config.toml (MCPs/plugins); skipped by default to save tokens
  --out <file>          Also write the JSON verdict to <file>
  --stamp               Write approved diff hash to .git/codex-review-approved on pass
  --no-lock             Skip cross-worker serialization lock (not recommended in swarms)
  --verbose             Stream Codex progress logs to stderr
  -h, --help            Show this help message

Exit codes:
  0  Approved (ready to commit)
  1  Changes requested (blocking issues found)
  2  Error (missing CLI/auth, empty diff, or Codex failure)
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
GIT_DIR="$(git rev-parse --git-dir)"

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

# --- Collect bounded inline diff (omits noisy lockfile bodies to save tokens) ---

DIFF_FILE="${TMP_DIR}/diff.md"
PROMPT_FILE="${TMP_DIR}/prompt.txt"

python3 - "$REPO_ROOT" "$SCOPE" "$BASE_BRANCH" "$MAX_DIFF_BYTES" "$DIFF_FILE" <<'PY'
import os
import subprocess
import sys

repo_root, scope, base_branch, max_bytes_str, out_path = sys.argv[1:6]
max_bytes = int(max_bytes_str)

LOCKFILE_EXCLUDES = [
    ":!uv.lock",
    ":!package-lock.json",
    ":!pnpm-lock.yaml",
    ":!yarn.lock",
    ":!Cargo.lock",
    ":!poetry.lock",
    ":!Gemfile.lock",
    ":!go.sum",
]

def run_git(args):
    return subprocess.check_output(["git", "-C", repo_root, *args], text=True, errors="replace")

def read_untracked_snippets(paths):
    snippets = []
    for rel_path in paths:
        full_path = os.path.join(repo_root, rel_path)
        try:
            with open(full_path, "r", encoding="utf-8", errors="replace") as fh:
                content = fh.read(8000)
            snippets.append(f"# New untracked file: {rel_path}\n{content}")
        except OSError:
            pass
    return snippets

sections = []

if scope == "staged":
    stat = run_git(["diff", "--cached", "--stat"]).strip()
    diff = run_git(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    sections.append(("Diff Stat (staged)", stat, ""))
    sections.append(("Staged Diff (lockfile bodies omitted)", diff, "diff"))
elif scope == "uncommitted":
    stat_parts = []
    staged_stat = run_git(["diff", "--cached", "--stat"]).strip()
    unstaged_stat = run_git(["diff", "--stat"]).strip()
    untracked = [
        p for p in run_git(["ls-files", "--others", "--exclude-standard"]).splitlines() if p
    ]
    if staged_stat:
        stat_parts.append("Staged:\n" + staged_stat)
    if unstaged_stat:
        stat_parts.append("Unstaged:\n" + unstaged_stat)
    if untracked:
        stat_parts.append("Untracked:\n" + "\n".join(f"  {p}" for p in untracked))
    sections.append(("Change Summary", "\n\n".join(stat_parts), ""))

    diff_parts = []
    staged_diff = run_git(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    unstaged_diff = run_git(["diff", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    if staged_diff:
        diff_parts.append("# Staged diff\n" + staged_diff)
    if unstaged_diff:
        diff_parts.append("# Unstaged diff\n" + unstaged_diff)
    diff_parts.extend(read_untracked_snippets(untracked))
    sections.append(("Uncommitted Diff (lockfile bodies omitted)", "\n\n".join(diff_parts), "diff"))
else:
    stat = run_git(["diff", "--stat", f"{base_branch}...HEAD"]).strip()
    staged_stat = run_git(["diff", "--cached", "--stat"]).strip()
    unstaged_stat = run_git(["diff", "--stat"]).strip()
    untracked = [
        p for p in run_git(["ls-files", "--others", "--exclude-standard"]).splitlines() if p
    ]
    summary = [s for s in (stat, staged_stat, unstaged_stat) if s]
    if untracked:
        summary.append("Untracked:\n" + "\n".join(f"  {p}" for p in untracked))
    sections.append((f"Change Summary (since {base_branch})", "\n\n".join(summary), ""))

    branch_diff = run_git(["diff", f"{base_branch}...HEAD", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    staged_diff = run_git(["diff", "--cached", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    wt_diff = run_git(["diff", "--", ".", *LOCKFILE_EXCLUDES]).strip()
    diff_parts = [p for p in (branch_diff, staged_diff, wt_diff) if p]
    diff_parts.extend(read_untracked_snippets(untracked))
    sections.append(("Diff (lockfile bodies omitted)", "\n\n".join(diff_parts), "diff"))

fence = "`" * 3
out_chunks = []
for title, body, lang in sections:
    if body:
        out_chunks.append(f"### {title}\n{fence}{lang}\n{body}\n{fence}")
bundle = "\n\n".join(out_chunks)
encoded = bundle.encode("utf-8")
if len(encoded) > max_bytes:
    truncated = encoded[:max_bytes].decode("utf-8", errors="ignore")
    bundle = (
        f"{truncated}\n{fence}\n\n"
        f"[Diff truncated at {max_bytes} bytes. Inspect remaining files directly with targeted read-only commands if needed.]"
    )

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(bundle + "\n")
PY

# --- Build reviewer prompt ---

case "$SCOPE" in
  staged)
    SCOPE_INSTRUCTIONS="Review ONLY the currently staged changes (\`git diff --cached\`). Limit findings to the staged diff and its direct interactions."
    ;;
  uncommitted)
    SCOPE_INSTRUCTIONS="Review all uncommitted changes in this repository (staged, unstaged, and untracked files)."
    ;;
  base)
    SCOPE_INSTRUCTIONS="Review all changes introduced since \`${BASE_BRANCH}\` plus any uncommitted or untracked changes in the working tree."
    ;;
esac

TASK_SECTION=""
if [[ -n "$TASK_CONTEXT" ]]; then
  TASK_SECTION=$(cat <<EOF

Subtask / Acceptance Criteria:
${TASK_CONTEXT}
EOF
)
fi

cat > "$PROMPT_FILE" <<EOF
You are acting as a strict, pragmatic senior code reviewer evaluating changes before a git commit.

Scope:
${SCOPE_INSTRUCTIONS}
${TASK_SECTION}

Review Policy:
1. The change summary and diff are provided inline below. Start from the inline diff; only inspect targeted surrounding lines of modified files when needed to verify a concrete bug or invariant.
2. Be token-efficient and fast:
   - Do NOT re-run \`git diff\` across the whole repo unless the inline diff was truncated.
   - Do NOT run full test suites, linters, or live network/web lookups (the caller already runs tests locally).
   - Do NOT read large unrelated files.
3. Only add items to \`blocking_issues\` (and set \`approved: false\`) for real, concrete problems:
   - Bugs, logic errors, race conditions, crashes, or regressions
   - Security vulnerabilities, injection risks, secret leaks, or broken access controls
   - Missed requirements from the subtask acceptance criteria
   - Missing tests for non-trivial new logic or critical edge cases
   - Clear bloat or over-engineering (\`category: "bloat"\`): dead/unused code, speculative abstractions or config flags not needed by the task, unnecessary wrapper/pass-through layers, duplicating helpers that already exist in the repo, or unrelated scope-creep edits
4. Put subjective style preferences, minor naming opinions, and optional micro-cleanups in \`non_blocking_notes\` — NEVER block a commit on style nits or ask for clever one-liners that hurt readability.
5. Every blocking issue must cite the exact repo-relative file path, an approximate line number (or null), and a concrete suggested fix.
6. Set \`approved: true\` if and only if \`blocking_issues\` is empty.

Return ONLY valid JSON conforming strictly to the provided output schema.

EOF
cat "$DIFF_FILE" >> "$PROMPT_FILE"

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

# --- Validate JSON verdict & determine exit code ---

set +e
PARSED_JSON="$(python3 - "$VERDICT_FILE" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception as exc:
    sys.stderr.write(f"Error: invalid JSON verdict from Codex: {exc}\n")
    sys.exit(2)

if not isinstance(data, dict) or "approved" not in data or "blocking_issues" not in data:
    sys.stderr.write("Error: verdict JSON missing required fields.\n")
    sys.exit(2)

blocking = data.get("blocking_issues") or []
# Enforce consistency: non-empty blocking_issues always means not approved
if len(blocking) > 0:
    data["approved"] = False

print(json.dumps(data, indent=2))
sys.exit(0 if data["approved"] else 1)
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
