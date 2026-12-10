# cc-delegate

[English](README.md) | 简体中文

把任务委派给本机 Claude Code CLI(`claude -p`)作为子代理执行——一个纯 Skill + Shell 的调度脚本,无需 MCP 层、无需 SDK、不碰 CC 的认证与模型配置。

典型场景:主 Agent(ZCode / Claude Code / 其他 harness)把代码审查、架构分析、Bug 排查、代码修改、测试任务拆解后派给本机已认证的 Claude Code,回收结构化结果并验收提交。两个 harness 各自独立认证、独立计费,Claude Code 保留其原生 Harness(hooks、权限系统、CLAUDE.md、MCP 全部生效)。

## 功能特性

- **五种任务模式**:`review`(只读审查)/ `arch`(架构分析)/ `debug`(Bug 排查)/ `modify`(代码修改)/ `test`(测试),内置工具白名单,由 CC 原生权限系统实际把关;全部模式默认禁用嵌套 Agent(`Agent`/`Task`),PowerShell/Bash 只按模式窄放行(`review`/`arch` 仅只读 git 与只读 PowerShell 命令如 `PowerShell(git log:*)`,`debug`/`test` 另含指定测试运行器与 `Bash(pwsh -File:*)`)
- **角色感知派发**:`agents` 命令只读发现本机已安装角色,`run -Agent` 与 `batch` 的 `tasks[].agent` 精确指定主会话角色;未知、冲突、危险配置启动前返回 `config_error`,不静默回退普通会话或其他角色
- **单任务 / 多任务并行**:`batch` 进程级并行,独立 PID、独立超时与取消;`max_parallel` 合法范围 1..16(默认 4)
- **Git Worktree 隔离**:并行代码修改各占独立 worktree 与 `cc-delegate/<name>` 分支,互不冲突;提交合并由调用方负责
- **会话恢复**:会话 ID 启动时预生成并登记,任务被取消或超时后依然可以 `resume` 续跑;已记录的会话角色在续跑时保持不变
- **超时与取消**:按任务粒度杀进程树;`cancel` 通过任务注册表定位 PID
- **结构化回传**:单 JSON envelope,含最终结果、session_id、执行状态、四项 Token 用量与成本、`permission_denials`、实际使用模型(防静默换模型),以及 `agent_requested`/`agent_resolved`/`agent_evidence`/`effective_policy` 等角色审计字段
- **安全约束**:默认继承 CC 已配置的模型与 API(不传 `--model`);递归调用本脚本由环境守卫硬拒绝,原生嵌套 Agent 由禁用工具规则阻断;危险角色默认拒绝,显式 `-AllowUnsafeAgent` 才放行;不读写 `~/.claude` 的认证配置

## 环境要求

- Windows 10/11 + PowerShell 7(`pwsh`)
- Claude Code CLI(npm 全局安装,已在 `~/.claude/settings.json` 完成认证;实测版本 2.1.337)
- Git(并行代码修改需要)
- 调用方任意:ZCode、Claude Code、CI 脚本,凡是能执行 shell 命令的 harness 都可以

Linux/macOS 未验证,脚本中的进程树终止使用 `Process.Kill($true)`(跨平台可用),worktree 分支语法通用,理论上可跑,欢迎反馈。

## 安装

```bash
git clone https://github.com/hayashishungenn/cc-delegate.git ~/.zcode/skills/cc-delegate
```

作为 ZCode 全局 Skill 使用时放到 `~/.zcode/skills/cc-delegate`;单独当命令行工具用则放任意目录。

前置检查:

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File \
  ~/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 doctor
```

输出 claude 路径、版本、登录状态、默认模型,`ok: true` 即就绪。

## 快速上手

单任务(只读审查):

```bash
printf '%s' "审查 src/auth.py 的安全性,列出问题" > task.md
pwsh -NoProfile -ExecutionPolicy Bypass -File \
  ~/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 \
  run -Mode review -PromptFile task.md -Cwd /path/to/repo -TimeoutSec 900
```

代码修改(独立 worktree):

```bash
pwsh ... cc-delegate.ps1 run -Mode modify -PromptFile fix.md -Cwd /path/to/repo -Worktree fix-auth
# 结果 JSON 的 worktree 字段回传分支名,验收后合并:
git -C /path/to/repo merge cc-delegate/fix-auth
pwsh ... cc-delegate.ps1 worktree -WtAction remove -Name fix-auth -Cwd /path/to/repo -DeleteBranch
```

多任务并行,tasks.json:

```json
{
  "max_parallel": 2,
  "tasks": [
    {"id": "fix-add",   "mode": "modify", "prompt_file": "t1.md", "cwd": "/repo", "worktree": "fix-add",  "timeout_sec": 1800},
    {"id": "review-b",  "mode": "review", "prompt_file": "t2.md", "cwd": "/repo"}
  ]
}
```

```bash
pwsh ... cc-delegate.ps1 batch -TasksFile tasks.json -OutFile results.json
```

会话恢复 / 取消 / 查询:

```bash
pwsh ... cc-delegate.ps1 resume -Resume <session_id> -PromptFile followup.md -Cwd /path/to/repo
pwsh ... cc-delegate.ps1 cancel -TaskId <task_id>
pwsh ... cc-delegate.ps1 status
```

## 角色感知派发

主代理(ZCode)按以下顺序工作:先发现角色、再按任务写清单、逐条派发、最后核对审计字段与实际模型。不通过第二次模型调用做分类,不内置第三方固定角色名单。

### 发现角色:`agents`

```bash
pwsh .../cc-delegate.ps1 agents -Cwd /path/to/repo
```

- 纯只读:不启动 `claude -p`、不发起 API 调用、不执行角色正文/hooks/安装器、不写 `~/.claude` 或任何配置。
- stdout 输出单个 JSON:`agents[]`(每项含 `name`/`description`/`source`/`scope`/`model_declared`/`tools_declared`/`available`/`conflicts`/`risks`/`evidence`)、`warnings[]`(坏 frontmatter、缺 `name`、无权限、编码异常等,每项含 path 与 reason)、`scanned`(project/user/plugin/builtin 各扫描域状态)。
- 扫描范围:项目 `.claude/agents` > 用户 `~/.claude/agents` > 插件(尽力而为);角色身份以 frontmatter `name` 为准,重名时高优先级定义胜出,其余进该条目的 `conflicts`。插件命名空间名(如 `ns:review`)原样保留。
- 插件与内置角色无法可靠枚举时,`scanned.plugin` / `scanned.builtin` 标为 `unknown`,不输出空清单冒充完整枚举;无法确认的属性(如未声明的模型)标为 `null`(unknown),不猜测。
- 空目录下 `agents` 为空数组。

### 精确派发:`run -Agent` 与 `batch` 的 `agent`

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

- 不写 `agent` 的任务保持旧版普通会话行为(`run` 不传 `-Agent`、旧 `tasks.json` 无需改动);同一批任务可混用不同角色或无角色。
- 显式指定时经原生 `--agent` 传入本次独立会话(决定其系统提示、工具与权限),参数以数组传递,不拼字符串。
- 名称校验:冒号命名空间段按子目录解析(如 `ns:foo` → `.claude/agents/ns/foo.md`);含路径分隔符、空白、`..` 或以 `-` 开头直接 `config_error`。未知、重名冲突、危险配置在启动进程前返回 `config_error`,禁止默默改用其他角色或普通会话重派。
- 角色自身配置(模型、权限模式等)不得扩大任务模式约束;与模式冲突时以启动前校验为准。

### resume 的角色规则

- 注册表已记录会话角色:`resume` 不传 `-Agent` 时沿用已记录角色续跑;传了同名角色正常续跑;传不同角色返回 `config_error`,不得悄悄更换系统角色。
- 未记录角色的旧会话:不得凭空引入新角色(传 `-Agent` 直接 `config_error`);不传 `-Agent` 时脚本在 stderr 说明后按普通会话续跑。

### 危险角色与 `-AllowUnsafeAgent`

声明 `permissionMode: bypassPermissions`、`hooks`、`mcpServers` 等高风险配置的角色,默认拒绝派发并返回 `config_error`。确需使用时,由用户或监督者显式传 `-AllowUnsafeAgent`(`batch` 可按任务传 `allow_unsafe_agent: true`)。该开关默认关闭,脚本不因角色文件存在而自动放行。

### 嵌套 Agent 默认禁用

两条守卫互相独立:

- 递归调用本脚本:`CC_DELEGATE_ACTIVE=1` 环境守卫直接拒绝。
- 原生嵌套分发:委派会话的 `--disallowedTools` 默认含 `Agent` 与 `Task`。指定 `--agent` 只决定本次主会话的角色,不表示会话内可以再启动子智能体。

验收嵌套是否真实发生看原生 `subagent_stats.spawned`/`by_type`,不看 result 文本自述(无工具调用时模型文本也可能声称子智能体已回复)。

### 并发上限

`max_parallel` 合法范围 1..16,默认 4;大于 16 返回 `config_error` 且不启动任务。并行写任务必须各带独立 `worktree`,重复的任务 ID / worktree 名冲突返回 `config_error`。跨批次的全局并发限制本轮不建设,由调用方分阶段编排(DAG 由主代理控制)。

> **16 路未验证**:16 是配置上限,不是已验证容量。真实 API 并行验证已到 8 路(2026-12-10,短 prompt 任务,见下方已验证测试表);16 路未做真实 API 测试。mock 并发结果不得表述为真实容量证明。

## 任务模式

| 模式 | 文件写入 | 允许的 Bash | 用途 |
|---|---|---|---|
| `review` | 禁 | git 只读 | 代码审查 |
| `arch` | 禁 | git 只读 | 架构分析 |
| `debug` | 禁 | git 只读 + 测试运行器 | Bug 排查(可跑复现,不改文件) |
| `modify` | 允(acceptEdits) | git 只读 | 代码修改(提交由调用方做) |
| `test` | 允许(acceptEdits) | git 只读 + 测试运行器 | 测试任务 |

未列入白名单的工具调用会被 CC 权限系统拒绝并记入 `permission_denials`;需要放行时用 `-AllowedTools` / `-DisallowedTools` 追加,或 `-PermissionMode` 整体覆盖。

五种模式共有两条硬约束:

- **嵌套 Agent 禁用**:每个模式的禁用工具都含原生 `Agent` 与 `Task`(含旧别名),委派会话不得再启动二级子智能体;这一条与 `CC_DELEGATE_ACTIVE` 的递归脚本守卫是两层不同的防护。
- **PowerShell/Bash 窄放行**:本机 CC 的 shell 工具有 `Bash` 与 `PowerShell` 两个工具名,白名单分别列明。`review`/`arch`:Bash 仅只读 git 模式,PowerShell 工具仅只读 git 与只读读取命令(`PowerShell(git log:*)`、`PowerShell(Get-Content:*)` 等),不放行 `PowerShell(pwsh:*)`。`debug`/`test` 在此基础上另放行列明的测试运行器模式(Bash 侧含 `Bash(pwsh -File:*)`,PowerShell 工具侧含测试命令模式)。任何模式都不放行无限制的 `Bash(pwsh:*)`、`Bash(powershell:*)`、`Bash(*)` 或 `PowerShell(*)`。`allowedTools` 是预授权规则,不等同于工具对模型不可见,实际把关仍在 CC 权限系统。

## 结果结构

stdout 输出单个 JSON:

```json
{
  "task_id": "t-20261208-...",
  "status": "ok | timeout | cancelled | task_error | api_error | parse_error | config_error",
  "session_id": "55f58272-...",
  "models": ["<实际使用的模型>"],
  "result": "最终回答文本",
  "tokens": {"input": 0, "output": 0, "cache_read": 0, "cache_creation": 0},
  "total_cost_usd": 0.0,
  "permission_denials": [],
  "agent_requested": "probe-reviewer",
  "agent_resolved": "probe-reviewer",
  "agent_source": "project",
  "agent_evidence": "unverified",
  "effective_policy": {"mode": "review", "permission_mode": null, "disallowed_agents": "Agent,Task", "preset_mode": "review"},
  "worktree": {"name": "fix-add", "branch": "cc-delegate/fix-add", "path": "..."},
  "error": null
}
```

退出码:0=ok,20=timeout,21=cancelled,22=task/api 错误,23=环境/配置错误。Token 用量是客户端估算值,与账单可能有出入。

角色审计字段语义:

- `agent_requested`:调用方请求的角色名;未指定角色时为空。
- `agent_resolved` / `agent_source`:启动前解析结果(解析出的角色名与来源作用域 project/user/plugin)。未知、冲突未通过校验时任务直接 `config_error`,不产生普通会话结果。
- `agent_evidence`:实际角色的证据状态。原生 result JSON 没有 agent 身份字段:角色已从定义文件解析并启动时为 `unverified`(未经行为验证),未请求角色或无法确认时为 `unknown`。仅凭 `--agent` 请求值、角色自述或 `modelUsage` 不能证明某个子智能体实际被调用,不得编造实际角色。嵌套调用证据看原生 `subagent_stats`(封装为 `subagent_event_summary`)。
- `effective_policy`:本次实际生效策略(`mode`、`permission_mode`、`disallowed_agents`、`preset_mode`),用于验收时与请求逐项核对。
- `models` / `model_usage`:实际运行模型与用量明细。实际模型与约定不一致是失败信号,应停止后续相关调度,不静默换模型重派。

## 设计决策

- **模型继承**:默认不传 `--model`,继承 `~/.claude/settings.json`;显式换模型必须调用方传 `-Model`。结果 `models` 字段回报实际模型,便于核对未被静默替换。
- **递归防护**:子进程环境注入 `CC_DELEGATE_ACTIVE=1`,委派环境内再次调用直接拒绝。
- **认证隔离**:只读 `~/.claude/settings.json`(doctor),从不写入;子代理无法借道本脚本改动认证。
- **权限把关**:交给 CC 原生权限系统,脚本只提供预设白名单,拒绝记录可审计。工具白名单是预授权规则,不声称 OS 级文件沙箱。
- **嵌套禁用**:递归脚本守卫(CC_DELEGATE_ACTIVE)与原生 Agent 工具禁用(`Agent`、`Task` 进 disallowedTools)是两层独立防护;指定主会话角色不等于允许会话内二级分发。
- **危险角色 fail-closed**:`bypassPermissions`、`hooks`、`mcpServers` 等声明默认拒绝启动,只有显式 `-AllowUnsafeAgent` 放行;未知/冲突角色同样启动前拒绝,不静默回退。
- **并发边界**:`max_parallel` 上限 16 是配置校验边界,不是容量承诺;16 路真实 API 未验证,见「已验证测试」。

接口实测依据(2.1.337 的 `claude -p` 参数、result JSON 字段、权限行为、会话恢复语义)见 [references/cc-cli-interface.md](references/cc-cli-interface.md)。

## 已验证测试

真实 API 验证与 mock 验证是两类不同证据,下文分开记录,不得混称。

### 真实 API 测试

以下路径均在真实调用下通过(2026-12-08 与 2026-12-10,CC 2.1.337):

| 测试 | 结果 |
|---|---|
| doctor 环境检查 | ok,版本/路径/登录态/默认模型正确识别 |
| review 只读审查 | 输出审查报告,禁写约束生效 |
| 会话恢复 ×2 | 同 session_id 继承上下文 |
| 超时(25s) | status=timeout,进程树清理 |
| 取消 + 会话保留 | status=cancelled,预生成 session_id 可 resume |
| 并行 2 修改任务 + 独立 worktree | 2/2 ok,分支互不冲突,主仓库未被改动 |
| Bash 白名单放行 | `Bash(sleep:*)` 模式匹配生效 |
| 配置错误兜底 | 无效 cwd 返回 config_error JSON,不崩栈 |
| 角色派发(`-Agent probe-reviewer`) | 角色系统提示生效(固定回复);审计字段齐全 |
| 嵌套 Agent 阻断 | `subagent_event_summary.spawned = 0`(结果文本仍可能声称子智能体已回复) |
| 2 路混合批次(带/不带角色) | 2/2 ok |
| resume 角色规则 | 同角色续跑 ok;换角色被 `config_error` 拒绝 |
| 8 路真实 API 并行 | 8/8 ok,墙钟 11.7 秒,最大重叠 8,单一模型,无 429/503 |

真实并行证据上限为 8 路(2026-12-10,短 prompt)。16 路真实 API 未测试;16 路并发上限只是配置校验值。

### Mock 测试套件(不打真实 API)

`tests/run-tests.ps1` 通过 `CC_DELEGATE_CLAUDE_EXE` 注入假 CLI(固定输出 result JSON,并把启动参数写到同目录 `args.txt`),全程不发起真实 API 调用;fixture 角色在测试时复制到临时项目,子进程的 `USERPROFILE` 与状态目录均指向临时目录,不写真实 `~/.claude`,临时目录默认清理(`-KeepWorkDir` 可保留排查)。

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File tests/run-tests.ps1
# 逐条输出 [PASS]/[FAIL]/[SKIP] 与 SUMMARY;退出码 0 = 无 FAIL,1 = 有 FAIL 或环境缺失
```

覆盖范围:

| 用例组 | 校验点 |
|---|---|
| doctor | 输出为合法 JSON 且 `ok=true` |
| run 无角色 | `args.txt` 不出现 `--agent` |
| run 指定 probe | `args.txt` 出现相邻的 `--agent probe` |
| 未知角色 / 非法名称(`../evil`、含空格) | `config_error`、退出码 23、假 CLI 未启动 |
| 危险角色(`bypassPermissions`) | 默认拒绝;加 `-AllowUnsafeAgent` 放行并传 `--agent` |
| batch 混合 | 带 agent 与不带 agent 两条均 ok,逐任务启动参数快照各自正确 |
| batch 上限与冲突 | `max_parallel=17` 为 `config_error` 且不启动;重复 worktree 名的冲突任务为 `config_error` |
| agents 发现 | 含中文角色、坏 frontmatter、重名 fixture 时输出合法 JSON 且 warnings/conflicts 存在;空目录 `agents` 为空数组 |
| 审计字段与嵌套禁用 | envelope 含 `agent_requested`/`agent_resolved`/`effective_policy`;`disallowedTools` 含 `Agent`/`Task`;review 模式未无限制放行 PowerShell/Bash 且含 `PowerShell(git log:*)` 只读白名单 |
| batch 16 路 mock | `max_parallel=16` 跑 16 任务:16/16 ok,id 齐全无重复 |
| batch 动态补位(20 任务/16 并发) | 20/20 ok,队列补位无丢失、无重复 |
| 超时路径 | 假 CLI 通过 `CC_DELEGATE_FAKE_SLEEP_MS` 睡眠;断言 `status=timeout`(PASS) |

mock 通过只证明对假 CLI 的参数传递与配置校验行为。它不能证明角色在真实会话中实际生效、模型未被替换、嵌套禁用在真实权限系统中的拦截效果,也不能证明任何并发容量;这些结论需要真实 API 运行的 envelope、审计字段与 `permission_denials` 证据。某次运行的真实通过/失败数以该次运行的 `SUMMARY` 与退出码为准,本文表格是覆盖范围登记,不是通过次数承诺。

## 排障

- **403 "not one of the models ticked ..."**:API 代理/网关侧未启用该模型,启用后恢复;脚本不会换模型重试。
- **角色 `config_error`**:未知、重名冲突或名称非法时先跑 `agents -Cwd <目录>` 核对清单、warnings 与冲突条目;显式指定的角色失败不得改走普通会话,应先修正角色名或定义后重派。
- **危险角色被拒绝**:角色声明 `bypassPermissions`/`hooks`/`mcpServers` 时默认拒绝;确认风险并由用户或监督者决定后才显式加 `-AllowUnsafeAgent`,不要为了跑通而默认开启。
- **resume 角色冲突**:会话已记录角色与 `-Agent` 不一致、或为未记录角色的旧会话新增角色,均返回 `config_error`;续跑时不传 `-Agent` 即沿用已记录角色。
- **`max_parallel` 超限**:大于 16 返回 `config_error` 且不启动任务;把上限调到 16 以内。16 以内能配置不等于 16 路真实容量已验证。
- **429/503**:记录错误原因;可能已写文件的任务不自动重放、不换模型绕过限额,先用 `status` 与会话/worktree 状态核对再决定 resume 或重派(见 docs/tasks/phase3-4-notes.md)。
- **任务没做完**:查 `permission_denials`,放行所需工具后重派。
- **`parse_error` 但任务可能已完成**:CC 派生的后台进程(如 dev server)持有管道时会丢弃 stdout;可从 `~/.claude/projects` 的会话记录找回结果。
- **残留进程**:`status` 查 PID,必要时手动清理;长任务建议后台执行 + 轮询 `status`。

## License

[MIT](LICENSE)
