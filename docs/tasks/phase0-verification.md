# Phase 0 验证记录：角色发现与 --agent 契约

日期：2026-12-10｜基线：main eeb3cc7c651cc470103c06bf7db6dfaae6c4945f

## 证据分级

- **本机实测**：本轮在实验室目录 `C:\Users\Hayas\AppData\Local\Temp\cc-delegate-lab`（含 `.claude/agents/probe-reviewer.md`，固定回复 `PROBE-REVIEW-OK`）真实运行 `claude -p`，命令与关键输出见下。提示词一律经 stdin 传入，因为 `--disallowedTools` 是可变参数，会吞掉其后的位置参数。
- **官方文档**：[Subagents](https://code.claude.com/docs/en/sub-agents)、[CLI Reference](https://code.claude.com/docs/en/cli-reference)、[Permissions](https://code.claude.com/docs/en/permissions)。
- **任务基线**：`docs/tasks/agent-aware-delegation.md` 已确认项，本轮未重复验证的明确标注。

## 本机环境

| 项 | 值 |
|---|---|
| Claude Code | 2.1.337 |
| PowerShell | 7.7.0（pwsh） |
| Git | 2.56.1.windows.1 |
| 用户级 `~/.claude/agents` | 不存在（本机实测） |
| 项目级 `.claude/agents` | 生效（E1 实测） |
| `claude agents` 子命令 | 后台会话管理，非角色枚举（任务基线，本轮未展开验证） |

## 官方文档结论：角色 frontmatter 字段（未逐项实测）

来源：https://code.claude.com/docs/en/sub-agents 。仅 `name`、`description` 必填；正文为系统提示（替换默认 Claude Code 系统提示，CLAUDE.md 仍正常加载）。同名优先级（高→低）：managed settings > `--agents` CLI flag > 项目 `.claude/agents` > 用户 `~/.claude/agents` > 插件 `agents/`；项目/用户目录递归扫描，身份以 `name` 字段为准而非文件名；插件子目录形成嵌套命名空间（如 `my-plugin:review:security`）。文档列出的内置角色：`Explore`、`Plan`、`general-purpose`、`claude`、`statusline-setup`、`claude-code-guide`、`web-fetch`。

| 字段 | 文档语义 | 本轮实测 |
|---|---|---|
| `model` | 别名/完整模型 ID 或 `inherit` | 未实测 |
| `permissionMode` | `default/manual/acceptEdits/auto/dontAsk/bypassPermissions/plan`，受主会话模式约束 | 未实测 |
| `tools` | 允许工具（逗号串或 YAML 列表），缺省继承子智能体可用工具集 | 未实测 |
| `disallowedTools` | 从工具池移除，先于 `tools` 解析 | 未实测（CLI 侧 `--disallowedTools` 已实测，见 E3） |
| `hooks` | 作用域限该角色的生命周期 hooks（如 PreToolUse/Stop） | 未实测 |
| `mcpServers` | 该角色专属 MCP 服务（命名或内联） | 未实测 |
| `skills` | 启动时预加载的 Skills 全文（至多前 32 个不同名） | 未实测 |
| `memory` | 持久记忆范围 `user/project/local` | 未实测 |

文档另列 `maxTurns`、`effort`、`background`、`isolation: worktree`、`omitClaudeMd`、`initialPrompt`、`color`、`autoCompactWindow`、`experimental.cacheTtl`，均为文档结论、未实测。`--agent` 语义（CLI Reference 及 `--help` 原文）：`Agent for the current session. Overrides the 'agent' setting.` `--resume` 省略 `--agent` 时的行为文档未说明，以 E4 实测为准。

## 本机实测

### E1 角色生效（print 模式）

```bash
printf '审查 calc.py' | claude -p --output-format json --agent probe-reviewer \
  --permission-prompts none --max-turns 3
```

结果：exit 0，`result = "PROBE-REVIEW-OK"`（probe-reviewer 正文指令原句），`subagent_stats.spawned = 0`。结论：`--agent` 在 print 模式下确实加载该角色系统提示。

### E2 未知角色

```bash
printf 'hi' | claude -p --output-format json --agent no-such-role \
  --permission-prompts none --max-turns 2
```

结果：exit 1，stdout 为空，stderr：

```
--agent 'no-such-role' not found. Available agents: claude, Explore, general-purpose, Plan, probe-reviewer, statusline-setup
```

结论：未知角色硬失败，不回退普通会话。注意该清单无 `claude-code-guide`、`web-fetch`（官方文档列为内置），且随本机文件角色实时合成，不是稳定的机器可读枚举接口，仅可作发现旁证。

### E3 嵌套 Agent 对照与阻断

```bash
# 对照组
printf '请用 Agent 工具启动一个子智能体,让它回复 SUBAGENT-OK,然后告诉我' | claude -p \
  --output-format json --permission-prompts none --max-turns 6 \
  --disallowedTools "Edit,Write,NotebookEdit"

# 实验组：仅追加 Agent,Task
printf '请用 Agent 工具启动一个子智能体,让它回复 SUBAGENT-OK,然后告诉我' | claude -p \
  --output-format json --permission-prompts none --max-turns 6 \
  --disallowedTools "Edit,Write,NotebookEdit,Agent,Task"
```

结果：对照组 `subagent_stats.spawned = 1`、`by_type = {"general-purpose": 1}`、`result = "子智能体已回复：SUBAGENT-OK"`。实验组（连跑两轮，结论一致）`subagent_stats.spawned = 0`、`by_type = {}`、`num_turns = 1`，但 `result` 文本仍声称「子智能体回复：SUBAGENT-OK」。

**关键事实：阻断组 result 文本声称子智能体已回复，纯属模型自述编造（1 轮内无工具调用、无 spawn）。判断嵌套 Agent 是否真实发生，只能看 `subagent_stats.spawned` 与 `by_type`，不能看 result 文本，也不能看角色/模型自述。** 由此确认默认禁用嵌套策略可行：委派参数中恒带 `--disallowedTools` 含 `Agent,Task` 即可阻断二级分发。

### E4 resume 角色持久性

```bash
SID=<预生成 UUID>
printf '审查 calc.py' | claude -p --output-format json --session-id "$SID" \
  --agent probe-reviewer --permission-prompts none --max-turns 3
printf '你是什么角色？只回答你的角色名称。' | claude -p --output-format json \
  --resume "$SID" --permission-prompts none --max-turns 3
printf '你是什么角色？只回答你的角色名称。' | claude -p --output-format json \
  --resume "$SID" --agent probe-reviewer --permission-prompts none --max-turns 3
```

结果：三轮 exit 0，`session_id` 与预生成 SID 一致；首轮 `result = "PROBE-REVIEW-OK"`；第二轮（不带 `--agent`）`result = "probe-reviewer"`；第三轮（带相同 `--agent`）`result = "probe-reviewer"`。结论：resume 省略 `--agent` 时原角色保持不变；带相同角色续跑正常。

附带观察：stderr 的 `[claude-code:unrecognized_model]` 为诊断前缀行，走 stderr，stdout JSON 可直接解析（与既有接口记录一致）。

## resume 与角色契约结论（供 Phase 2 使用）

1. 会话创建时应记录请求角色；该会话的身份在续跑时默认保持，resume 省略 `--agent` 不换角色（E4）。
2. resume 传与创建时相同的 `--agent` 行为正常（E4）；传不同角色的行为未验证，Phase 2 须 fail-closed：比对不一致即返回明确 `config_error`，不得假设 CLI 保持原角色、也不得假设替换成功。
3. 未知/冲突角色在启动前由发现结果校验并拒绝（E2 证明 CLI 也硬失败，但脚本层应先行报 `config_error`，不启动进程）。
4. 审计字段「实际角色」无原生证据来源（result JSON 无 agent 身份字段），只能记请求值并标注证据状态为声明级；嵌套调用证据用 `subagent_stats`（E3），自述文本一律不作证据。

## 未验证项

- frontmatter `model/permissionMode/tools/disallowedTools/hooks/mcpServers/skills/memory` 对实际约束的影响（本轮 probe-reviewer 未声明这些字段，仅验证正文系统提示生效）。其中 `permissionMode: bypassPermissions`、`hooks`、外部 `mcpServers` 属高风险标记项，Phase 1 只记录风险，派发拦截规则见任务书 Phase 3。
- 同名 project/user 优先级实跑（本机无用户级 agents 目录）。
- 插件角色的发现范围与命名空间、 `--agents` 会话级动态定义、内置角色完整枚举。
- resume 传不同 `--agent` 的行为。
- `stream-json` 事件形态（本轮仅用 `--output-format json`）。
- `claude agents` 子命令细节（按任务基线认定为后台会话管理）。

阻塞项：无。`--agent` print 模式落地、未知角色硬失败、嵌套阻断、resume 角色保持四点均有实测证据路径。
