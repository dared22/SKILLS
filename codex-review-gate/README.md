# Codex Review Gate

An agent skill that runs an autonomous pre-commit code review loop using the local [OpenAI Codex CLI](https://github.com/openai/codex) (`codex exec`), iterating on fixes until Codex approves before committing a subtask.

## How It Works

1. The coding agent finishes a subtask, does a quick pass to trim dead code and unnecessary abstractions, and runs local tests/linters.
2. It runs `scripts/codex-review.sh` against the current git diff.
3. **Round 1 (full review):** Codex inspects the inline diff and surrounding repo files in **read-only, ephemeral** mode and returns a strict JSON verdict (`resources/review-schema.json`) checking for bugs, security issues, missed requirements, test gaps, and concrete bloat/over-engineering (`blocking_issues`) vs. optional suggestions (`non_blocking_notes`). It flags entire *classes* of bugs in one finding, requires file/line evidence, and tags pre-existing bugs outside the diff as `[pre-existing]` non-blocking notes.
4. **Rounds 2–3 (convergent delta re-review):** The script saves lightweight round state in `.git/codex-review-state/` (isolated per worktree, cleared automatically on approval or `HEAD` change). Follow-up rounds send **only the delta diff since the previous round** along with prior findings and any `--dismissed` verified invariants — preventing the reviewer from re-flagging untouched code or repeating old findings.
5. **Hard round cap (3 rounds):** If blocking issues remain after Round 3, the script exits with code `3` (`round_cap_reached: true`), telling the agent to step back and reconsider the approach or escalate instead of spinning indefinitely.
6. **Approval:** Once Codex approves (exit code `0`), the script clears session state and the agent commits the subtask.

## Per-Repo Customization (`REVIEW.md`)

If a repository contains `REVIEW.md` (or `.agents/REVIEW.md`), `codex-review.sh` automatically injects it into the reviewer prompt. Keep it short:
- Describe what real failure looks like in that repo
- List paths or generated files to skip
- Move repeated review lessons into `REVIEW.md` so you fix recurring feedback at the source

## Prerequisites

- **OpenAI Codex CLI** (`@openai/codex`) installed and on your `PATH`.
- **Authenticated session** (works with your ChatGPT subscription via `codex login`, or an API key):
  ```bash
  codex login status
  ```
- `git` and `python3` installed locally.

## Installation (Antigravity)

### Global (available across all repositories)
Symlink the skill folder into your global Antigravity skills directory so updates in your skills repo take effect automatically:

```bash
mkdir -p ~/.gemini/config/skills
ln -s /path/to/SKILLS/codex-review-gate ~/.gemini/config/skills/codex-review-gate
```

### Project-local (checked into a single repo)
Copy (or submodule) the folder into `.agents/skills/codex-review-gate` at the root of your project.

## Usage

### Single-agent sessions
Ask the agent to review changes before committing, or add a one-line rule to your project's `AGENTS.md` / `GEMINI.md`:

> Before committing changes, run the `codex-review-gate` skill and resolve all blocking issues until Codex approves.

### Swarm mode (`/swarm`)
Include the requirement once in your swarm prompt (or in `AGENTS.md`) so every worker applies it to its subtask:

> Before committing any subtask, run the `codex-review-gate` skill with your subtask requirements in `--task`, fix all blocking issues until Codex approves (max 3 rounds), and only commit after approval.

When workers run in isolated `share` or `branch` workspaces, each worker has its own working tree and isolated `.git/codex-review-state/`. The script also uses a cross-process lockfile to serialize concurrent Codex calls and avoid ChatGPT rate-limit spikes.

### Running the Script Manually

```bash
# Review all uncommitted changes (staged, unstaged, untracked)
./scripts/codex-review.sh --task "Add retry logic to HTTP client"

# Review only staged changes
git add -A
./scripts/codex-review.sh --staged --task "Add retry logic to HTTP client"

# Re-run after fixing issues (automatically runs Round 2 delta re-review)
./scripts/codex-review.sh --staged --dismissed "client.py:18 - timeout enforced by caller" --task "Add retry logic to HTTP client"

# Review a feature branch against main (plus any uncommitted edits)
./scripts/codex-review.sh --base main --task "Implement OAuth callback handler"

# Reset saved round state and start fresh at Round 1
./scripts/codex-review.sh --reset --task "Add retry logic to HTTP client"

# Override model or reasoning effort
./scripts/codex-review.sh --model o3 --effort high --task "Fix SQL query escaping"
```

| Exit Code | Meaning |
| :--- | :--- |
| `0` | Approved (`approved: true`, zero blocking issues; session state cleared) |
| `1` | Changes requested (`blocking_issues` returned in JSON; rounds remain) |
| `2` | Error (missing CLI/auth, empty diff, no changes since prior round, or Codex failure) |
| `3` | Round cap reached (`round_cap_reached: true` — step back or escalate) |

## Files

- `SKILL.md` — Agent-facing runbook loaded when the skill activates.
- `scripts/codex-review.sh` — Non-interactive wrapper around `codex exec` with stateful delta convergence, `REVIEW.md` injection, schema validation, and cross-worker locking.
- `resources/review-schema.json` — Strict JSON Schema defining the pass/fail verdict contract.
