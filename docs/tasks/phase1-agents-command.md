# Phase 1 接口契约：agents 角色发现命令

状态：契约定义（未实现）｜2026-12-10
依据：`docs/tasks/phase0-verification.md`（角色优先级、枚举不可得、重名与坏文件处理要求）

## 调用形式（拟定）

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/cc-delegate.ps1 agents [-Cwd <dir>]
```

- `-Cwd` 缺省为当前工作目录；相对路径以当前目录解析，输出中回显绝对路径。
- 纯只读：不启动 `claude -p`、不发起任何 API 调用、不执行角色正文/hooks/安装器、不写入任何配置（包括 `~/.claude`）。
- 退出码：0 = 扫描完成（warnings 可非空）；沿用现有约定的 23 = `config_error`（仅 Cwd 不存在/不可约时）。

## 输出 schema

stdout 输出单个 JSON 对象：

```json
{
  "cc_delegate": "agents",
  "cwd": "C:\\path\\to\\repo",
  "agents": [
    {
      "name": "probe-reviewer",
      "description": "Read-only probe reviewer used to verify cc-delegate agent dispatch.",
      "source": "project",
      "scope": "C:\\path\\to\\repo\\.claude\\agents",
      "model_declared": null,
      "tools_declared": null,
      "available": true,
      "conflicts": [],
      "risks": [],
      "evidence": "file:C:\\path\\to\\repo\\.claude\\agents\\probe-reviewer.md"
    }
  ],
  "scanned": {
    "project": {"path": "C:\\path\\to\\repo\\.claude\\agents", "status": "ok", "count": 1},
    "user":    {"path": "C:\\Users\\<user>\\.claude\\agents", "status": "missing", "count": 0},
    "plugin":  {"path": null, "status": "unknown", "count": null},
    "builtin": {"status": "unknown"}
  },
  "warnings": [
    {"path": "…\\.claude\\agents\\broken.md", "reason": "frontmatter 解析失败：…"}
  ]
}
```

## 字段定义

| 字段 | 含义 |
|---|---|
| `cc_delegate` | 固定为 `"agents"`，沿用信封风格 |
| `cwd` | 实际生效的扫描基准目录（绝对路径） |
| `agents[]` | 可用角色条目（已按优先级去重），顺序：项目、用户、插件（若可得） |
| `agents[].name` | frontmatter `name` 字段（身份以此为准，非文件名；官方文档确认） |
| `agents[].description` | frontmatter `description`；缺失为 `null` 并记 warning |
| `agents[].source` | `project` / `user` / `plugin` |
| `agents[].scope` | 该角色定义所在目录绝对路径 |
| `agents[].model_declared` | frontmatter `model` 原值（`inherit` 原样保留）；未声明为 `null`（语义为 unknown，不猜测继承结果） |
| `agents[].tools_declared` | frontmatter `tools` 归一化为数组；未声明为 `null` |
| `agents[].available` | 文件可解析且含合法 `name` 时为 `true`；仅表示本地可解析，CLI 可见性由 Phase 2 启动校验兜底 |
| `agents[].conflicts` | 同名被遮蔽定义清单，每项 `{source, path}`；无冲突为空数组 |
| `agents[].risks` | 风险标记数组（见下），仅标记不拦截，派发策略由 Phase 2/3 决定 |
| `agents[].evidence` | 证据来源，形如 `file:<绝对路径>`；禁止输出凭据、完整环境或 settings 内容 |
| `scanned` | 各扫描域状态：`ok` / `missing`（目录不存在）/ `unreadable`（无权限，记 warning）/ `unknown`（无法可靠枚举）；`count` 为该域解析出的定义数，unknown 时为 `null` |
| `warnings` | 非致命问题列表：坏 frontmatter、缺 `name`、无权限、编码异常，每项含 `path` 与 `reason` |

## 扫描范围与优先级

按官方文档优先级（高→低）取胜出定义：项目 `.claude/agents` > 用户 `~/.claude/agents` > 插件（尽力而为）。项目与用户目录递归扫描；更靠近工作目录的嵌套项目定义优先，由路径深度消解（文档语义，实现时按与 Cwd 的相对距离排序）。

内置角色无法可靠枚举（Phase 0 E2：未知角色 stderr 清单不完整且随本机文件合成；`claude agents` 子命令是后台会话管理而非枚举）：`scanned.builtin.status` 恒为 `unknown`，`agents[]` 不冒充内置项。Phase 2 如需内置名集合，须标注为不完整已知集合，并允许结果为 unknown。

插件发现无可靠目录约定：实现只能尽力而为（如扫描已知插件缓存位置），拿不到时 `scanned.plugin.status = "unknown"`，不得输出空清单假装无插件。插件命名空间名（形如 `my-plugin:review:security`）原样保留。

## 重名与坏文件

- 重名：胜出者（优先级最高）进入 `agents[]`，其 `conflicts` 列出全部被遮蔽定义的 `{source, path}`；被遮蔽定义不单独出现。
- 坏 frontmatter（YAML 解析失败、缺 `name`、非 UTF-8）：记一条 warning，该文件不进 `agents[]`，扫描继续。
- 单目录无权限或缺失：记 warning 或 `status: missing`，不中断其余扫描域；全部失败仍返回空 `agents` 的完整信封。

## risks 标记集（只记录，不拦截）

- `hooks_present`：声明了 `hooks`
- `mcp_servers_present`：声明了 `mcpServers`
- `permission_mode_bypass`：`permissionMode` 为 `bypassPermissions`
- `tools_include_agent`：`tools`/`tools_declared` 含 `Agent` 或 `Task`（嵌套分发风险；Phase 0 E3 证明须由委派参数阻断）
- `model_hardcoded`：`model` 声明为具体模型（非 `inherit`/未声明），存在与委派默认继承冲突的可能

## 只读保证与验收

- 不执行角色内容、hooks、安装器；不写配置；不发起真实 API 调用；无持久缓存（如未来加缓存须按 Cwd 与 CLI 版本失效）。
- 验收对照 Phase 0 E2：在实验室目录运行 `agents -Cwd <lab>`，结果应含 `probe-reviewer`（`source: project`），且 `scanned.builtin.status = "unknown"`、信封含 `warnings` 数组；本机无用户级 agents 时用户域状态为 `missing`。
