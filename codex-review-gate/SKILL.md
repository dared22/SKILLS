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

### 1. Finish implementation and local checks
1. Complete the subtask changes.
2. Run the project's tests, typechecks, and linters locally and confirm they pass.
3. Review `git status` so only intended changes are present (no stray temp files).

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
- **Reasoning effort override** (defaults to `medium`, or `CODEX_REVIEW_EFFORT`):
  ```bash
  ./scripts/codex-review.sh --effort low --staged --task "<subtask summary>"
  ```
- **Specific Codex model override**:
  ```bash
  ./scripts/codex-review.sh --model o3 --task "<subtask summary>"
  ```

> **Note:** Invoke [codex-review.sh](./scripts/codex-review.sh) using its
> resolved path from this skill's directory. By default it runs with
> `--ignore-user-config --ignore-rules --disable multi_agent` and
> `model_reasoning_effort=medium`, and passes a bounded inline diff (excluding
> lockfile bodies) so reviews stay fast and token-efficient without booting MCP
> servers or plugins (pass `--use-user-config` to opt back in). The script also
> uses a cross-process lockfile so parallel swarm workers do not collide on
> ChatGPT rate limits.

### 3. Interpret the verdict and iterate

The script validates Codex's output against
[review-schema.json](./resources/review-schema.json) and prints strict JSON:

```json
{
  "approved": false,
  "summary": "...",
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
  "non_blocking_notes": ["..."]
}
```

Handle the exit code as follows:

- **Exit code `0` (`approved: true`)**:
  - Proceed to `git commit` for the subtask.
  - Mention any helpful `non_blocking_notes` briefly in your handoff/summary if relevant, without delaying the commit.

- **Exit code `1` (`approved: false`)**:
  - Read every item in `blocking_issues`.
  - Fix each valid issue cleanly. (If you believe a finding is a false positive, verify directly in the code and re-run with a brief note in `--task` explaining the verified invariant.)
  - Re-run local tests/linters to ensure your fix did not introduce regressions.
  - Re-stage if using `--staged`, then re-run `codex-review.sh`.
  - **Iteration cap: max 3 rounds.** If Codex still returns `approved: false` after 3 review rounds, **stop and escalate** to the swarm coordinator or user with the remaining `blocking_issues` — do **not** loop indefinitely and do **not** force-commit unapproved code.

- **Exit code `2` (tool/environment error)**:
  - Do **not** silently skip review and commit.
  - Inspect stderr (e.g., `codex login` expired, rate limit hit, empty diff, missing CLI).
  - Retry once if transient (such as a temporary network/rate-limit error); otherwise stop and report the blocker to the coordinator or user.
