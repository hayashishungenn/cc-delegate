# Phase 3-4 笔记：安全策略、并发结论、429 策略与回滚

日期：2026-12-10｜依据：`docs/tasks/agent-aware-delegation.md`（Phase 3 权限/模型/隔离、Phase 4 并发/审计、Phase 5 测试）
范围说明：本笔记记录策略与结论口径；`scripts/cc-delegate.ps1` 的 Phase 3/4 实现由并行任务完成，与本笔记引用的接口字段以实现提交为准。本文完成时未提交、未推送任何变更。

## 证据边界

- **mock 证据**：`tests/run-tests.ps1` 通过 `CC_DELEGATE_CLAUDE_EXE` 注入假 CLI（输出固定 result JSON，把启动参数逐行写入其同目录 `args.txt`）。mock 只能证明参数传递与配置校验行为，不得表述为真实 API 结果、真实角色生效证明或并发容量证明。
- **真实 API 证据**：2026-12-08、CC 2.1.337 的 2 路并行修改任务；2026-12-10 的 8 路真实并发（8/8 ok，墙钟 11.7 s，见 `docs/tasks/phase5-concurrency-report.md`）、含角色派发、嵌套阻断（spawned=0）、2 路混合批次与 resume 角色规则；以及 Phase 0 实验室记录（`docs/tasks/phase0-verification.md`，含 `--agent` 生效、未知角色硬失败、嵌套阻断对照、resume 角色保持四组实测）。
- 角色自述文本、`--agent` 请求值、`modelUsage` 三者均不构成子智能体实际调用证明。嵌套调用证据为原生 `subagent_stats.spawned` / `by_type`。

## 安全策略

### 嵌套 Agent 默认禁用（两层独立防护）

| 层 | 机制 | 拦截对象 |
|---|---|---|
| 脚本递归守卫 | 子进程环境注入 `CC_DELEGATE_ACTIVE=1`，环境内再次调用本脚本直接拒绝 | 再次调用 cc-delegate |
| 原生工具禁用 | 委派会话 `--disallowedTools` 默认含 `Agent` 与 `Task`（旧别名） | CC 会话内部再启动子智能体 |

- 两层互不替代：脚本守卫不阻止原生 Agent 工具，工具禁用不阻止直接执行脚本文件。
- 指定主会话角色（`--agent`）只决定本次独立会话的系统提示、工具与权限，不表示会话内可以二级分发。区分「主会话角色」与「CC 内部 Agent 调用」贯穿派发与验收文案。
- 阻断有效性有真实对照证据（Phase 0 E3）：对照组 `spawned=1`，实验组追加 `Agent,Task` 后两轮均为 `spawned=0`；同时实验组 result 文本仍声称子智能体已回复，证实自述不可作证据。
- 未来若要显式 opt-in 内部代理，前提是有效并发上限、权限约束与日志可核查三者齐备；父进程数不得冒充总并发，本轮不开放。

### 危险角色默认拒绝

- 角色文件声明 `permissionMode: bypassPermissions`、`hooks`、`mcpServers` 等高风险配置时，默认不派发，启动前返回 `config_error`。放行只能在明确授权下显式传 `-AllowUnsafeAgent`（batch 按任务 `allow_unsafe_agent`），该开关默认关闭，不因角色文件存在而自动生效。
- 发现端（`agents` 的 `risks`）额外标记 `tools_include_agent`（角色 `tools` 含 `Agent`/`Task`）与 `model_hardcoded`（声明具体模型），标记只记录，派发拦截以启动校验为准。
- 未审核的 Skills 预加载、持久 `memory`、外部 MCP、角色专属 hooks 等仍属高风险面：发现端可标记，派发端默认按危险配置处理；需要使用时逐项授权，不整批放行。
- 角色配置不得扩大任务模式约束：`review`/`arch`/`debug` 的只读限制必须在模式层成立，角色声明的权限模式/工具不能反向放宽文件写入。验收时查 `permission_denials` 与 `effective_policy`，越界调用被拒记入审计。
- `allowedTools` 是预授权规则，不等同于工具对模型不可见；现有能力是 CC 权限系统把关，不声称 OS 级文件沙箱。只读模式下 Bash/MCP/hooks 的副作用面（跑测试复现、读外部服务）由任务内容决定，派发前应在任务清单中写明可接受范围。
- 认证隔离不变：`agents` 只读扫描，不执行角色正文/hooks/安装器，不写 `~/.claude`，不输出凭据、完整环境或 settings 内容；证据字段只给定义文件路径（`file:<绝对路径>`）。

### PowerShell 工具白名单

- 本机 CC 有 `Bash` 与 `PowerShell` 两个 shell 工具名；`Bash(...)` 规则覆盖不到 PowerShell 工具，模式预设须对两个工具分别列明条目，只写 Bash 规则会在 PowerShell 工具面上留空。
- `review`/`arch`/`modify`：Bash 侧仅只读 git 模式；PowerShell 工具侧仅只读 git（`PowerShell(git log:*)` 等）与只读读取命令（`PowerShell(Get-Content:*)`、`PowerShell(Get-ChildItem:*)`、`PowerShell(Get-Location:*)`、`PowerShell(Test-Path:*)`、`PowerShell(Select-String:*)`），不含 `PowerShell(pwsh:*)`。
- `debug`/`test`：在只读集之上另加列明的测试运行器模式（Bash 侧含 `Bash(pwsh -File:*)`，PowerShell 工具侧含测试命令模式）。
- 任何模式均不放行无限制的 `Bash(pwsh:*)`、`Bash(powershell:*)`、`Bash(*)`、`PowerShell(*)`。mock 套件以 review 模式启动参数核对：`allowedTools` 不含上述无限制条目且含 `PowerShell(git log:*)`。

### 模型继承核实

- 默认不传 `--model`，继承 CC 已配置的模型与 API；只有用户明确指定时才传 `--model`。禁止静默换模型，包括失败后自动换模型重试。
- 角色 frontmatter 的 `model` 字段：发现端原值记为 `model_declared`（`inherit` 原样保留；未声明为 `null`，语义是 unknown，不猜测继承结果），声明具体模型时标记 `model_hardcoded`。原生优先级（会话参数与角色声明谁生效）缺少逐项实测，见「未验证项」。
- 核实方法（每条任务）：回收 envelope 后核对 `models` / `model_usage` 的实际模型与约定一致性；不一致标记失败并停止相关后续调度，不把产出当作目标模型结果验收。`agent_evidence` 无原生证据时为 `unknown`——实际角色无原生身份字段，只能记录请求与解析结果，不编造实际角色。
- 角色声明模型与委派默认继承冲突且无法确认优先级时按 fail-closed 处理：启动前拒绝或显式指定后验收，不默默二选一。

## 并发结论

- `max_parallel` 合法范围 1..16，默认 4；超出上限（>16）返回 `config_error` 且不启动任务。保留动态补位：每任务独立 PID、独立超时、独立取消标记、独立日志。
- 并行写任务必须各带独立 `worktree`（独立 `cc-delegate/<name>` 分支）；重复任务 ID、重复 worktree 名在校验层判冲突（`config_error`），不依赖启动时序。只读任务可共享目录。既有未提交改动由调用方在验收/合并时确认，脚本不自动创建无关分支、不代为提交合并。
- 跨批次全局限制本轮不建设：仅约束单批次，DAG 由主代理（ZCode）分阶段编排。不以父进程数冒充总并发，不引入永久锁式准入。
- **16 路未真实测试（强制标注）**：16 是配置校验上限，不是已验证容量。真实 API 并行证据上限为 8 路（2026-12-10，8/8 ok、墙钟 11.7 s、单任务 5.3–7.8 s、input 200084/output 928、单一模型、无 429/503，详见 `phase5-concurrency-report.md`）；该结果为极短 prompt，不能外推长任务或工具密集任务容量。16 路真实 API 未测，引用 16 路时必须带此标注；mock 通过不改变该状态。

## 429/503 策略

- 429/503 记录到任务结果（`api_error` 及原生错误信息），Batch 汇总如实呈现失败条目，不吞掉原因。
- 仅对**确认未产生副作用**的请求允许有界退避重试（例如供应商在执行前拒绝且可确认无任何工具调用的情形）；判断依据是错误类型与 `permission_denials`/会话状态，不是主观估计。
- 可能已写文件的任务（`modify`/`test` 模式、已进入 worktree 写入、会话状态不明）**不自动重放**：重放可能重复写入。处置顺序：`status` 查任务状态 → 核对 session 与 worktree diff → 用同一 session `resume`（角色规则不变）或人工缩小任务后重派。
- 不换模型、不换账号、不绕开供应商限额来「解决」429/503；403 "not one of the models ticked ..." 是网关侧模型未启用问题，报告用户处理，不换模型重试。

## 测试记录与未验证项

mock 套件入口：

```bash
pwsh -NoProfile -ExecutionPolicy Bypass -File tests/run-tests.ps1
# 逐条 [PASS]/[FAIL]/[SKIP] + SUMMARY；退出码 0 = 无 FAIL，1 = 有 FAIL 或环境缺失
```

覆盖：doctor 合法 JSON；无 `-Agent` 不传 `--agent`；probe 角色传 `--agent probe`；未知角色与非法名称（`../evil`、含空格）的 `config_error` 且假 CLI 未启动；危险角色默认拒绝、`-AllowUnsafeAgent` 放行；batch 混合两条 ok 且逐任务参数快照正确（共享单个 `args.txt`，以 `max_parallel=1` 串行轮询快照区分逐条启动参数）；`max_parallel=17` 的 `config_error`；重复 worktree 冲突任务 `config_error`；`agents` 在中文角色、坏 frontmatter、重名 fixture 下输出合法 JSON 且 warnings/conflicts 存在、空目录 `agents` 为空数组；审计字段与嵌套禁用、review 模式 PowerShell 窄放行。fixture 位于 `tests/fixtures/`，运行时复制到临时项目；子进程 `USERPROFILE` 与状态目录指向临时目录，不写真实 `~/.claude`，不打真实 API。

运行快照（2026-12-10，复跑结果以当次输出为准）：脚本 Phase 3/4 改造尚未出现在工作区时，同一套件曾如实记录 `max_parallel=17` 未拦截、`agents` 命令不存在（两条）、envelope 无审计字段、`disallowedTools` 无 `Agent`/`Task` 共 5 项 FAIL；实现修改出现在工作区后复跑，结果如下。

| 结果 | 用例 |
|---|---|
| PASS（19） | doctor；无角色不传 `--agent`；probe 传 `--agent probe`；未知角色与两种非法名称的 `config_error` 且假 CLI 未启动；危险角色默认拒绝与 `-AllowUnsafeAgent` 放行；batch 混合两条 ok 且逐条参数快照正确；`max_parallel=17` 的 `config_error`；重复 worktree 冲突任务 `config_error`；`agents` 中文/坏 frontmatter/重名与空目录两条；envelope 审计字段；嵌套 `Agent`/`Task` 禁用；review 模式 PowerShell 无无限制放行且含 `PowerShell(git log:*)`；超时路径（假 CLI 睡眠）；batch 16 路全量完成；batch 20 任务/16 并发动态补位 |
| FAIL（0） | 无 |
| SKIP（0） | 无（假 CLI 已支持 `CC_DELEGATE_FAKE_SLEEP_MS`，超时路径转正为 PASS） |

汇总行：`SUMMARY pass=19 fail=0 skip=0 total=19`，退出码 0。以上为 mock 结果，不改变真实 API 未验证项的口径。

未验证项（不得用 mock 结果填充）：

- 16 路真实 API 并发（8 路已完成，见并发结论与 `phase5-concurrency-report.md`）。
- 角色 frontmatter `model`/`permissionMode`/`tools`/`disallowedTools`/`hooks`/`mcpServers`/`skills`/`memory` 对真实约束的影响（Phase 0 仅实测正文系统提示生效与 CLI 侧禁用参数）。
- 插件角色发现范围与命名空间、内置角色完整枚举（发现端标 `unknown`）。
- 同名 project/user 优先级的真实运行对照（实验室环境无用户级 agents）。
- resume 传不同 `--agent` 的 CLI 层行为（脚本层 fail-closed 先行拦截，CLI 层未实测）。
- 中文角色名经 `--agent` 派发的名称校验与发现端（含中文名）的对齐情况。
- `stream-json` 输出形态（现有证据均为 `--output-format json`）。
- 真实 API 下各模式的嵌套阻断记录（`permission_denials`）与模型继承在角色声明模型时的实际优先级。

## 回滚方法

回滚对象是已提交的 Phase 3/4 实现提交；不使用 `git reset --hard`，不覆盖工作区未提交修改。

```bash
# 1) 确认工作区状态，存在无关未提交改动时先停下确认，不要顺手带走
git -C C:/Users/Hayas/.zcode/skills/cc-delegate status --short

# 2) 按提交记录定位 Phase 3/4 对应提交（SHA 以当次 git log 为准，不预填）
git -C C:/Users/Hayas/.zcode/skills/cc-delegate log --oneline -20 -- scripts/cc-delegate.ps1

# 3) 按时间倒序逐个 revert（先 Phase 4，后 Phase 3），每次检查 diff
git -C C:/Users/Hayas/.zcode/skills/cc-delegate revert --no-edit <Phase4提交SHA>
git -C C:/Users/Hayas/.zcode/skills/cc-delegate revert --no-edit <Phase3提交SHA>

# 4) 回滚后验证：环境检查 + 无角色旧行为冒烟（真实 API 冒烟需额度确认）
pwsh -NoProfile -ExecutionPolicy Bypass -File C:/Users/Hayas/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 doctor
pwsh -NoProfile -ExecutionPolicy Bypass -File C:/Users/Hayas/.zcode/skills/cc-delegate/tests/run-tests.ps1
```

注意事项：

- `git revert` 只回滚代码与文档版本，不处理运行态：已创建的 `cc-delegate/<name>` worktree 分支与目录由调用方在验收后用 `worktree remove` 清理；`~/.zcode/cc-delegate/` 注册表与日志保留作审计，不随回滚删除。
- 文档与测试若与实现分属不同提交，按同一倒序原则逐个 revert 对应提交；仅回滚其中的一部分时，README/SKILL 中对应章节会与脚本行为不一致，需同步回退相应文档段落。
- 回滚后旧 `tasks.json`（无 `agent` 字段）与无 `-Agent` 的 `run`/`resume` 保持兼容，行为回到普通会话路径。
