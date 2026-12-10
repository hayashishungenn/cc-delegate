# cc-delegate

English | [简体中文](README.zh-CN.md)

Delegate tasks to the local Claude Code CLI (`claude -p`) as a subagent — a pure Skill + Shell dispatcher with no MCP layer, no SDK, and zero writes to Claude Code's auth or model configuration.

Typical scenario: a driving agent (ZCode / Claude Code / any other harness) decomposes work into code review, architecture analysis, bug investigation, code modification or test tasks, dispatches them to the local authenticated Claude Code, then accepts the structured results back. Both harnesses keep independent auth and independent billing, and Claude Code keeps its native harness intact (hooks, permission system, CLAUDE.md and MCP all stay active).

## Features

- **Five task modes**: `review` (read-only review) / `arch` (architecture analysis) / `debug` (bug investigation) / `modify` (code modification) / `test` (test runs), each with a built-in tool whitelist, gated by Claude Code's native permission system; every mode disables nested agents (`Agent`/`Task`) by default, and PowerShell/Bash access is narrowly scoped per mode (`review`/`arch`: read-only git plus read-only PowerShell commands such as `PowerShell(git log:*)`; `debug`/`test`: additionally named test runners and `Bash(pwsh -File:*)`)
- **Agent-aware delegation**: the read-only `agents` command discovers locally installed roles; `run -Agent` and per-task `agent` in `batch` select the main-session role explicitly, and unknown, conflicting or unsafe roles fail with `config_error` before launch — never a silent fallback to a plain session or another role
- **Single task / parallel batch**: `batch` runs tasks as concurrent processes with per-task PID, timeout and cancellation; `max_parallel` is validated to 1..16 (default 4)
- **Git worktree isolation**: parallel code-modification tasks each get their own worktree and `cc-delegate/<name>` branch; merges and commits stay with the caller
- **Session resume**: session IDs are pre-generated and registered at launch, so a cancelled or timed-out task can still be resumed; a recorded session role is preserved on resume
- **Timeout & cancel**: per-task process-tree kill; `cancel` locates the PID through the task registry
- **Structured results**: a single JSON envelope with the final answer, session_id, status, four token-usage counters, cost, `permission_denials`, the models actually used (guards against silent model switching), and role audit fields (`agent_requested`/`agent_resolved`/`agent_evidence_status`/`effective_policy`)
- **Safety constraints**: inherits the model/API configured in Claude Code by default (no `--model` passed); recursive calls to this script are hard-blocked by an environment guard and native nested agents are blocked by tool rules; unsafe roles are rejected unless `-AllowUnsafeAgent` is given explicitly; `~/.claude` auth config is never written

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

## Agent-Aware Delegation

The driving agent (ZCode) works in this order: discover roles first, write a task list per task, dispatch, then verify the audit fields and the models actually used. Role selection is done by the driving agent directly — no second model call for classification, and no built-in list of third-party roles.

### Discover roles: `agents`

```bash
pwsh .../cc-delegate.ps1 agents -Cwd /path/to/repo
```

- Read-only: starts no `claude -p`, makes no API calls, executes no role body/hooks/installers, and writes nothing to `~/.claude` or any other config.
- Stdout is a single JSON object: `agents[]` (each with `name`/`description`/`source`/`scope`/`model_declared`/`tools_declared`/`available`/`conflicts`/`risks`/`evidence`), `warnings[]` (bad frontmatter, missing `name`, unreadable entries, encoding problems; each with path and reason), and `scanned` (per-scope status for project/user/plugin/builtin).
- Scan order: project `.claude/agents` > user `~/.claude/agents` > plugin (best effort). Identity comes from the frontmatter `name`; on conflicts the higher-priority definition wins and the shadowed ones are listed in that entry's `conflicts`. Plugin namespaced names (e.g. `ns:review`) are preserved as-is.
- When plugin or built-in roles cannot be enumerated reliably, `scanned.plugin` / `scanned.builtin` are reported as `unknown` — an empty list is never presented as a complete enumeration. Attributes that cannot be confirmed (e.g. an undeclared model) are `null` (unknown), never guessed.
- In an empty directory, `agents` is an empty array.

### Explicit dispatch: `run -Agent` and batch `agent`

```bash
pwsh ... cc-delegate.ps1 run -Mode review -Agent probe-reviewer -PromptFile task.md -Cwd /path/to/repo
```

```json
{
  "max_parallel": 4,
  "tasks": [
    {"id": "review-a", "mode": "review", "agent": "probe-reviewer", "prompt_file": "t1.md", "cwd": "/repo"},
    {"id": "fix-b",    "mode": "modify", "prompt_file": "t2.md", "cwd": "/repo", "worktree": "fix-b"}
  ]
}
```

- A task without `agent` keeps the legacy plain-session behavior (`run` without `-Agent`; existing `tasks.json` files need no changes). One batch may mix different roles and role-less tasks.
- When a role is given it is passed natively as `--agent` for that independent session (its system prompt, tools and permissions), via an argument array rather than string concatenation.
- Name validation: colon-separated namespace segments map to subdirectories (e.g. `ns:foo` → `.claude/agents/ns/foo.md`); names containing path separators, whitespace, `..`, or starting with `-` are a `config_error`. Unknown, conflicting or unsafe roles return `config_error` before any process starts — never a silent fallback to another role or a plain session.
- A role's own configuration (model, permission mode, ...) must not widen the task-mode constraints; conflicts are settled by pre-launch validation.

### Resume role rules

- Session with a recorded role: `resume` without `-Agent` continues with the recorded role; the same `-Agent` continues normally; a different `-Agent` is a `config_error` — the system role is never swapped silently.
- Legacy session without a recorded role: introducing a new role is refused (`-Agent` → `config_error`); without `-Agent` the script notes this on stderr and continues as a plain session.

### Unsafe roles and `-AllowUnsafeAgent`

Roles declaring `permissionMode: bypassPermissions`, `hooks`, `mcpServers` or similar high-risk settings are rejected with `config_error` by default. Using one requires an explicit `-AllowUnsafeAgent` from the user or a supervisor (per task in batch: `allow_unsafe_agent: true`). The switch is off by default and is never inferred from the role file's mere existence.

### Nested agents disabled by default

Two independent guards:

- Recursive calls to this script: refused by the `CC_DELEGATE_ACTIVE=1` environment guard.
- Native nested dispatch: the delegated session's `--disallowedTools` includes `Agent` and `Task` by default. `--agent` selects the main session's role; it does not authorize that session to spawn subagents.

Whether nesting really happened is judged by the native `subagent_stats.spawned`/`by_type`, never by claims in the result text (with no tool calls, the model text may still claim a subagent replied).

### Concurrency ceiling

`max_parallel` must be in 1..16 (default 4); values above 16 return `config_error` and start nothing. Parallel write tasks must each carry an independent `worktree`; duplicate task IDs / worktree names conflict with `config_error`. No cross-batch global limit is built in this revision — the caller orchestrates phases (the DAG stays with the driving agent).

> **16-way concurrency is unverified**: 16 is a configuration ceiling, not a verified capacity. Real-API parallel evidence reaches 8-way (2026-12-10, short prompts; see Verified Tests); 16-way has not been run against the real API. Mock concurrency results must not be presented as real capacity proof.

## Task Modes

| Mode | File writes | Allowed Bash | Use case |
|---|---|---|---|
| `review` | blocked | read-only git | code review |
| `arch` | blocked | read-only git | architecture analysis |
| `debug` | blocked | read-only git + test runners | bug investigation (can run repros, cannot edit files) |
| `modify` | allowed (acceptEdits) | read-only git | code modification (commits stay with the caller) |
| `test` | allowed (acceptEdits) | read-only git + test runners | test runs |

Tool calls outside the whitelist are denied by Claude Code's permission system and recorded in `permission_denials`. Extend with `-AllowedTools` / `-DisallowedTools`, or override wholesale with `-PermissionMode`.

Two hard constraints apply to all five modes:

- **Nested agents disabled**: every mode's disallowed tools include the native `Agent` and `Task` (incl. the legacy alias), so a delegated session cannot spawn second-level subagents. This is a separate layer from the `CC_DELEGATE_ACTIVE` recursion guard for this script.
- **Narrow PowerShell/Bash grants**: on this machine Claude Code exposes two shell tools, `Bash` and `PowerShell`, and the whitelist lists both. `review`/`arch`: Bash gets read-only git patterns only, and the PowerShell tool gets read-only git plus read commands (`PowerShell(git log:*)`, `PowerShell(Get-Content:*)`, ...) — never `PowerShell(pwsh:*)` in these modes. `debug`/`test` additionally grant named test-runner patterns (on the Bash side including `Bash(pwsh -File:*)`; PowerShell-tool test-command patterns). No mode grants unrestricted `Bash(pwsh:*)`, `Bash(powershell:*)`, `Bash(*)` or `PowerShell(*)`. `allowedTools` is a pre-authorization rule, not a visibility boundary; enforcement stays with Claude Code's permission system.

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
  "agent_requested": "probe-reviewer",
  "agent_resolved": "probe-reviewer",
  "agent_source": "project",
  "agent_evidence": "unverified",
  "effective_policy": {"mode": "review", "permission_mode": null, "disallowed_agents": "Agent,Task", "preset_mode": "review"},
  "agent_model_declared": null,
  "subagent_event_summary": {"spawned": 0, "max_depth": 0, "failed": 0},
  "worktree": {"name": "fix-add", "branch": "cc-delegate/fix-add", "path": "..."},
  "error": null
}
```

Exit codes: 0=ok, 20=timeout, 21=cancelled, 22=task/api error, 23=environment/config error. Token usage is a client-side estimate and may differ from the actual bill.

Role audit fields:

- `agent_requested`: the role the caller asked for; empty when no role was requested.
- `agent_resolved` / `agent_source`: the pre-launch resolution result (resolved role name and source scope project/user/plugin). When validation fails (unknown/conflicting role) the task is a `config_error` and no plain-session result is produced.
- `agent_evidence`: evidence status for the actual role — `unverified` when the role was resolved from a definition file but its actual application has no native attestation, `unknown` when no role was requested or nothing can be confirmed. The native result JSON carries no agent-identity field, so the `--agent` request value, a role's self-description, or `modelUsage` alone do not prove a subagent actually ran. Nested calls are evidenced by `subagent_event_summary` (from native `subagent_stats`).
- `effective_policy`: the policy actually in force (`mode`, `permission_mode`, `disallowed_agents`, `preset_mode`), for item-by-item verification at acceptance time.
- `agent_model_declared`: the model declared in the role's frontmatter, if any (`null` when not declared).
- `models` / `model_usage`: models actually used and their usage. A mismatch with the agreed model is a failure signal: stop related downstream scheduling instead of silently re-dispatching on another model.

## Design Decisions

- **Model inheritance**: no `--model` is passed by default; the model configured in `~/.claude/settings.json` is inherited. Explicit switching requires the caller to pass `-Model`. The `models` field reports what actually ran, so silent switching is detectable.
- **Recursion guard**: child processes get `CC_DELEGATE_ACTIVE=1`; calling this script from inside a delegated environment is refused outright.
- **Auth isolation**: `~/.claude/settings.json` is only read (by `doctor`), never written; a subagent cannot change auth through this script.
- **Permission gating**: delegated to Claude Code's native permission system; the script only supplies preset whitelists, and denials are auditable. Whitelists are pre-authorization rules; no OS-level file sandbox is claimed.
- **Nested-agent blocking**: the recursion guard (`CC_DELEGATE_ACTIVE`, for calls to this script) and the native tool ban (`Agent`/`Task` in disallowedTools) are two independent layers; selecting a main-session role never authorizes second-level dispatch inside that session.
- **Unsafe roles fail closed**: `bypassPermissions`, `hooks`, `mcpServers` and similar declarations are refused at launch unless `-AllowUnsafeAgent` is explicit; unknown/conflicting roles are likewise refused before launch, with no silent fallback.
- **Concurrency boundary**: the `max_parallel` ceiling of 16 is a validation boundary, not a capacity promise; 16-way real-API runs are unverified (see Verified Tests).

The interface evidence base (claude `-p` flags, result JSON fields, permission behavior, session-resume semantics on 2.1.337) is documented in [references/cc-cli-interface.md](references/cc-cli-interface.md).

## Verified Tests

Real-API verification and mock verification are different kinds of evidence and are recorded separately below; they must not be conflated.

### Real-API tests

All of the following passed against real API calls (2026-12-08 and 2026-12-10, CC 2.1.337):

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
| role dispatch (`-Agent probe-reviewer`) | role system prompt applied (fixed reply); audit fields present |
| nested-agent block | `subagent_event_summary.spawned = 0` (result text may still claim a subagent replied) |
| mixed 2-way batch (with/without role) | 2/2 ok |
| resume role rules | same-role resume ok; different role rejected with `config_error` |
| 8-way parallel (real API) | 8/8 ok, wall clock 11.7 s, max overlap 8, single model, no 429/503 |

Real parallel evidence reaches 8-way (2026-12-10, short prompts). 16-way real-API runs have not been performed; the 16-way ceiling is a configuration validation value.

### Mock test suite (no real API calls)

`tests/run-tests.ps1` injects a fake CLI via `CC_DELEGATE_CLAUDE_EXE` (fixed result JSON out; launch arguments written line-by-line to `args.txt` beside it) and makes no real API calls. Fixture roles are copied into a temporary project at run time; each child process gets a temporary `USERPROFILE` and state directory, so the real `~/.claude` is never written. The temporary directory is removed afterwards (`-KeepWorkDir` keeps it for debugging).

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File tests/run-tests.ps1
# prints per-case [PASS]/[FAIL]/[SKIP] lines plus a SUMMARY; exit 0 = no FAIL, 1 = any FAIL or missing environment
```

Coverage:

| Case group | Assertions |
|---|---|
| doctor | output is valid JSON with `ok=true` |
| run without a role | `args.txt` contains no `--agent` |
| run with `-Agent probe` | `args.txt` contains adjacent `--agent` / `probe` |
| unknown role / illegal names (`../evil`, containing a space) | `config_error`, exit code 23, fake CLI not started |
| unsafe role (`bypassPermissions`) | rejected by default; `-AllowUnsafeAgent` allows it and passes `--agent` |
| mixed batch | agent and role-less tasks both `ok`, with correct per-task launch-argument snapshots |
| batch ceiling & conflicts | `max_parallel=17` is `config_error` and starts nothing; the conflicting task of a duplicate worktree name is `config_error` |
| `agents` discovery | fixture tree with a Chinese-named role, bad frontmatter and a duplicate name yields valid JSON with warnings/conflicts present; empty directory yields an empty `agents` array |
| audit fields & nested ban | envelope carries `agent_requested`/`agent_resolved`/`effective_policy`; `disallowedTools` contains `Agent`/`Task`; review mode grants no unrestricted PowerShell/Bash and includes the read-only `PowerShell(git log:*)` whitelist |
| batch 16-way mock | 16 tasks at `max_parallel=16`: all 16 ok, ids complete and unique |
| batch refill (20 tasks / 16 slots) | 20 tasks all ok, queue refill loses nothing and duplicates nothing |
| timeout path | fake CLI sleeps via `CC_DELEGATE_FAKE_SLEEP_MS`; asserts `status=timeout` (PASS) |

A mock pass proves argument passing and configuration validation against the fake CLI only. It does not prove a role actually took effect in a real session, that the model was not switched, that nested-agent blocking works in the real permission system, or any concurrency capacity; those require real-API envelopes, audit fields and `permission_denials` evidence. The pass/fail counts of a given run are whatever that run's `SUMMARY` and exit code say — the table above registers coverage, not a promised result.

## Troubleshooting

- **403 "not one of the models ticked ..."**: the model is not enabled on your API proxy/gateway; enable it there. The script never switches models to retry.
- **Role `config_error`**: for unknown, conflicting or illegal role names, run `agents -Cwd <dir>` and check the listing, warnings and conflict entries first. An explicitly requested role that fails validation must not be silently re-dispatched as a plain session — fix the name or definition, then re-dispatch.
- **Unsafe role rejected**: roles declaring `bypassPermissions`/`hooks`/`mcpServers` are refused by default; add `-AllowUnsafeAgent` only after the risk is understood and the user or a supervisor has decided — never to make a run "just pass".
- **Resume role conflict**: `-Agent` differing from the recorded session role, or a new role on an unrecorded legacy session, returns `config_error`; omit `-Agent` on resume to continue with the recorded role.
- **`max_parallel` over the ceiling**: values above 16 return `config_error` and start nothing; lower the ceiling to 16 or less. Being configurable up to 16 does not mean 16-way real capacity is verified.
- **429/503**: record the reason; never automatically replay a task that may already have written files, and never switch models to bypass quota — check `status` plus session/worktree state before deciding on resume or re-dispatch (see docs/tasks/phase3-4-notes.md).
- **Task incomplete**: check `permission_denials`, grant the missing tools, re-dispatch.
- **`parse_error` but the task may have finished**: a background process spawned by Claude Code (e.g. a dev server) can hold the output pipe, discarding stdout; recover the result from the session records under `~/.claude/projects`.
- **Leftover processes**: check `status` for PIDs and clean up manually; run long tasks in the background and poll `status`.

## License

[MIT](LICENSE)
