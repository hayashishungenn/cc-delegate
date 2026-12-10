# Phase 5 并发验证报告：8 路真实 API 并发

日期：2026-12-10（Asia/Shanghai）
依据：`docs/tasks/agent-aware-delegation.md` Phase 5「真实 API 最小验证：额度允许再做 8 路，记录实际成功率/耗时/token/模型」；并发结论口径见 `docs/tasks/phase3-4-notes.md`。

## 环境

| 项 | 值 |
|---|---|
| 执行时间 | 2026-12-10T12:11:13.3073516+08:00 至 2026-12-10T12:11:25.0440701+08:00 |
| Claude Code | 2.1.337 (Claude Code) |
| PowerShell | 7.7.0（pwsh） |
| 脚本版本（git HEAD） | dae076c4370ae357b6298cb839657f82d6951326 |
| 工作目录 | `C:/Users/Hayas/AppData/Local/Temp/cc-delegate-lab` |
| 真实 / mock | 真实 Claude API。执行前清除 `CC_DELEGATE_CLAUDE_EXE`（运行记录值为 null），未使用假 CLI 注入 |
| 仓库状态注记 | 仓库存在预先修改 `M tests/run-tests.ps1`，与本次验证无关，本次未修改该文件 |

## 任务配置

- 任务文件：`C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-tasks.json`，`max_parallel=8`，共 8 个任务 `r8-1`..`r8-8`。
- 每任务：`mode=review`，`prompt_file=C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-prompt.md`，`cwd=C:/Users/Hayas/AppData/Local/Temp/cc-delegate-lab`，`timeout_sec=300`。
- 共享 prompt 内容：只回复 OK 两个字母，不要使用任何工具。
- 未指定 `agent`、`model`，继承当前 CC 配置。未指定 worktree（只读 review 共享目录）。
- 执行命令：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File C:/Users/Hayas/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 batch -TasksFile C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-tasks.json -OutFile C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-results.json
```

该命令由计时包装脚本执行，包装层记录开始/结束时间戳与墙钟耗时，退出码 0，stderr 为空。原始汇总结果保存在 `r8-results.json`（顶层 `total=8, ok=8, failed=0`）。

## 逐任务结果

| 任务 | status | duration_ms | tokens.input | tokens.output | tokens.cache_read | total_cost_usd | 实际模型 | result | started_at | finished_at |
|---|---|---|---|---|---|---|---|---|---|---|
| r8-1 | ok | 5518 | 24644 | 107 | 2932 | 0.127361 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:13.9274224+08:00 | 2026-12-10T12:11:22.5010281+08:00 |
| r8-2 | ok | 6427 | 24644 | 466 | 2932 | 0.136336 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.1060945+08:00 | 2026-12-10T12:11:23.7523554+08:00 |
| r8-3 | ok | 6533 | 27576 | 32 | 0 | 0.138680 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.1669291+08:00 | 2026-12-10T12:11:23.7485779+08:00 |
| r8-4 | ok | 5899 | 24644 | 35 | 2932 | 0.125561 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.227968+08:00 | 2026-12-10T12:11:22.9212723+08:00 |
| r8-5 | ok | 6126 | 24644 | 45 | 2932 | 0.125811 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.2951031+08:00 | 2026-12-10T12:11:23.3327636+08:00 |
| r8-6 | ok | 5932 | 24644 | 118 | 2932 | 0.127636 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.3657983+08:00 | 2026-12-10T12:11:22.9171466+08:00 |
| r8-7 | ok | 7770 | 24644 | 91 | 2932 | 0.126961 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.4448284+08:00 | 2026-12-10T12:11:24.9761605+08:00 |
| r8-8 | ok | 5295 | 24644 | 34 | 2932 | 0.125536 | auto/muse-ember-1.1-free[1m] | OK | 2026-12-10T12:11:14.5250677+08:00 | 2026-12-10T12:11:22.4886698+08:00 |

补充字段（8 条一致）：`cache_creation=0`，`exit_code=0`，`is_error=false`，`num_turns=1`，`permission_denials=[]`，`subagent_event_summary.spawned=0`，`error=""`。

## 汇总指标

| 指标 | 值 |
|---|---|
| 总任务数 | 8 |
| 成功（status=ok） | 8 |
| 失败 | 0 |
| 成功率 | 100%（8/8） |
| 墙钟耗时（计时包装层，含 pwsh 启动） | 11730 ms |
| 任务时间跨度（首任务 started_at 至末任务 finished_at） | 约 11049 ms（12:11:13.927 至 12:11:24.976） |
| 单任务 duration_ms 范围 | 5295–7770 ms |
| tokens.input 合计 | 200084 |
| tokens.output 合计 | 928 |
| tokens.cache_read 合计 | 20524 |
| tokens.cache_creation 合计 | 0 |
| total_cost_usd 合计（结果文件返回值的加总，约） | 1.0339 USD（精确加总 1.033882） |
| 模型清单 | auto/muse-ember-1.1-free[1m]（8 条一致；model_usage 中 canonicalModel 为 auto/muse-ember-1.1-free，provider=firstParty） |
| 最大并发重叠 | 8（由 started_at/finished_at 扫描得出：8 条任务在 12:11:14.525 前全部启动，最早结束在 12:11:22.488，重叠窗口内同时运行 8 条） |

执行命令：`pwsh -NoProfile -ExecutionPolicy Bypass -File C:/Users/Hayas/.zcode/skills/cc-delegate/scripts/cc-delegate.ps1 batch -TasksFile C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-tasks.json -OutFile C:/Users/Hayas/AppData/Local/Temp/cc-delegate-taskbook/r8-results.json`，退出码 0。

## 异常与重试情况

- 无失败任务，无 429/503，无超时，无重试记录。批次顶层 `ok=8, failed=0`，单条 `error` 均为空，`permission_denials` 均为空，stderr 为空。
- 观察项（不构成失败）：r8-3 的 `cache_read=0`，其 `input=27576` 比其余 7 条高 2932，数值上与cache_read 2932 相互对应，成本略高（0.138680 USD）。r8-2 的 `output=466` 高于其余任务（32–118），但 `result=OK`、`num_turns=1`，状态仍为 ok。
- 成本为结果文件 `total_cost_usd`（与 `model_usage.costUSD` 一致）的加总；样本中 `costBasis=unknown`，该金额按返回估算值口径记录。

## 未验证项

- **16 路真实 API 未测（强制标注）**：`max_parallel` 合法范围 1..16 为配置校验上限。本次仅真实验证 8 路。
- 本次 8 路使用极短 prompt（仅回复 OK、禁止工具调用），证据范围限于「8 路真实并发启动、执行与回收」本身。长任务、工具密集任务、写任务并行、429/503 退避与跨批次全局限制不在本次证据范围内。
- 8 路结果更新 `phase3-4-notes.md` 并发结论时，应表述为「8 路真实 API 已测（极短任务）」；16 路在真实测试前仍标注未验证。
