# Claude Code CLI 非交互接口实测记录

依据本机实际版本与官方 CLI Reference / Headless 文档核实,实测日期 2026-12-08。

## 本机环境

| 项 | 值 |
|---|---|
| 版本 | 2.1.337 (Claude Code) |
| npm 包 | `@anthropic-ai/claude-code` 2.1.337 |
| 启动链 | `%APPDATA%\npm\claude.cmd` → `...\node_modules\@anthropic-ai\claude-code\bin\claude.exe`(原生二进制) |
| 认证 | oauth_token(`claude auth status`:`loggedIn: true`),独立于 ZCode 计费 |
| 配置目录 | `~/.claude/`(settings.json 含 hooks、权限、模型配置) |
| 运行时 | Node v26.14.0、PowerShell 7.7.0 可用 |

## 非交互执行

```bash
claude -p --output-format json [选项] < prompt.txt
```

- `-p/--print`:非交互模式,执行完输出并退出,保留原生 Harness(hooks、权限系统、CLAUDE.md、MCP 全部生效)。
- `--output-format json`:stdout 输出单个 result JSON 对象;诊断类前缀行(如 `[claude-code:unrecognized_model] ...`)走 stderr,与 stdout 分离后 stdout 可直接 `JSON.parse`。
- prompt 经 stdin 传入(上限 10MB),避免 Windows 命令行 32K 长度限制与引号转义问题。
- 退出码 0 表示进程正常结束;任务成败看 `is_error` 字段。

## result JSON 关键字段(实测)

```json
{
  "type": "result",
  "subtype": "success",
  "is_error": false,
  "session_id": "55f58272-7aee-4364-8ce8-9c1a3070df2a",
  "result": "最终回答文本",
  "num_turns": 1,
  "duration_ms": 5163,
  "duration_api_ms": 4945,
  "total_cost_usd": 0.111724,
  "usage": {
    "input_tokens": 21673,
    "output_tokens": 119,
    "cache_creation_input_tokens": 0,
    "cache_read_input_tokens": 768
  },
  "modelUsage": {
    "opencode-go/deepseek-v4.1-flash": {
      "inputTokens": 21673,
      "outputTokens": 119,
      "cacheReadInputTokens": 768,
      "cacheCreationInputTokens": 0,
      "thinkingTokens": 0,
      "costUSD": 0.111724
    }
  },
  "permission_denials": [],
  "api_error_status": null,
  "api_error_type": null
}
```

- `session_id`:会话 UUID,配合 `--resume` 恢复;`--session-id <uuid>` 可在启动前指定(实测指定后返回值一致)。
- `usage` / `modelUsage`:Token 用量;`modelUsage` 的 key 为实际使用的模型 ID,可据此校验"未静默换模型"。
- `permission_denials`:被权限系统拒绝的工具调用列表(`{tool_name, tool_use_id, tool_input}`),实测 acceptEdits 模式下未授权的 `Bash(python ...)` 会出现在这里。
- API 层错误(如模型未勾选)时 `is_error: true`,`api_error_status`/`api_error_type` 填充,`result` 为错误信息。

## 会话恢复

```bash
claude -p --output-format json --resume <session_id> < prompt2.txt
```

- `--resume` 按 session ID 机器全局查找,任意工作目录均可恢复(官方文档确认)。
- 恢复后 `session_id` 不变;`usage` 为本轮增量,`total_cost_usd` 覆盖整个会话累计。
- 恢复轮的上下文完整继承(实测:首轮指定回复内容,恢复轮可正确回忆)。

## 任务模式参数

| 需求 | 参数 | 实测结论 |
|---|---|---|
| 只读(审查/架构/排查) | `--disallowedTools "Edit,Write,NotebookEdit"` | 生效:模型拒绝改文件,声明只读约束,文件内容未变 |
| 代码修改 | `--permission-mode acceptEdits` | 生效:Edit 自动批准并写入;Bash 仍按白名单审批 |
| 测试任务需跑命令 | 同上 + `--allowedTools "Bash(python:*) Bash(pytest:*) ..."` | 白名单内免审批;未列入的进入 `permission_denials` |
| 防卡死 | `--permission-prompts none` | 无人应答的权限请求自动拒绝,不会挂起 |
| 结构化输出 | `--json-schema '<schema>'` | 有值时结果在 `structured_output` 字段 |
| 预算上限 | `--max-budget-usd <n>` | 仅 print 模式,超限停止 |

## 模型继承

- 默认不传 `--model`,继承 `~/.claude/settings.json` 的 `model` 与 `env.ANTHROPIC_BASE_URL` 配置(可经 API 代理/网关路由到第三方模型)。
- 实测环境曾出现默认模型在代理侧未启用导致 403(`api_error_type: "permission_error"`,错误信息含 "not one of the models ticked ...")。脚本如实回报 `modelUsage` key,不做静默替换;处置方式是在代理/网关侧启用该模型。

## 进程管理

- Windows 下 npm 安装的真实入口是 `bin\claude.exe`(原生二进制),直接以该 exe 启动进程,便于按 PID 杀进程树。
- 超时/取消:`Process.Kill($true)`(kill entire process tree)。

## 角色与嵌套 Agent(实测,2026-12-10,2.1.337)

完整证据见 `docs/tasks/phase0-verification.md`。本节为接口层速查。

- `--agent <name>`:print 模式下使整个会话以该角色运行(其系统提示替换默认提示);`--help` 原文:`Agent for the current session. Overrides the 'agent' setting.`。项目级 `.claude/agents/<name>.md` 实测生效。
- 未知角色不存在回退:exit 1、stdout 为空,stderr 为 `--agent 'no-such-role' not found. Available agents: claude, Explore, general-purpose, Plan, probe-reviewer, statusline-setup`。该清单随本机文件实时合成且相对文档内置列表不完整,不是稳定枚举接口。
- 嵌套 Agent 工具名为 `Agent`(旧名 `Task` 同样命中禁用);阻断写法:`--disallowedTools "Edit,Write,NotebookEdit,Agent,Task"`。对照实验:`subagent_stats.spawned` 由 1(且 `by_type` 含 `general-purpose`)降为 0。
- ⚠️ `--disallowedTools` 是可变参数,会吞掉其后的位置参数:prompt 一律经 stdin 传入,且该参数放在命令末尾。
- `--resume` 角色持久:省略 `--agent` 续跑保持原角色(实测回答原角色名);带相同 `--agent` 续跑正常。带不同 `--agent` 的行为未验证,调用方应先行比对、fail-closed。
- `subagent_stats` 字段:`spawned`(实际启动的子智能体数)、`by_type`(按类型计数)、`max_depth`、`requested`、`completed/failed/killed/refused`。判断嵌套是否真实发生只看 `spawned`/`by_type`:实测阻断组 `num_turns=1`、`spawned=0`,但 result 文本仍声称子智能体已回复——自述文本不可信,不能作证据。
