---
name: codex-review-gate
description: >-
  Run an autonomous pre-commit code review loop using the local OpenAI Codex CLI
  (ChatGPT auth) and iterate on fixes until Codex approves before committing a
  subtask. Use whenever implementing tasks or swarm subtasks that require
  cross-model Codex code review before committing.
---

# Codex Review Gate

Use this skill to get an independent, automated code review from OpenAI's Codex
CLI (`codex exec`) and iteratively fix blocking issues until Codex approves —
**before** running `git commit`.

## Review-Fix-Commit Loop

Follow these steps for every subtask before committing:

### 1. Finish implementation, simplify, and run local checks
1. Complete the subtask changes using the simplest clear design that satisfies the requirements.
2. Do a quick self-pass on your diff to trim bloat: delete dead/unused code, remove unnecessary wrapper layers or speculative abstractions, reuse existing repo utilities instead of duplicating them, and revert unrelated edits.
3. Run the project's tests, typechecks, and linters locally and confirm they pass.
4. Review `git status` so only intended changes are present (no stray temp files).

### 2. Run the Codex review script
Execute the bundled script [codex-review.sh](./scripts/codex-review.sh) from the
repository root (or your swarm worker's working directory):

```bash
# Default: review all uncommitted changes (staged, unstaged, untracked)
./scripts/codex-review.sh --task "<concise subtask summary and acceptance criteria>"
```

Useful variants:
- **Staged changes only** (recommended right before committing):
  ```bash
  git add -A
  ./scripts/codex-review.sh --staged --task "<subtask summary>"
  ```
- **Swarm feature branch vs base branch**:
  ```bash
  ./scripts/codex-review.sh --base main --task "<subtask summary>"
  ```
- **Dismiss a verified false positive on re-review** (repeatable):
  ```bash
  ./scripts/codex-review.sh --staged --dismissed "src/foo.py:42 - caller guarantees non-null" --task "<subtask summary>"
  ```
- **Reasoning effort override** (defaults to `medium`, or `CODEX_REVIEW_EFFORT`):
  ```bash
  ./scripts/codex-review.sh --effort low --staged --task "<subtask summary>"
  ```
- **Specific Codex model override**:
  ```bash
  ./scripts/codex-review.sh --model o3 --task "<subtask summary>"
  ```

> **Note:** Invoke [codex-review.sh](./scripts/codex-review.sh) using its
> resolved path from this skill's directory.
> - **Automatic convergence:** The script persists lightweight round state in
>   `.git/codex-review-state/` (cleared automatically on approval or when `HEAD`
>   changes). Round 1 runs a full diff review; Rounds 2–3 automatically run an
>   **incremental delta re-review** with prior findings and dismissed invariants
>   so Codex verifies fixes without re-flagging untouched code or repeating
>   old findings.
> - **Repo guidelines:** If the repository contains `REVIEW.md` (or
>   `.agents/REVIEW.md`), the script automatically injects it into the reviewer
>   prompt.
> - **Token efficiency & locking:** Runs with `--ignore-user-config
>   --ignore-rules --disable multi_agent`, `model_reasoning_effort=medium`, a
>   bounded inline diff (omitting lockfile bodies), and a cross-process lockfile
>   so parallel swarm workers do not collide on ChatGPT rate limits.

### 3. Interpret the verdict and iterate

The script validates Codex's output against
[review-schema.json](./resources/review-schema.json), appends round metadata,
and prints strict JSON:

```json
{
  "approved": false,
  "summary": "1 blocking issue found.",
  "blocking_issues": [
    {
      "file": "src/foo.py",
      "line": 42,
      "severity": "major",
      "category": "bug",
      "issue": "...",
      "suggested_fix": "..."
    }
  ],
  "non_blocking_notes": ["..."],
  "round": 1,
  "max_rounds": 3,
  "round_cap_reached": false
}
```

Handle the exit code as follows:

- **Exit code `0` (`approved: true`)**:
  - Proceed to `git commit` for the subtask (session state is cleared automatically).
  - Mention any helpful `non_blocking_notes` briefly in your handoff/summary if relevant, without delaying the commit.

- **Exit code `1` (`approved: false`, rounds remaining)**:
  - Read every item in `blocking_issues`. If a finding identifies a **class of bug**, fix *every* instance across the diff, not just one line.
  - If you verify a finding is a false positive directly in the code, pass `--dismissed "<file:line - concise verified reason>"` on the next run so Codex does not repeat it.
  - Re-run local tests/linters to ensure your fix did not introduce regressions.
  - Re-stage if using `--staged`, then re-run `codex-review.sh` (it automatically advances to the next incremental round).

- **Exit code `3` (`round_cap_reached: true`)**:
  - The hard 3-round cap was reached with blocking issues still unresolved.
  - **Stop patching and step back:** reconsider whether the underlying approach is flawed, or escalate to the swarm coordinator / user with the remaining `blocking_issues` and a short summary of what was tried.
  - Do **not** blindly pass `--reset` to keep looping and do **not** force-commit unapproved code.

- **Exit code `2` (tool/environment error)**:
  - Do **not** silently skip review and commit.
  - Inspect stderr (e.g., `codex login` expired, rate limit hit, empty diff, no code changes since prior round, missing CLI).
  - Retry once if transient (such as a temporary network/rate-limit error); otherwise stop and report the blocker to the coordinator or user.
