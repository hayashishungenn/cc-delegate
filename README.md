# cc-delegate

English | [简体中文](README.zh-CN.md)

Delegate tasks to the local Claude Code CLI (`claude -p`) as a subagent — a pure Skill + Shell dispatcher with no MCP layer, no SDK, and zero writes to Claude Code's auth or model configuration.

Typical scenario: a driving agent (ZCode / Claude Code / any other harness) decomposes work into code review, architecture analysis, bug investigation, code modification or test tasks, dispatches them to the local authenticated Claude Code, then accepts the structured results back. Both harnesses keep independent auth and independent billing, and Claude Code keeps its native harness intact (hooks, permission system, CLAUDE.md and MCP all stay active).

## Features

- **Five task modes**: `review` (read-only review) / `arch` (architecture analysis) / `debug` (bug investigation) / `modify` (code modification) / `test` (test runs), each with a built-in tool whitelist, gated by Claude Code's native permission system
- **Single task / parallel batch**: `batch` runs tasks as concurrent processes with per-task PID, timeout and cancellation
- **Git worktree isolation**: parallel code-modification tasks each get their own worktree and `cc-delegate/<name>` branch; merges and commits stay with the caller
- **Session resume**: session IDs are pre-generated and registered at launch, so a cancelled or timed-out task can still be resumed
- **Timeout & cancel**: per-task process-tree kill; `cancel` locates the PID through the task registry
- **Structured results**: a single JSON envelope with the final answer, session_id, status, four token-usage counters, cost, `permission_denials`, and the models actually used (guards against silent model switching)
- **Safety constraints**: inherits the model/API configured in Claude Code by default (no `--model` passed); recursive delegation is hard-blocked by an environment guard; `~/.claude` auth config is never written

## Requirements

- Windows 10/11 + PowerShell 7 (`pwsh`)
- Claude Code CLI (npm global install, authenticated via `~/.claude/settings.json`; verified on 2.1.337)
- Git (needed for parallel code modification)
- Caller-agnostic: ZCode, Claude Code, CI scripts — anything that can run shell commands

Linux/macOS are unverified. The script kills process trees with `Process.Kill($true)` (cross-platform) and the worktree branch syntax is portable, so it should work in theory — feedback welcome.

## Installation

```bash
git clone https://github.com/hayashishungenn/cc-delegate.git ~/.zcode/skills/cc-delegate
```

As a ZCode global skill, place it at `~/.zcode/skills/cc-delegate`; as a standalone CLI tool, any directory works.

Pre-flight check:

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File \
  ~/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 doctor
```

Prints the claude path, version, login state and default model; `ok: true` means ready.

## Quick Start

Single task (read-only review):

```bash
printf '%s' "Review src/auth.py for security issues" > task.md
pwsh -NoProfile -ExecutionPolicy Bypass -File \
  ~/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 \
  run -Mode review -PromptFile task.md -Cwd /path/to/repo -TimeoutSec 900
```

Code modification (isolated worktree):

```bash
pwsh ... cc-delegate.ps1 run -Mode modify -PromptFile fix.md -Cwd /path/to/repo -Worktree fix-auth
# The result JSON's worktree field carries the branch; review the diff, then merge:
git -C /path/to/repo merge cc-delegate/fix-auth
pwsh ... cc-delegate.ps1 worktree -WtAction remove -Name fix-auth -Cwd /path/to/repo -DeleteBranch
```

Parallel batch, tasks.json:

```json
{
  "max_parallel": 2,
  "tasks": [
    {"id": "fix-add",  "mode": "modify", "prompt_file": "t1.md", "cwd": "/repo", "worktree": "fix-add", "timeout_sec": 1800},
    {"id": "review-b", "mode": "review", "prompt_file": "t2.md", "cwd": "/repo"}
  ]
}
```

```bash
pwsh ... cc-delegate.ps1 batch -TasksFile tasks.json -OutFile results.json
```

Session resume / cancel / status:

```bash
pwsh ... cc-delegate.ps1 resume -Resume <session_id> -PromptFile followup.md -Cwd /path/to/repo
pwsh ... cc-delegate.ps1 cancel -TaskId <task_id>
pwsh ... cc-delegate.ps1 status
```

## Task Modes

| Mode | File writes | Allowed Bash | Use case |
|---|---|---|---|
| `review` | blocked | read-only git | code review |
| `arch` | blocked | read-only git | architecture analysis |
| `debug` | blocked | read-only git + test runners | bug investigation (can run repros, cannot edit files) |
| `modify` | allowed (acceptEdits) | read-only git | code modification (commits stay with the caller) |
| `test` | allowed (acceptEdits) | read-only git + test runners | test runs |

Tool calls outside the whitelist are denied by Claude Code's permission system and recorded in `permission_denials`. Extend with `-AllowedTools` / `-DisallowedTools`, or override wholesale with `-PermissionMode`.

## Result Structure

stdout emits a single JSON:

```json
{
  "task_id": "t-20261208-...",
  "status": "ok | timeout | cancelled | task_error | api_error | parse_error | config_error",
  "session_id": "55f58272-...",
  "models": ["<models actually used>"],
  "result": "final answer text",
  "tokens": {"input": 0, "output": 0, "cache_read": 0, "cache_creation": 0},
  "total_cost_usd": 0.0,
  "permission_denials": [],
  "worktree": {"name": "fix-add", "branch": "cc-delegate/fix-add", "path": "..."},
  "error": null
}
```

Exit codes: 0=ok, 20=timeout, 21=cancelled, 22=task/api error, 23=environment/config error. Token usage is a client-side estimate and may differ from the actual bill.

## Design Decisions

- **Model inheritance**: no `--model` is passed by default; the model configured in `~/.claude/settings.json` is inherited. Explicit switching requires the caller to pass `-Model`. The `models` field reports what actually ran, so silent switching is detectable.
- **Recursion guard**: child processes get `CC_DELEGATE_ACTIVE=1`; calling this script from inside a delegated environment is refused outright.
- **Auth isolation**: `~/.claude/settings.json` is only read (by `doctor`), never written; a subagent cannot change auth through this script.
- **Permission gating**: delegated to Claude Code's native permission system; the script only supplies preset whitelists, and denials are auditable.

The interface evidence base (claude `-p` flags, result JSON fields, permission behavior, session-resume semantics on 2.1.337) is documented in [references/cc-cli-interface.md](references/cc-cli-interface.md).

## Verified Tests

All of the following passed against real API calls (2026-12-08, CC 2.1.337):

| Test | Result |
|---|---|
| doctor environment check | ok; version, path, login state, default model all detected |
| read-only review | review report produced; write restrictions held |
| session resume ×2 | same session_id, full context inherited |
| timeout (25s) | status=timeout; process tree cleaned up |
| cancel + session retention | status=cancelled; pre-generated session_id resumable |
| parallel: 2 modify tasks, isolated worktrees | 2/2 ok; branches conflict-free, main repo untouched |
| Bash whitelist grant | `Bash(sleep:*)` pattern matching worked |
| config-error fallback | invalid cwd returned a config_error JSON instead of crashing |

## Troubleshooting

- **403 "not one of the models ticked ..."**: the model is not enabled on your API proxy/gateway; enable it there. The script never switches models to retry.
- **Task incomplete**: check `permission_denials`, grant the missing tools, re-dispatch.
- **`parse_error` but the task may have finished**: a background process spawned by Claude Code (e.g. a dev server) can hold the output pipe, discarding stdout; recover the result from the session records under `~/.claude/projects`.
- **Leftover processes**: check `status` for PIDs and clean up manually; run long tasks in the background and poll `status`.

## License

[MIT](LICENSE)
