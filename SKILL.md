---
name: cc-delegate
description: Delegate tasks to the local Claude Code CLI as a subagent. Use when the user asks to hand off work to Claude Code / CC CLI / claude 子代理 (code review, architecture analysis, bug investigation, code modification, test runs), to run tasks in parallel with isolated git worktrees, or to resume/inspect/cancel such delegated sessions. ZCode owns task decomposition, scheduling, acceptance and git commits; Claude Code executes in its native harness.
metadata:
  version: "1.0.0"
---

# cc-delegate:ZCode 委派本机 Claude Code CLI

把子任务交给本机已认证的 Claude Code CLI(`claude -p`)执行,保留其原生 Harness(hooks、权限系统、CLAUDE.md、MCP 全部生效)。两者独立认证、独立计费:CC 走它自己的配置与配额,不触碰 ZCode 的模型配置,反之亦然。

执行脚本:`scripts/cc-delegate.ps1`(PowerShell 7,UTF-8 无 BOM)。接口实测记录见 [references/cc-cli-interface.md](references/cc-cli-interface.md)。

## 职责边界

- **ZCode(本 Skill 的使用者)**:任务拆解、决定委派范围、调度、结果验收、Git 提交与合并。
- **Claude Code(被委派方)**:在指定工作目录内完成任务本身,回传结果。默认继承 CC 已配置的模型与 API,不传 `--model`;需要显式换模型时必须由用户明确指定并写进调用参数,静默换模型被禁止。
- **递归委派被禁止**:委派出去的任务不得再发起 cc-delegate 调用(脚本带 `CC_DELEGATE_ACTIVE=1` 环境守卫,二次调用直接拒绝)。子代理不得被要求修改 `~/.claude` 下的认证或模型配置。

## 调用方式

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File \
  "$HOME/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1" <command> [参数]
```

复杂 prompt 先写入 UTF-8 文件再用 `-PromptFile` 传入,避免多层引号转义。

### doctor:环境检查

```bash
pwsh .../cc-delegate.ps1 doctor
```

输出 JSON:claude 路径、版本、settings 中的默认模型、登录状态、状态目录。委派前先跑一次确认环境。

### 先发现角色,再派发(主代理自动匹配)

每个项目首次派发前,ZCode 先用角色发现命令(`agents`)获取该 `Cwd` 下可用角色清单,再依据任务类型、角色描述、声明的权限与模型、可写范围、任务间依赖选择角色。选择由 ZCode 主代理直接完成,不引入第二次模型调用做分类,不内置第三方固定角色名单。

生成任务清单时,每条任务写明 `agent`、选择理由、输入、输出路径与验收条件。优先专用角色;无合适角色时明确记录缺失,由 ZCode 选择普通会话(不写 `agent`)继续。显式指定角色派发失败(未知、重名冲突、危险配置)返回 `config_error`,不得回退普通会话或改用其他角色重派。

主会话角色(`--agent`,决定本次 CLI 会话的系统提示、工具与权限)与 CC 内部 Agent 调用是两件事:指定 `--agent` 只决定启动哪种角色的独立会话,不等于该会话内部能再启动子智能体;禁止递归委派的守卫同样适用。

#### agents:发现角色清单

```bash
pwsh .../cc-delegate.ps1 agents -Cwd C:/repo
```

- 纯只读:不启动 `claude -p`、不发起 API 调用、不执行角色正文/hooks/安装器、不写 `~/.claude` 或任何配置;无持久缓存。
- 输出单个 JSON:`agents[]`(每项含 `name`(frontmatter 身份,非文件名)、`description`、`source`(project/user/plugin)、`scope`、`model_declared`、`tools_declared`、`available`、该条目的 `conflicts`(同名被遮蔽定义)、`risks`(如 `permission_mode_bypass`/`hooks_present`/`mcp_servers_present`/`tools_include_agent`/`model_hardcoded`)、`evidence`(形如 `file:<绝对路径>`))、`warnings[]`(坏 frontmatter、缺 `name`、无权限、编码异常,每项含 path 与 reason)、`scanned`(project/user/plugin/builtin 扫描域状态 `ok`/`missing`/`unreadable`/`unknown`)和实际生效的 `cwd`。
- 优先级(高→低):项目 `.claude/agents` > 用户 `~/.claude/agents` > 插件(尽力而为);重名时胜出定义进 `agents[]`,被遮蔽定义只出现在其 `conflicts` 里。插件命名空间名原样保留(如 `my-plugin:review:security`)。
- 插件/内置角色无法可靠枚举时,`scanned.plugin` / `scanned.builtin` 为 `unknown`,不得用空清单冒充完整枚举;未声明/不可确认的属性为 `null`(unknown),不猜测继承结果。
- 空目录输出 `agents: []`;坏文件只记 warning 并跳过该文件,不中断扫描。
- 派发前的角色名仍以 `run -Agent` / `batch` 启动校验为准:冒号命名空间段映射子目录(如 `ns:foo` → `.claude/agents/ns/foo.md`),`agents` 清单只提供候选,不替代启动校验。

#### 派发流程(每批任务固定动作)

1. `doctor` 确认环境(Claude 路径、版本、登录态、默认模型)。
2. `agents -Cwd <工作目录>` 获取角色清单;记录 warnings/conflicts,坏文件与重名先处理再选角。
3. 按任务类型、角色描述、声明权限/模型、可写范围、任务依赖选角;每条任务写明 `agent`(或明确不用角色)、选择理由、输入、输出路径、验收条件。
4. 无合适角色时记录缺失并走普通会话;显式指定后校验失败(`config_error`)不回退、不换角重派,先修正清单。
5. 单任务用 `run -Agent`,多任务用 `batch`(`tasks[].agent` 可逐条不同);并行写任务各带独立 `worktree`;`max_parallel` 合法范围 1..16,默认 4,大于 16 返回 `config_error` 且不启动(8 路真实 API 已验证,16 路未验证,只按配置上限理解)。
6. 回收 envelope 后逐项核对审计字段与实际模型(见验收清单),再做 diff/结果验收与提交;429/503 不自动重放可能已写文件的任务。

### run:单任务执行

```bash
pwsh .../cc-delegate.ps1 run -Mode review -PromptFile task.md -Cwd C:/repo -TimeoutSec 900
```

| 参数 | 说明 |
|---|---|
| `-Mode` | `review` 只读审查 / `arch` 架构分析 / `debug` Bug 排查 / `modify` 代码修改 / `test` 测试任务,详见下方模式表 |
| `-Prompt` / `-PromptFile` | 任务指令;长指令用文件(UTF-8) |
| `-Cwd` | CC 的工作目录(默认当前目录) |
| `-TimeoutSec` | 超时秒数(默认 900),超时杀进程树,status=timeout |
| `-SessionId` | 指定新会话 UUID(可选);不指定则 CC 自己分配 |
| `-Resume` | 恢复已有会话(等价 `resume` 命令) |
| `-Model` | 显式指定模型;**留空继承 CC 配置**,这是默认行为 |
| `-Agent <name>` | 指定主会话角色(可选);留空走普通会话。名称含冒号的按命名空间子目录解析(如 `ns:foo` → `.claude/agents/ns/foo.md`),含路径分隔符、空白或 `..` 直接 `config_error`;未找到、重名冲突、含 `bypassPermissions`/`hooks`/`mcpServers` 声明时启动前返回 `config_error`,禁止静默回退。确需使用危险角色时由用户或监督者显式传 `-AllowUnsafeAgent`(默认关闭) |
| `-AllowUnsafeAgent` | 显式放行带危险配置的角色(默认关闭) |
| `-Worktree <name>` | 在独立 git worktree 中执行(见下) |
| `-MaxBudgetUsd` / `-MaxTurns` | 预算/轮次上限(可选) |
| `-AllowedTools` / `-DisallowedTools` | 追加工具白/黑名单,逗号分隔 |
| `-OutFile` | 额外把结果 JSON 写到文件 |

**模式表**(脚本内置白名单;CC 权限系统实际把关,未授权的调用进 `permission_denials`)：

> 时长提示:ZCode 的 Bash 工具前台单次上限 600 秒。预计超过 10 分钟的任务用后台方式跑 `run`/`batch`,配 `status` 轮询;或拆成多个子任务分批派发。

| 模式 | 文件写入 | 嵌套 Agent | 允许的 Bash(PowerShell 白名单) | 典型用途 |
|---|---|---|---|---|
| `review` | 禁 | 禁用 `Agent`、`Task` | Bash git 只读;PowerShell 工具仅只读 git 与只读读取命令(如 `PowerShell(Get-Content:*)`),无 `PowerShell(pwsh:*)` | 代码审查 |
| `arch` | 禁 | 禁用 `Agent`、`Task` | 同 review | 架构分析 |
| `debug` | 禁 | 禁用 `Agent`、`Task` | 上述只读集 + 列明测试运行器(含 `Bash(pwsh -File:*)` 与 PowerShell 工具测试命令模式) | Bug 排查(可跑复现,不改文件) |
| `modify` | 允(acceptEdits) | 禁用 `Agent`、`Task` | Bash git 只读;PowerShell 工具仅只读 git 与只读读取命令 | 代码修改(提交由 ZCode 做) |
| `test` | 允(acceptEdits) | 禁用 `Agent`、`Task` | 只读集 + 列明测试运行器(同 debug) | 测试任务 |

两点全模式约束:

- **嵌套 Agent 默认禁用**:五种模式的禁用工具都含原生 `Agent` 与旧别名 `Task`,委派会话不得再启动二级子智能体。这与 `CC_DELEGATE_ACTIVE=1` 拒绝再次调用本脚本的守卫是两层防护:前者管 CC 内部 Agent 工具,后者管 cc-delegate 脚本本身。主会话 `--agent` 只决定本次会话角色,不解除嵌套禁用。
- **PowerShell 只窄放行**:`Bash` 与 `PowerShell` 是两个不同的 shell 工具名,Bash 规则覆盖不到 PowerShell 工具,白名单须分别列明。`review`/`arch`/`modify` 的 PowerShell 工具条目仅只读 git(`PowerShell(git log:*)` 等)与只读读取命令(`PowerShell(Get-Content:*)`、`PowerShell(Get-ChildItem:*)`、`PowerShell(Test-Path:*)`、`PowerShell(Select-String:*)` 等),不含 `PowerShell(pwsh:*)`;`debug`/`test` 在只读集之上另加列明的测试运行器(Bash 侧 `Bash(pwsh -File:*)` 等,PowerShell 工具侧测试命令模式)。任何模式都不放行无限制的 `Bash(pwsh:*)`、`Bash(powershell:*)`、`Bash(*)` 或 `PowerShell(*)`。角色配置不得借此扩大模式约束;`allowedTools` 是预授权规则,不等同于工具不可见,实际把关仍在 CC 权限系统,`permission_denials` 会记录越界调用。

### resume:会话恢复

```bash
pwsh .../cc-delegate.ps1 resume -Resume <session_id> -PromptFile followup.md -Cwd C:/repo
```

任意目录都可恢复(机器全局查找);上下文完整继承。取消的任务会话不丢,照样能 resume。

resume 的角色规则:注册表里已记录会话角色时,resume 传 `-Agent` 必须与记录一致,否则 `config_error`;不传 `-Agent` 时沿用已记录角色续跑。未记录角色的旧会话允许 resume,但不得凭空引入新角色(传 `-Agent` 直接 `config_error`),脚本在 stderr 说明后按普通会话续跑。

### batch:多任务并行

tasks.json:

```json
{
  "max_parallel": 2,
  "tasks": [
    {"id": "fix-add", "mode": "modify", "prompt_file": "t1.md", "cwd": "C:/repo", "worktree": "fix-add", "timeout_sec": 1800, "agent": "<角色名>", "agent_reason": "选它的理由", "output": "验收看 diff", "acceptance": "测试通过"},
    {"id": "review-note", "mode": "review", "prompt_file": "t2.md", "cwd": "C:/repo"}
  ]
}
```

```bash
pwsh .../cc-delegate.ps1 batch -TasksFile tasks.json -OutFile results.json
```

进程级并行,每个任务独立 PID、独立超时/取消/日志。**并行代码修改必须各带独立 `worktree`**,避免文件冲突;只读任务可共享目录。每条任务可单独带 `agent` 字段(同一批可混用不同角色);不带 `agent` 的任务保持旧版普通会话行为,旧 `tasks.json` 无需改动即可继续跑。`agent_reason`/`output`/`acceptance` 是给 ZCode 的任务清单约定字段,脚本不消费,供验收时核对。

并发与冲突规则:`max_parallel` 合法范围 1..16,默认 4;大于 16 返回 `config_error` 且不启动任何任务。重复任务 ID、重复 `worktree` 名由冲突校验拦截(`config_error`),不靠启动先后碰运气。16 路是配置上限,真实 API 未验证(真实并行证据为 8 路,2026-12-10,见 docs/tasks/phase5-concurrency-report.md),不得把 mock 结果称为 16 路容量证明。429/503 只记录原因:确认未产生副作用的请求才允许有界处理,可能已写文件的任务不自动重放、不换模型绕过限额,先核对会话与 worktree 状态再决定 resume 或重派。

### status / cancel

```bash
pwsh .../cc-delegate.ps1 status                    # 列出任务、状态、PID、会话 ID
pwsh .../cc-delegate.ps1 cancel -TaskId <task_id>  # 杀进程树,置 cancelled,会话保留可 resume
```

### worktree:Git 工作树管理

```bash
pwsh .../cc-delegate.ps1 worktree -WtAction create -Name fix-add -Cwd C:/repo   # 建 <repo>-wt\fix-add + 分支 cc-delegate/fix-add
pwsh .../cc-delegate.ps1 worktree -WtAction list -Cwd C:/repo
pwsh .../cc-delegate.ps1 worktree -WtAction remove -Name fix-add -Cwd C:/repo [-DeleteBranch] [-WtForce]
```

worktree 位于仓库同级 `<repo>-wt\<name>`,不污染仓库内目录。`run`/`batch` 带 `-Worktree` 时自动创建并把 `cwd` 切进去;结果 JSON 的 `worktree` 字段回传分支与路径,供 ZCode 验收后合并:

```bash
git -C C:/repo merge cc-delegate/fix-add   # 验收通过后由 ZCode 执行
```

## 结果结构

stdout 输出单个 JSON(envelope):

```json
{
  "task_id": "t-20261208-...",
  "mode": "modify",
  "status": "ok | timeout | cancelled | task_error | api_error | parse_error | config_error",
  "session_id": "55f58272-...",
  "models": ["opencode-go/deepseek-v4.1-flash"],
  "result": "最终回答文本",
  "tokens": {"input": 21673, "output": 119, "cache_read": 768, "cache_creation": 0},
  "total_cost_usd": 0.111724,
  "permission_denials": [],
  "agent_requested": "probe-reviewer",
  "agent_resolved": "probe-reviewer",
  "agent_source": "project",
  "agent_evidence": "unverified",
  "effective_policy": {"mode": "modify", "permission_mode": "acceptEdits", "disallowed_agents": "Agent,Task", "preset_mode": "modify"},
  "worktree": {"name": "fix-add", "branch": "cc-delegate/fix-add", "path": "..."},
  "error": null
}
```

- `agent_requested` 为调用方请求的角色(未指定时为空);`agent_resolved` / `agent_source` 为启动前解析结果(解析出的角色名与来源作用域 project/user/plugin)。未知/冲突角色在启动前 `config_error`,不会产生普通会话结果冒充已派发角色。
- `agent_evidence` 为实际角色证据状态:角色已从定义文件解析并启动时为 `unverified`(未经行为验证),未请求或无法确认时为 `unknown`。原生 result JSON 无 agent 身份字段,`--agent` 请求值、角色自述、`modelUsage` 都不能证明子智能体实际被调用,不编造实际角色。嵌套是否真实发生看原生 `subagent_stats`(封装为 `subagent_event_summary`;被禁用时应为 0,结果文本声称已回复也不作数)。
- `effective_policy` 汇总本次实际生效策略(`mode`、`permission_mode`、`disallowed_agents`、`preset_mode`),验收时据此核对角色配置没有扩大模式约束。
- `models` 来自 `modelUsage` 的 key,用于核对实际模型与约定一致(防静默换模型)。
- `permission_denials` 列出被权限系统拒绝的工具调用——若任务"没做完"先查这里。
- `usage` / `model_usage` 为原始用量明细。Token 用量为客户端估算值,与账单可能有出入。
- 退出码:0=ok,20=timeout,21=cancelled,22=task/api 错误,23=环境/配置错误。

## 验收清单(ZCode 侧)

1. `status` 为 `ok` 才算完成;`timeout`/`cancelled` 用 `resume` 续跑或缩小任务重派。
2. 核对角色审计字段:`agent_requested` 与任务清单中的 `agent` 一致;`agent_resolved` 的角色与来源与 `agents` 发现结果一致;`effective_policy` 与任务模式约束一致(角色配置没有扩大写入/工具范围,`allow_unsafe_agent` 只有显式授权才为真)。任一不符按失败处理,停下核对原因,不直接重派碰运气。
3. 核对 agent 证据状态:`agent_evidence` 为 `unknown` 时,只能确认请求与派发参数,不能声称该角色或其内部子智能体实际运行过;嵌套调用只认 `subagent_stats.spawned`/`by_type`(默认禁用下应为 0,`permission_denials` 中出现 `Agent`/`Task` 被拒属于预期阻断),不认 result 文本自述。需要实际模型证据时看 `models`/`model_usage`,不看角色自述。
4. 核对实际模型:`models`/`model_usage` 与约定模型或继承的 CC 默认模型不符时停下询问用户,不自行换模型重派,也不把结果当作目标模型产出验收。
5. `permission_denials` 非空时判断是否影响任务完整性。
6. 代码修改任务:在 worktree 分支上 `git diff` 验收,通过后 merge 回主分支并提交,再 `worktree remove`。
7. 出现 `api_error` 且信息含 "not one of the models ticked ..." 时,是 API 代理/网关侧模型未启用,报告用户处理,不要换模型重试。429/503 同理:先记录原因并核对副作用,可能已写文件的任务不自动重放。

## 状态与日志

- 状态目录:`<skill>/state/`(`registry/` 任务注册表、`logs/<task_id>.log` 诊断日志、`doctor.json`),位于 skill 目录内并已 gitignore;可用 `-StateDir` 覆盖。
- 注册表每任务一个 JSON:status、PID、session_id、worktree、时间。`cancel` 通过注册表 PID 杀进程树。
