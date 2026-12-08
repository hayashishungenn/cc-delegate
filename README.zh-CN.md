# cc-delegate

[English](README.md) | 简体中文

把任务委派给本机 Claude Code CLI(`claude -p`)作为子代理执行——一个纯 Skill + Shell 的调度脚本,无需 MCP 层、无需 SDK、不碰 CC 的认证与模型配置。

典型场景:主 Agent(ZCode / Claude Code / 其他 harness)把代码审查、架构分析、Bug 排查、代码修改、测试任务拆解后派给本机已认证的 Claude Code,回收结构化结果并验收提交。两个 harness 各自独立认证、独立计费,Claude Code 保留其原生 Harness(hooks、权限系统、CLAUDE.md、MCP 全部生效)。

## 功能特性

- **五种任务模式**:`review`(只读审查)/ `arch`(架构分析)/ `debug`(Bug 排查)/ `modify`(代码修改)/ `test`(测试),内置工具白名单,由 CC 原生权限系统实际把关
- **单任务 / 多任务并行**:`batch` 进程级并行,独立 PID、独立超时与取消
- **Git Worktree 隔离**:并行代码修改各占独立 worktree 与 `cc-delegate/<name>` 分支,互不冲突;提交合并由调用方负责
- **会话恢复**:会话 ID 启动时预生成并登记,任务被取消或超时后依然可以 `resume` 续跑
- **超时与取消**:按任务粒度杀进程树;`cancel` 通过任务注册表定位 PID
- **结构化回传**:单 JSON envelope,含最终结果、session_id、执行状态、四项 Token 用量与成本、`permission_denials`、实际使用模型(防静默换模型)
- **安全约束**:默认继承 CC 已配置的模型与 API(不传 `--model`);递归委派由环境守卫硬拒绝;不读写 `~/.claude` 的认证配置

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

## 任务模式

| 模式 | 文件写入 | 允许的 Bash | 用途 |
|---|---|---|---|
| `review` | 禁 | git 只读 | 代码审查 |
| `arch` | 禁 | git 只读 | 架构分析 |
| `debug` | 禁 | git 只读 + 测试运行器 | Bug 排查(可跑复现,不改文件) |
| `modify` | 允(acceptEdits) | git 只读 | 代码修改(提交由调用方做) |
| `test` | 允许(acceptEdits) | git 只读 + 测试运行器 | 测试任务 |

未列入白名单的工具调用会被 CC 权限系统拒绝并记入 `permission_denials`;需要放行时用 `-AllowedTools` / `-DisallowedTools` 追加,或 `-PermissionMode` 整体覆盖。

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
  "worktree": {"name": "fix-add", "branch": "cc-delegate/fix-add", "path": "..."},
  "error": null
}
```

退出码:0=ok,20=timeout,21=cancelled,22=task/api 错误,23=环境/配置错误。Token 用量是客户端估算值,与账单可能有出入。

## 设计决策

- **模型继承**:默认不传 `--model`,继承 `~/.claude/settings.json`;显式换模型必须调用方传 `-Model`。结果 `models` 字段回报实际模型,便于核对未被静默替换。
- **递归防护**:子进程环境注入 `CC_DELEGATE_ACTIVE=1`,委派环境内再次调用直接拒绝。
- **认证隔离**:只读 `~/.claude/settings.json`(doctor),从不写入;子代理无法借道本脚本改动认证。
- **权限把关**:交给 CC 原生权限系统,脚本只提供预设白名单,拒绝记录可审计。

接口实测依据(2.1.337 的 `claude -p` 参数、result JSON 字段、权限行为、会话恢复语义)见 [references/cc-cli-interface.md](references/cc-cli-interface.md)。

## 已验证测试

以下路径均在真实调用下通过(2026-12-08,CC 2.1.337):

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

## 排障

- **403 "not one of the models ticked ..."**:API 代理/网关侧未启用该模型,启用后恢复;脚本不会换模型重试。
- **任务没做完**:查 `permission_denials`,放行所需工具后重派。
- **`parse_error` 但任务可能已完成**:CC 派生的后台进程(如 dev server)持有管道时会丢弃 stdout;可从 `~/.claude/projects` 的会话记录找回结果。
- **残留进程**:`status` 查 PID,必要时手动清理;长任务建议后台执行 + 轮询 `status`。

## License

[MIT](LICENSE)
