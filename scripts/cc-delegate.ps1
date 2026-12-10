#Requires -Version 7.1
<#
.SYNOPSIS
  cc-delegate: ZCode 委派本机 Claude Code CLI 执行子任务的调度脚本(非交互模式)
.DESCRIPTION
  通过 `claude -p --output-format json` 委派任务,保留 CC 原生 Harness(hooks、权限系统、CLAUDE.md、MCP)。
  默认继承 CC 已配置的模型与 API(不传 --model);不修改认证配置;不静默切换模型;禁止递归委派。
  命令: doctor | run | resume | batch | agents | status | cancel | worktree
  接口细节见 references/cc-cli-interface.md(实测记录)。
.EXAMPLE
  pwsh -NoProfile -ExecutionPolicy Bypass -File cc-delegate.ps1 run -Mode review -PromptFile task.md -Cwd C:/repo
.NOTES
  退出码: 0=ok; 20=timeout; 21=cancelled; 22=task/api 错误; 23=环境/配置错误
#>

param(
    [Parameter(Position = 0)]
    [ValidateSet('doctor', 'run', 'resume', 'batch', 'agents', 'status', 'cancel', 'worktree')]
    [string]$Command = 'doctor',

    [string]$Prompt,
    [string]$PromptFile,
    [ValidateSet('review', 'arch', 'debug', 'modify', 'test')]
    [string]$Mode = 'review',
    [string]$Cwd,
    [int]$TimeoutSec = 900,
    [string]$SessionId,
    [string]$Resume,
    [string]$Model,
    [string]$Agent,
    [switch]$AllowUnsafeAgent,
    [string]$Worktree,
    [string]$TaskId,
    [string]$TasksFile,
    [int]$MaxParallel = 4,
    [double]$MaxBudgetUsd = 0,
    [int]$MaxTurns = 0,
    [string]$JsonSchema,
    [string]$AllowedTools,
    [string]$DisallowedTools,
    [string]$PermissionMode,
    [string]$StateDir,
    [string]$OutFile,
    [ValidateSet('create', 'remove', 'list')]
    [string]$WtAction = 'list',
    [string]$Name,
    [string]$Branch,
    [switch]$DeleteBranch,
    [switch]$WtForce
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# ---------- 状态目录 ----------
# 默认放在 skill 自身的 state/ 下(已 gitignore),保证本机 cc-delegate 相关文件只在 skills 目录内
if (-not $StateDir) {
    $skillRoot = Split-Path -Parent $PSScriptRoot
    $StateDir = Join-Path $skillRoot 'state'
}
$script:RegistryDir = Join-Path $StateDir 'registry'
$script:LogDir = Join-Path $StateDir 'logs'
foreach ($d in @($StateDir, $script:RegistryDir, $script:LogDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ---------- 递归委派防护 ----------
# 子进程 claude 环境带 CC_DELEGATE_ACTIVE=1;若在该环境内再次调用本脚本执行委派,直接拒绝。
$script:RecursionGuard = $env:CC_DELEGATE_ACTIVE

# ---------- 工具函数 ----------
function New-TaskId {
    return 't-{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), -join ((48..57 + 97..102) | Get-Random -Count 4 | ForEach-Object { [char]$_ })
}

function Write-Utf8File([string]$Path, [string]$Text) {
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Read-Utf8File([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, $script:Utf8NoBom)
}

function Resolve-ClaudeExe {
    if ($env:CC_DELEGATE_CLAUDE_EXE -and (Test-Path $env:CC_DELEGATE_CLAUDE_EXE)) {
        return (Resolve-Path $env:CC_DELEGATE_CLAUDE_EXE).Path
    }
    foreach ($cmdName in @('claude', 'claude.cmd', 'claude.exe')) {
        $cmdInfo = Get-Command $cmdName -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmdInfo) { continue }
        $src = if ($cmdInfo.Path) { $cmdInfo.Path } elseif ($cmdInfo.Source) { $cmdInfo.Source } else { $null }
        if (-not $src) { continue }
        # npm 垫片目录 → 真实原生二进制 bin\claude.exe(便于按 PID 管理进程树)
        $exe = Join-Path (Split-Path -Parent $src) 'node_modules\@anthropic-ai\claude-code\bin\claude.exe'
        if (Test-Path $exe) { return (Resolve-Path $exe).Path }
        if ($src -like '*.exe') { return (Resolve-Path $src).Path }
    }
    return $null
}

function Get-CcVersion([string]$ClaudeExe) {
    try {
        $v = & $ClaudeExe --version 2>$null
        return ("$v").Trim()
    } catch { return $null }
}

# 任务模式预设:工具白名单(逗号/数组)、禁用工具、权限模式
function Get-ModePreset([string]$ModeName) {
    $gitReadOnly = @('Bash(git log:*)', 'Bash(git diff:*)', 'Bash(git show:*)', 'Bash(git status:*)', 'Bash(git blame:*)', 'Bash(git rev-parse:*)')
    $testRunners = @('Bash(python:*)', 'Bash(python3:*)', 'Bash(pytest:*)', 'Bash(node:*)', 'Bash(npm test:*)', 'Bash(npm run test:*)', 'Bash(pwsh -File:*)')
    # PowerShell shell 工具白名单:本机 CC 的 shell 工具名为 PowerShell,Bash(...) 规则覆盖不到
    $psReadOnly = @('PowerShell(git log:*)', 'PowerShell(git status:*)', 'PowerShell(git diff:*)', 'PowerShell(git show:*)', 'PowerShell(git blame:*)', 'PowerShell(git rev-parse:*)', 'PowerShell(Get-Content:*)', 'PowerShell(Get-ChildItem:*)', 'PowerShell(Get-Location:*)', 'PowerShell(Test-Path:*)', 'PowerShell(Select-String:*)')
    $psTestRunners = @('PowerShell(python:*)', 'PowerShell(pytest:*)', 'PowerShell(node:*)', 'PowerShell(npm test:*)', 'PowerShell(npm run test:*)', 'PowerShell(pwsh:*)')
    # 所有模式统一禁用原生嵌套子智能体工具(Agent 与旧别名 Task),防止不受控的二级分发
    $blockNested = @('Agent', 'Task')
    switch ($ModeName) {
        'review' {
            return @{ allowed = ($gitReadOnly + $psReadOnly); disallowed = (@('Edit', 'Write', 'NotebookEdit') + $blockNested); permissionMode = '' }
        }
        'arch' {
            return @{ allowed = ($gitReadOnly + $psReadOnly); disallowed = (@('Edit', 'Write', 'NotebookEdit') + $blockNested); permissionMode = '' }
        }
        'debug' {
            # Bug 排查:文件写入工具仍禁用,允许跑测试/复现命令(命令本身可能产生副作用,由任务内容决定)
            return @{ allowed = ($gitReadOnly + $testRunners + $psReadOnly + $psTestRunners); disallowed = (@('Edit', 'Write', 'NotebookEdit') + $blockNested); permissionMode = '' }
        }
        'modify' {
            # 代码修改:Edit/Write 自动批准;git 仅只读(提交由 ZCode 负责)
            return @{ allowed = (@('Edit', 'Write', 'Read', 'Grep', 'Glob') + $gitReadOnly + $psReadOnly); disallowed = $blockNested; permissionMode = 'acceptEdits' }
        }
        'test' {
            return @{ allowed = (@('Edit', 'Write', 'Read', 'Grep', 'Glob') + $gitReadOnly + $testRunners + $psReadOnly + $psTestRunners); disallowed = $blockNested; permissionMode = 'acceptEdits' }
        }
    }
}

function Get-ExtraTools([string]$Csv) {
    if (-not $Csv) { return @() }
    return @($Csv.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# ---------- 角色(Agent)解析与校验 ----------
# 名称安全校验:拒绝路径分隔符、上级引用、空白、绝对路径与选项注入。
# 冒号作为命名空间分隔符:映射为子目录,如 ns:foo -> agents/ns/foo.md。
function Test-CcAgentName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return 'agent 名称为空' }
    if ($Name.Length -gt 256) { return "agent 名称过长: $Name" }
    if ($Name -match '\s') { return "agent 名称包含空白字符,拒绝: $Name" }
    if ($Name.Contains('/') -or $Name.Contains('\')) { return "agent 名称包含路径分隔符,拒绝: $Name" }
    if ($Name.Contains('..')) { return "agent 名称包含上级引用,拒绝: $Name" }
    if ($Name.StartsWith('-')) { return "agent 名称不得以 - 开头,拒绝: $Name" }
    foreach ($seg in $Name.Split(':')) {
        if (-not $seg) { return "agent 名称命名空间段为空,拒绝: $Name" }
        if ($seg -match '^\.+$') { return "agent 名称命名空间段非法,拒绝: $Name" }
        if ($seg -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') { return "agent 名称段非法: $seg" }
    }
    return $null
}

function Get-CcAgentRisks([string]$Path) {
    $risks = @()
    try {
        $lines = (Read-Utf8File $Path) -split "`r?`n"
    } catch {
        return @("无法读取角色文件: $($_.Exception.Message)")
    }
    $inFrontmatter = $false
    $seenDelimiter = 0
    foreach ($line in $lines) {
        if ($line.Trim() -eq '---') {
            $seenDelimiter++
            if ($seenDelimiter -eq 1) { $inFrontmatter = $true; continue }
            if ($seenDelimiter -ge 2) { break }
        }
        if (-not $inFrontmatter) { continue }
        if ($line -match 'permissionMode' -and $line -match 'bypassPermissions') {
            $risks += 'permissionMode: bypassPermissions'
        }
        if ($line -match '^\s*hooks\s*:') { $risks += 'frontmatter 声明 hooks' }
        if ($line -match '^\s*mcpServers\s*:') { $risks += 'frontmatter 声明 mcpServers' }
    }
    return $risks
}

# 最小角色解析:仅查项目 .claude/agents 与用户 ~/.claude/agents(冒号命名空间映射到子目录)。
# 返回 {found, source, path, conflicts, risks, error, name};非法/未知/冲突时 error 非空。
function Resolve-CcAgent {
    param([string]$Cwd, [string]$Name)
    $result = @{ found = $false; source = $null; path = $null; conflicts = @(); risks = @(); error = $null; name = $Name }
    $nameError = Test-CcAgentName $Name
    if ($nameError) { $result.error = $nameError; return $result }
    $segments = @($Name.Split(':'))
    $segments[$segments.Count - 1] = $segments[$segments.Count - 1] + '.md'
    $rel = $segments -join [System.IO.Path]::DirectorySeparatorChar
    $candidates = @(
        @{ source = 'project'; path = (Join-Path $Cwd ".claude\agents\$rel") },
        @{ source = 'user';    path = (Join-Path $env:USERPROFILE ".claude\agents\$rel") }
    )
    $found = @($candidates | Where-Object { Test-Path -LiteralPath $_.path })
    # 同一物理文件(两根目录相同)不算冲突
    $distinctPaths = @($found | ForEach-Object { (Resolve-Path -LiteralPath $_.path).Path.ToLowerInvariant() } | Select-Object -Unique)
    if ($found.Count -gt 1 -and $distinctPaths.Count -gt 1) {
        $result.conflicts = @($found | ForEach-Object { $_.path })
        $result.error = "agent '$Name' 重名冲突(project 与 user 作用域同时存在),拒绝派发: " + ($result.conflicts -join '; ')
        return $result
    }
    if ($found.Count -eq 0) {
        $result.error = "未知 agent '$Name':在 $Cwd\.claude\agents 与 $env:USERPROFILE\.claude\agents 均未找到,请先用 agents 发现命令确认角色清单"
        return $result
    }
    $result.found = $true
    $result.source = $found[0].source
    $result.path = $found[0].path
    $result.risks = @(Get-CcAgentRisks $found[0].path)
    return $result
}

# 派发前校验:返回 config_error 文案(或 $null 表示通过)。通过时把解析结果写入 Spec。
function Get-CcAgentValidationError([hashtable]$Spec) {
    if (-not $Spec.agent) { return $null }
    $resolved = Resolve-CcAgent -Cwd $Spec.cwd -Name $Spec.agent
    if ($resolved.error) { return $resolved.error }
    if ($resolved.risks.Count -gt 0 -and -not $Spec.allow_unsafe_agent) {
        return "agent '$($Spec.agent)' 含危险配置(源: $($resolved.source) $($resolved.path)),拒绝派发: " + ($resolved.risks -join '; ') + '。如确需使用,请显式传 -AllowUnsafeAgent'
    }
    $Spec.agent_source = $resolved.source
    $Spec.agent_path = $resolved.path
    $Spec.agent_risks = @($resolved.risks)
    return $null
}

# resume 角色规则:已记录角色必须保持一致;未记录的旧会话不得凭空引入角色。
# 返回 config_error 文案(或 $null 表示通过)。
function Get-CcResumeAgentError([hashtable]$Spec) {
    if (-not $Spec.resume) { return $null }
    $recorded = $null
    foreach ($f in Get-ChildItem $script:RegistryDir -Filter '*.json' -ErrorAction SilentlyContinue) {
        try { $entry = Read-Utf8File $f.FullName | ConvertFrom-Json -AsHashtable } catch { continue }
        if ($entry['session_id'] -eq $Spec.resume -and $entry['agent']) { $recorded = $entry['agent']; break }
    }
    if ($recorded) {
        if ($Spec.agent -and ($Spec.agent -ne $recorded)) {
            return "resume 角色冲突:会话已记录角色 '$recorded',-Agent '$($Spec.agent)' 不一致,拒绝更换角色"
        }
        # 未传 -Agent 时沿用已记录角色,保证续跑不悄悄换角色
        $Spec.agent = $recorded
        return $null
    }
    if ($Spec.agent) {
        return "resume 旧会话未记录角色,不得凭空引入角色 '$($Spec.agent)',拒绝派发"
    }
    [Console]::Error.WriteLine("cc-delegate: resume 会话 $($Spec.resume) 未记录角色,本次不引入角色,按普通会话续跑")
    return $null
}

# 最小 frontmatter 解析(纯只读,不执行任何内容):返回 {ok, error, fields}。
# 支持标量键、内联列表 [a, b] 与块列表(- item);嵌套键(缩进)忽略,顶层无法解析的行判为坏 frontmatter。
function Get-CcFrontmatter([string]$Content) {
    $result = @{ ok = $false; error = $null; fields = @{} }
    if ($null -eq $Content) { $result.error = '文件为空'; return $result }
    $lines = @($Content -split "`r?`n")
    if ($lines.Count -eq 0 -or $lines[0].Trim() -ne '---') { $result.error = '缺少 frontmatter 起始 ---'; return $result }
    $closeIndex = -1
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t -eq '---' -or $t -eq '...') { $closeIndex = $i; break }
    }
    if ($closeIndex -lt 0) { $result.error = 'frontmatter 未闭合(缺少结束 ---)'; return $result }
    $stripQ = {
        param([string]$Value)
        $t = $Value.Trim()
        if ($t.Length -ge 2) {
            $firstCh = $t.Substring(0, 1)
            $lastCh = $t.Substring($t.Length - 1, 1)
            if (($firstCh -eq '"' -and $lastCh -eq '"') -or ($firstCh -eq "'" -and $lastCh -eq "'")) { return $t.Substring(1, $t.Length - 2) }
        }
        return $t
    }
    $fields = @{}
    $currentKey = $null
    for ($i = 1; $i -lt $closeIndex; $i++) {
        $rawLine = $lines[$i]
        $trimmed = $rawLine.Trim()
        if (-not $trimmed -or $trimmed.StartsWith('#')) { continue }
        $indent = $rawLine.Length - $rawLine.TrimStart().Length
        if ($trimmed -match '^-\s+(.*)$') {
            $itemText = $Matches[1]
            if (-not $currentKey) { $result.error = "frontmatter 列表项缺少所属键: $trimmed"; return $result }
            $itemVal = & $stripQ $itemText
            $cur = $fields[$currentKey]
            if ($cur -is [System.Collections.Generic.List[object]]) {
                [void]$cur.Add($itemVal)
            } elseif ($cur -is [array]) {
                $fields[$currentKey] = @($cur) + @($itemVal)
            } elseif ($cur -is [string] -and $cur) {
                $fields[$currentKey] = @($cur, $itemVal)
            } else {
                $fields[$currentKey] = @($itemVal)
            }
            continue
        }
        if ($indent -eq 0 -and $trimmed -match '^([A-Za-z0-9_-]+)\s*:\s*(.*)$') {
            $key = $Matches[1]
            $val = $Matches[2]
            $currentKey = $key
            $valTrim = $val.Trim()
            if (-not $valTrim) { $fields[$key] = [System.Collections.Generic.List[object]]::new(); continue }
            if ($valTrim.StartsWith('[') -and $valTrim.EndsWith(']')) {
                $inner = $valTrim.Substring(1, $valTrim.Length - 2).Trim()
                if (-not $inner) {
                    $fields[$key] = @()
                } else {
                    $items = [System.Collections.Generic.List[object]]::new()
                    foreach ($part in $inner.Split(',')) {
                        $p = & $stripQ $part
                        if ($p) { [void]$items.Add($p) }
                    }
                    $fields[$key] = $items.ToArray()
                }
                continue
            }
            $fields[$key] = & $stripQ $valTrim
            continue
        }
        if ($indent -gt 0) { continue }
        $result.error = "frontmatter 行无法解析: $trimmed"
        return $result
    }
    foreach ($k in @($fields.Keys)) {
        $v = $fields[$k]
        if ($v -is [System.Collections.Generic.List[object]]) {
            if ($v.Count -eq 0) { $fields[$k] = '' } else { $fields[$k] = $v.ToArray() }
        }
    }
    $result.fields = $fields
    $result.ok = $true
    return $result
}

# result JSON 中 subagent_stats 的单项取值(字典或对象均可);缺失返回 $null
function Get-CcStatValue($Stats, [string]$Key) {
    if ($Stats -is [System.Collections.IDictionary]) {
        if ($Stats.Contains($Key)) { return $Stats[$Key] }
        return $null
    }
    if ($Stats -and ($Stats.PSObject.Properties.Name -contains $Key)) { return $Stats.$Key }
    return $null
}

# 角色文件解析(只读):返回 {ok, error, name, description, model_declared, tools_declared}。
# name 优先取 frontmatter,name 缺失时由相对路径推导(子目录以冒号映射命名空间,如 ns/foo.md -> ns:foo)。
function Get-CcAgentFileInfo {
    param([string]$FilePath, [string]$AgentsRoot)
    $info = @{ ok = $false; error = $null; name = $null; description = $null; model_declared = $null; tools_declared = @() }
    try {
        $content = Read-Utf8File $FilePath
    } catch {
        $info.error = $_.Exception.Message
        return $info
    }
    $fm = Get-CcFrontmatter $content
    if (-not $fm.ok) { $info.error = $fm.error; return $info }
    $fields = $fm.fields
    $nameVal = $null
    if ($fields.ContainsKey('name')) {
        $nv = $fields['name']
        if ($nv -is [array]) { $nv = $nv[0] }
        if ($null -ne $nv -and ("$nv").Trim()) { $nameVal = ("$nv").Trim() }
    }
    if (-not $nameVal) {
        $rel = [System.IO.Path]::GetRelativePath($AgentsRoot, $FilePath)
        $parts = @($rel -split '[\\/]+' | Where-Object { $_ })
        if ($parts.Count -eq 0) { $info.error = '无法由路径推导角色名'; return $info }
        $lastSeg = $parts[$parts.Count - 1]
        if ($lastSeg -like '*.md') { $lastSeg = $lastSeg.Substring(0, $lastSeg.Length - 3) }
        $parts[$parts.Count - 1] = $lastSeg
        $nameVal = ($parts -join ':')
    }
    $descVal = $null
    if ($fields.ContainsKey('description')) {
        $dv = $fields['description']
        if ($dv -is [array]) { $dv = ($dv -join ' ') }
        if ($null -ne $dv -and ("$dv").Trim()) { $descVal = ("$dv").Trim() }
    }
    $modelVal = $null
    if ($fields.ContainsKey('model')) {
        $mv = $fields['model']
        if ($mv -is [array]) { $mv = $mv[0] }
        if ($null -ne $mv -and ("$mv").Trim()) { $modelVal = ("$mv").Trim() }
    }
    $toolsList = @()
    if ($fields.ContainsKey('tools')) {
        $tv = $fields['tools']
        $tmp = [System.Collections.Generic.List[object]]::new()
        if ($tv -is [array]) {
            foreach ($it in $tv) {
                $s = ("$it").Trim()
                if ($s) { [void]$tmp.Add($s) }
            }
        } elseif ($null -ne $tv -and ("$tv").Trim()) {
            foreach ($part in (("$tv").Split(','))) {
                $s = $part.Trim()
                if ($s) { [void]$tmp.Add($s) }
            }
        }
        $toolsList = $tmp.ToArray()
    }
    $info.ok = $true
    $info.name = $nameVal
    $info.description = $descVal
    $info.model_declared = $modelVal
    $info.tools_declared = $toolsList
    return $info
}

# envelope 用:角色 frontmatter 声明的 model。无角色返回 $null;声明过返回声明值;解析不到返回 'unknown'。
function Get-CcAgentModelDeclared([hashtable]$Spec) {
    if (-not $Spec.agent) { return $null }
    $path = $null
    if ($Spec.ContainsKey('agent_path') -and $Spec.agent_path) {
        $path = $Spec.agent_path
    } else {
        try {
            $r = Resolve-CcAgent -Cwd $Spec.cwd -Name $Spec.agent
            if ($r.found) { $path = $r.path }
        } catch { }
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return 'unknown' }
    try {
        $fm = Get-CcFrontmatter (Read-Utf8File $path)
        if (-not $fm.ok) { return 'unknown' }
        $mv = $null
        if ($fm.fields.ContainsKey('model')) { $mv = $fm.fields['model'] }
        if ($mv -is [array]) { $mv = $mv[0] }
        if ($null -ne $mv -and ("$mv").Trim()) { return ("$mv").Trim() }
        return $null
    } catch { return 'unknown' }
}

# agents 命令:只读扫描本机角色清单,不执行角色内容/hooks,不写任何配置。
# 范围:项目 <Cwd>/.claude/agents、用户 ~/.claude/agents(均递归,子目录映射冒号命名空间)、
# 用户 ~/.claude/plugins 下的 agents 目录(尽力而为,读不到在 scanned 中标记 unknown)。
# 重名按作用域优先(project > user > plugin)保留首个并把其余路径记入 conflicts;坏 frontmatter 跳过并记 warnings。
function Get-CcAgentCatalog {
    param([string]$Cwd)
    $warnings = [System.Collections.Generic.List[string]]::new()
    $scanned = [System.Collections.Generic.List[object]]::new()
    $candidates = [System.Collections.Generic.List[object]]::new()
    $rootCwd = $Cwd
    if (-not $rootCwd) { $rootCwd = (Get-Location).Path }
    try {
        if (Test-Path -LiteralPath $rootCwd) {
            $rootCwd = (Resolve-Path -LiteralPath $rootCwd).Path
        } else {
            $warnings.Add("Cwd 不存在,项目角色不可扫描: $Cwd")
            $rootCwd = [System.IO.Path]::GetFullPath($rootCwd)
        }
    } catch { $warnings.Add("Cwd 解析失败: $($_.Exception.Message)") }
    $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } elseif ($HOME) { $HOME } else { $null }

    $rootSpecs = [System.Collections.Generic.List[object]]::new()
    [void]$rootSpecs.Add(@{ scope = 'project'; priority = 0; path = (Join-Path $rootCwd '.claude\agents') })
    if ($userHome) { [void]$rootSpecs.Add(@{ scope = 'user'; priority = 1; path = (Join-Path $userHome '.claude\agents') }) }

    $pluginsRoot = if ($userHome) { Join-Path $userHome '.claude\plugins' } else { $null }
    $pluginDirs = [System.Collections.Generic.List[string]]::new()
    $pluginScanFailed = $false
    if ($pluginsRoot -and (Test-Path -LiteralPath $pluginsRoot)) {
        try {
            $foundDirs = @(Get-ChildItem -LiteralPath $pluginsRoot -Directory -Recurse -Filter 'agents' -ErrorAction Stop | Sort-Object -Property FullName)
            foreach ($d in $foundDirs) { [void]$pluginDirs.Add($d.FullName) }
        } catch {
            $pluginScanFailed = $true
            $warnings.Add("插件角色目录扫描失败 ($pluginsRoot): $($_.Exception.Message)")
        }
    }
    foreach ($pd in $pluginDirs) { [void]$rootSpecs.Add(@{ scope = 'plugin'; priority = 2; path = $pd }) }

    foreach ($root in $rootSpecs) {
        $rootPath = $root.path
        $exists = $false
        if ($rootPath) { $exists = Test-Path -LiteralPath $rootPath }
        $status = if (-not $rootPath) { 'unknown' } elseif ($exists) { 'ok' } else { 'missing' }
        $files = @()
        if ($exists) {
            try {
                $files = @(Get-ChildItem -LiteralPath $rootPath -Filter '*.md' -File -Recurse -ErrorAction Stop | Sort-Object -Property FullName)
            } catch {
                $warnings.Add("角色目录扫描失败 ($rootPath): $($_.Exception.Message)")
            }
        }
        $scanned.Add([ordered]@{ path = $rootPath; scope = $root.scope; status = $status; count = $files.Count })
        foreach ($file in $files) {
            $info = Get-CcAgentFileInfo -FilePath $file.FullName -AgentsRoot $rootPath
            if (-not $info.ok) {
                $warnings.Add("坏 frontmatter 已跳过: $($file.FullName) - $($info.error)")
                continue
            }
            $candidates.Add(@{
                name           = $info.name
                description    = $info.description
                path           = $file.FullName
                scope          = $root.scope
                priority       = $root.priority
                model_declared = $info.model_declared
                tools_declared = @($info.tools_declared)
                risks          = @(Get-CcAgentRisks $file.FullName)
            })
        }
    }
    if (-not $pluginsRoot -or -not (Test-Path -LiteralPath $pluginsRoot)) {
        $scanned.Add([ordered]@{ path = $pluginsRoot; scope = 'plugin'; status = 'unknown'; count = 0 })
    } elseif ($pluginDirs.Count -eq 0) {
        $pluginRootStatus = if ($pluginScanFailed) { 'unknown' } else { 'ok' }
        $scanned.Add([ordered]@{ path = $pluginsRoot; scope = 'plugin'; status = $pluginRootStatus; count = 0 })
    }

    $winners = [ordered]@{}
    $conflictsMap = @{}
    $winnerOrder = [System.Collections.Generic.List[string]]::new()
    foreach ($cand in $candidates) {
        $key = $cand.name
        if (-not $key) { continue }
        if (-not $winners.Contains($key)) {
            $winners[$key] = $cand
            $conflictsMap[$key] = [System.Collections.Generic.List[string]]::new()
            $winnerOrder.Add($key)
        } else {
            $conflictsMap[$key].Add($cand.path)
        }
    }
    $agentsList = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $winnerOrder) {
        $w = $winners[$key]
        $confList = $conflictsMap[$key]
        $agentsList.Add([ordered]@{
            name           = $w.name
            description    = $w.description
            source         = $w.path
            scope          = $w.scope
            model_declared = $w.model_declared
            tools_declared = @($w.tools_declared)
            available      = $true
            conflicts      = @($confList)
            risks          = @($w.risks)
            evidence       = $w.path
        })
        if ($confList.Count -gt 0) {
            $warnings.Add("agent '$key' 重名冲突,已按作用域优先保留 $($w.scope): " + ($confList -join '; '))
        }
    }
    return [ordered]@{
        cc_delegate = '1.0'
        cwd         = $rootCwd
        agents      = @($agentsList.ToArray())
        scanned     = @($scanned.ToArray())
        warnings    = @($warnings.ToArray())
    }
}

function ConvertFrom-CcStdout([string]$Stdout) {
    $lines = ($Stdout -split "`r?`n")
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i].Trim()
        if (-not $line.StartsWith('{')) { continue }
        try { return (ConvertFrom-Json $line -AsHashtable) } catch { continue }
    }
    return $null
}

# ---------- worktree 管理 ----------
function New-CcWorktree([string]$RepoCwd, [string]$WtName, [string]$WtBranch) {
    $root = (& git -C $RepoCwd rev-parse --show-toplevel 2>$null)
    if (-not $root) { throw "不是 git 仓库: $RepoCwd" }
    $root = $root.Trim()
    if (-not $WtName) { throw 'worktree 需要 -Name <名称>' }
    if (-not $WtBranch) { $WtBranch = "cc-delegate/$WtName" }
    $repoName = Split-Path -Leaf $root
    $wtRoot = Join-Path (Split-Path -Parent $root) "$repoName-wt"
    $wtPath = Join-Path $wtRoot $WtName
    if (Test-Path $wtPath) { throw "worktree 路径已存在: $wtPath(先 remove 或换名称)" }
    New-Item -ItemType Directory -Path $wtRoot -Force | Out-Null
    $branchExists = (& git -C $root rev-parse --verify --quiet "refs/heads/$WtBranch" 2>$null)
    if ($branchExists) {
        $gitOut = & git -C $root worktree add $wtPath $WtBranch 2>&1
    } else {
        $gitOut = & git -C $root worktree add -b $WtBranch $wtPath 2>&1
    }
    if ($LASTEXITCODE -ne 0) { throw "git worktree add 失败: $gitOut" }
    return @{ name = $WtName; branch = $WtBranch; path = $wtPath; repo_root = $root }
}

function Remove-CcWorktree([string]$RepoCwd, [string]$WtName, [bool]$Force, [bool]$DelBranch) {
    $root = (& git -C $RepoCwd rev-parse --show-toplevel 2>$null)
    if (-not $root) { throw "不是 git 仓库: $RepoCwd" }
    $root = $root.Trim()
    $repoName = Split-Path -Leaf $root
    $wtPath = Join-Path (Split-Path -Parent $root) "$repoName-wt\$WtName"
    $wtPath = $wtPath -replace '\\', [System.IO.Path]::DirectorySeparatorChar
    $args = @('-C', $root, 'worktree', 'remove')
    if ($Force) { $args += '--force' }
    $args += $wtPath
    $gitOut = & git @args 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git worktree remove 失败: $gitOut;有未合并改动时先验收合并,或加 -WtForce 强删" }
    if ($DelBranch) {
        & git -C $root branch -d "cc-delegate/$WtName" 2>$null
    }
    return @{ name = $WtName; path = $wtPath; removed = $true; branch_deleted = [bool]$DelBranch }
}

# ---------- 单任务执行 ----------
function Start-CcTaskProcess([hashtable]$Spec) {
    $claudeExe = Resolve-ClaudeExe
    if (-not $claudeExe) { throw '未找到 claude 可执行文件(claude 不在 PATH,或 npm 全局安装缺失)' }

    $preset = Get-ModePreset $Spec.mode
    $allowed = @($preset.allowed) + (Get-ExtraTools $Spec.allowed_tools)
    $disallowed = @($preset.disallowed) + (Get-ExtraTools $Spec.disallowed_tools)

    $argList = [System.Collections.Generic.List[string]]::new()
    $argList.Add('-p')
    $argList.Add('--output-format'); $argList.Add('json')
    $argList.Add('--permission-prompts'); $argList.Add('none')   # 无人应答的权限请求自动拒绝,防挂起
    if ($Spec.resume) {
        $argList.Add('--resume'); $argList.Add($Spec.resume)
    } else {
        # 未指定则预先生成 UUID 传给 --session-id:任务即使被取消/超时,会话 ID 也已知,可 resume 续跑
        if (-not $Spec.session_id) { $Spec.session_id = [guid]::NewGuid().ToString() }
        $argList.Add('--session-id'); $argList.Add($Spec.session_id)
    }
    # 模型继承:仅当显式指定才传 --model(禁止静默切换)
    if ($Spec.model) {
        $argList.Add('--model'); $argList.Add($Spec.model)
    }
    # 角色派发:仅当显式指定(或 resume 沿用已记录角色)才传 --agent;无角色时不传,行为与旧版一致
    if ($Spec.agent) {
        $argList.Add('--agent'); $argList.Add($Spec.agent)
    }
    $perm = if ($Spec.permission_mode) { $Spec.permission_mode } else { $preset.permissionMode }
    if ($perm) {
        $argList.Add('--permission-mode'); $argList.Add($perm)
    }
    if ($allowed.Count -gt 0) {
        $argList.Add('--allowedTools')
        foreach ($t in $allowed) { $argList.Add($t) }
    }
    if ($disallowed.Count -gt 0) {
        $argList.Add('--disallowedTools')
        foreach ($t in $disallowed) { $argList.Add($t) }
    }
    if ($Spec.max_budget_usd -gt 0) {
        $argList.Add('--max-budget-usd'); $argList.Add("$($Spec.max_budget_usd)")
    }
    if ($Spec.max_turns -gt 0) {
        $argList.Add('--max-turns'); $argList.Add("$($Spec.max_turns)")
    }
    if ($Spec.json_schema) {
        $argList.Add('--json-schema'); $argList.Add($Spec.json_schema)
    }

    $promptText = $Spec.prompt
    if ($Spec.prompt_file) { $promptText = Read-Utf8File $Spec.prompt_file }
    if (-not $promptText) { throw 'prompt 为空(需要 -Prompt 或 -PromptFile)' }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $claudeExe
    foreach ($a in $argList) { [void]$psi.ArgumentList.Add($a) }
    $psi.WorkingDirectory = $Spec.cwd
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = $script:Utf8NoBom
    $psi.StandardOutputEncoding = $script:Utf8NoBom
    $psi.StandardErrorEncoding = $script:Utf8NoBom
    # 递归防护标记:子进程环境内禁止再次发起委派
    $psi.Environment['CC_DELEGATE_ACTIVE'] = '1'

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $proc.StandardInput.Write($promptText)
    $proc.StandardInput.Close()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    return @{
        proc     = $proc
        outTask  = $outTask
        errTask  = $errTask
        started  = [DateTimeOffset]::Now
        deadline = if ($Spec.timeout_sec -gt 0) { [DateTimeOffset]::Now.AddSeconds($Spec.timeout_sec) } else { [DateTimeOffset]::MaxValue }
    }
}

function Wait-CcTaskProcess([hashtable]$Ctx, [string]$TaskId) {
    $timedOut = $false
    $cancelled = $false
    $proc = $Ctx.proc
    $cancelFlag = Join-Path $script:RegistryDir "$TaskId.cancel"
    while (-not $proc.HasExited) {
        if (Test-Path $cancelFlag) {
            try { $proc.Kill($true) } catch { }
            $cancelled = $true
            break
        }
        if ([DateTimeOffset]::Now -gt $Ctx.deadline) {
            try { $proc.Kill($true) } catch { }
            $timedOut = $true
            break
        }
        Start-Sleep -Milliseconds 300
    }
    # 竞态兜底:cancel 命令可能先杀进程后写标记,进程已退出时循环不会检查标记
    if (-not $cancelled -and -not $timedOut -and (Test-Path $cancelFlag)) { $cancelled = $true }
    try { $proc.WaitForExit() } catch { }
    return @{
        stdout   = (Get-SafeTaskText $Ctx.outTask '<stdout-unclosed>')
        stderr   = (Get-SafeTaskText $Ctx.errTask '<stderr-unclosed>')
        timedOut = $timedOut
        cancelled = $cancelled
        exitCode = $proc.ExitCode
    }
}

# 子进程树被杀后,孤儿进程可能仍持有管道写端导致 ReadToEndAsync 永久阻塞——限时等待,超时放弃
function Get-SafeTaskText($Task, [string]$Fallback) {
    try {
        if ($Task.Wait(3000)) { return $Task.Result }
    } catch { }
    return $Fallback
}

function Complete-CcTask {
    param(
        [hashtable]$Spec,
        [string]$TaskId,
        [hashtable]$Run,
        [hashtable]$WtInfo,
        [string]$ErrorMessage
    )
    $parsed = $null
    if ($Run.stdout) { $parsed = ConvertFrom-CcStdout $Run.stdout }

    $status = 'ok'
    if ($Run.timedOut) { $status = 'timeout' }
    elseif ($Run.cancelled) { $status = 'cancelled' }
    elseif ($ErrorMessage) { $status = 'config_error' }
    elseif ($null -eq $parsed) { $status = 'parse_error' }
    elseif ($parsed.ContainsKey('is_error') -and $parsed['is_error']) {
        $status = if ($parsed.ContainsKey('api_error_status') -and $parsed['api_error_status']) { 'api_error' } else { 'task_error' }
    }

    $tokens = @{ input = 0; output = 0; cache_read = 0; cache_creation = 0 }
    $usage = $null; $modelUsage = $null; $models = @(); $totalCost = $null
    $sessionId = $Spec.session_id; $resultText = $null; $isError = $null
    $numTurns = $null; $durationMs = $null; $denials = @()

    if ($parsed) {
        if ($parsed.ContainsKey('session_id')) { $sessionId = $parsed['session_id'] }
        if ($parsed.ContainsKey('result')) { $resultText = $parsed['result'] }
        if ($parsed.ContainsKey('is_error')) { $isError = $parsed['is_error'] }
        if ($parsed.ContainsKey('num_turns')) { $numTurns = $parsed['num_turns'] }
        if ($parsed.ContainsKey('duration_ms')) { $durationMs = $parsed['duration_ms'] }
        if ($parsed.ContainsKey('total_cost_usd')) { $totalCost = $parsed['total_cost_usd'] }
        if ($parsed.ContainsKey('permission_denials') -and $parsed['permission_denials']) { $denials = $parsed['permission_denials'] }
        if ($parsed.ContainsKey('usage') -and $parsed['usage']) {
            $usage = $parsed['usage']
            $tokens = @{
                input          = [int64]$usage['input_tokens']
                output         = [int64]$usage['output_tokens']
                cache_read     = [int64]$usage['cache_read_input_tokens']
                cache_creation = [int64]$usage['cache_creation_input_tokens']
            }
        }
        if ($parsed.ContainsKey('modelUsage') -and $parsed['modelUsage']) {
            $modelUsage = $parsed['modelUsage']
            $models = @($modelUsage.Keys)
        }
    }

    $errorText = $ErrorMessage
    if (-not $errorText -and $status -in @('api_error', 'task_error', 'parse_error') -and $parsed -and $parsed.ContainsKey('result')) {
        $errorText = "$($parsed['result'])"
        if ($parsed.ContainsKey('api_error_type') -and $parsed['api_error_type']) {
            $errorText = "[$($parsed['api_error_type'])] $errorText"
        }
    }

    # --- 审计字段(仅追加,既有字段不动) ---
    $agentRequested = if ($Spec.agent) { $Spec.agent } else { $null }
    $agentSource = if ($Spec.ContainsKey('agent_source') -and $Spec.agent_source) { $Spec.agent_source } else { $null }
    $agentResolved = if ($agentSource -and $agentRequested) { $agentRequested } else { $null }
    $agentEvidence = if ($agentSource) { 'unverified' } else { 'unknown' }
    $presetForPolicy = Get-ModePreset $Spec.mode
    $permEffectiveRaw = if ($Spec.permission_mode) { $Spec.permission_mode } elseif ($presetForPolicy) { $presetForPolicy.permissionMode } else { $null }
    $permEffective = if ($permEffectiveRaw) { $permEffectiveRaw } else { $null }
    $effectivePolicy = [ordered]@{
        mode             = $Spec.mode
        permission_mode  = $permEffective
        disallowed_agents = 'Agent,Task'
        preset_mode      = $Spec.mode
    }
    $agentModelDeclared = Get-CcAgentModelDeclared $Spec
    $subagentSummary = $null
    if ($parsed -and $parsed.ContainsKey('subagent_stats') -and $parsed['subagent_stats']) {
        $st = $parsed['subagent_stats']
        $subagentSummary = [ordered]@{
            spawned   = Get-CcStatValue $st 'spawned'
            max_depth = Get-CcStatValue $st 'max_depth'
            failed    = Get-CcStatValue $st 'failed'
        }
    }

    $envelope = [ordered]@{
        cc_delegate        = '1.0'
        task_id            = $TaskId
        mode               = $Spec.mode
        status             = $status
        exit_code          = $Run.exitCode
        session_id         = $sessionId
        models             = $models
        result             = $resultText
        is_error           = $isError
        num_turns          = $numTurns
        duration_ms        = $durationMs
        tokens             = $tokens
        usage              = $usage
        model_usage        = $modelUsage
        total_cost_usd     = $totalCost
        permission_denials = $denials
        worktree           = $WtInfo
        cwd                = $Spec.cwd
        timeout_sec        = $Spec.timeout_sec
        error              = $errorText
        started_at         = $Spec._started_at
        finished_at        = [DateTimeOffset]::Now.ToString('o')
        agent_requested          = $agentRequested
        agent_resolved           = $agentResolved
        agent_source             = $agentSource
        agent_evidence           = $agentEvidence
        effective_policy         = $effectivePolicy
        agent_model_declared     = $agentModelDeclared
        subagent_event_summary   = $subagentSummary
    }

    # 注册表更新(终态)
    $regPath = Join-Path $script:RegistryDir "$TaskId.json"
    $reg = @{
        task_id     = $TaskId
        status      = $status
        session_id  = $sessionId
        mode        = $Spec.mode
        cwd         = $Spec.cwd
        worktree    = $WtInfo
        timeout_sec = $Spec.timeout_sec
        started_at  = $Spec._started_at
        finished_at = $envelope['finished_at']
        tokens      = $tokens
    }
    $reg['agent'] = $agentRequested
    $reg['agent_source'] = $agentSource
    $reg['agent_resolved'] = $agentResolved
    $reg['agent_evidence'] = $agentEvidence
    $reg['agent_model_declared'] = $agentModelDeclared
    Write-Utf8File $regPath ($reg | ConvertTo-Json -Depth 6)

    # 诊断日志
    $logPath = Join-Path $script:LogDir "$TaskId.log"
    $logText = @(
        "=== cc-delegate $TaskId ===",
        "status: $status  exit_code: $($Run.exitCode)",
        "--- stderr ---",
        $Run.stderr,
        "--- stdout ---",
        $Run.stdout
    ) -join "`n"
    Write-Utf8File $logPath $logText

    return $envelope
}

function Invoke-CcTask {
    param([hashtable]$Spec)

    if ($script:RecursionGuard) {
        throw "递归委派被禁止:当前进程已在 cc-delegate 子代理环境内(CC_DELEGATE_ACTIVE=1)"
    }

    $taskId = if ($Spec.task_id) { $Spec.task_id } else { New-TaskId }
    $Spec.task_id = $taskId
    # 清掉同 ID 的陈旧取消标记,否则重跑已取消过的 TaskId 会被立即杀掉
    Remove-Item (Join-Path $script:RegistryDir "$taskId.cancel") -ErrorAction SilentlyContinue
    if (-not $Spec.timeout_sec) { $Spec.timeout_sec = 900 }
    $Spec._started_at = [DateTimeOffset]::Now.ToString('o')
    try {
        if (-not $Spec.cwd) { $Spec.cwd = (Get-Location).Path }
        $Spec.cwd = (Resolve-Path -LiteralPath $Spec.cwd -ErrorAction Stop).Path
    } catch {
        return (Complete-CcTask -Spec $Spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage "cwd 无效: $($_.Exception.Message)")
    }

    $wtInfo = $null
    $wtError = $null
    try {
        if ($Spec.worktree) {
            $wtInfo = New-CcWorktree -RepoCwd $Spec.cwd -WtName $Spec.worktree -WtBranch $Spec.worktree_branch
            $Spec.cwd = $wtInfo.path
        }
    } catch {
        $wtError = $_.Exception.Message
    }

    # 派发前校验:resume 角色规则 + 角色存在/冲突/危险配置,失败直接 config_error,禁止默默回退
    $agentError = (Get-CcResumeAgentError $Spec)
    if (-not $agentError) { $agentError = (Get-CcAgentValidationError $Spec) }
    if ($agentError) {
        $envelope = Complete-CcTask -Spec $Spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $agentError
        return $envelope
    }

    # 注册表先写 running(含 PID,供 cancel/status 查用);agent 为并行审计任务预留
    $regPath = Join-Path $script:RegistryDir "$taskId.json"
    Write-Utf8File $regPath (@{
        task_id = $taskId; status = 'running'; mode = $Spec.mode; cwd = $Spec.cwd
        worktree = $wtInfo; timeout_sec = $Spec.timeout_sec; started_at = $Spec._started_at; pid = $null
        agent = $Spec.agent
    } | ConvertTo-Json -Depth 6)

    if ($wtError) {
        $envelope = Complete-CcTask -Spec $Spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $wtError
        return $envelope
    }

    try {
        $ctx = Start-CcTaskProcess -Spec $Spec
    } catch {
        $envelope = Complete-CcTask -Spec $Spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $wtInfo -ErrorMessage $_.Exception.Message
        return $envelope
    }

    # 补写 PID 与预生成的 session_id(Start-CcTaskProcess 可能新生成)
    $regRaw = Read-Utf8File $regPath | ConvertFrom-Json -AsHashtable
    $regRaw['pid'] = $ctx.proc.Id
    $regRaw['session_id'] = $Spec.session_id
    Write-Utf8File $regPath ($regRaw | ConvertTo-Json -Depth 6)

    $run = Wait-CcTaskProcess -Ctx $ctx -TaskId $taskId
    return (Complete-CcTask -Spec $Spec -TaskId $taskId -Run $run -WtInfo $wtInfo -ErrorMessage $null)
}

function New-SpecFromParams {
    $spec = @{
        mode             = $Mode
        prompt           = $Prompt
        prompt_file      = $PromptFile
        cwd              = $Cwd
        timeout_sec      = $TimeoutSec
        session_id       = $SessionId
        resume           = $Resume
        model            = $Model
        agent            = $Agent
        allow_unsafe_agent = [bool]$AllowUnsafeAgent
        worktree         = $Worktree
        task_id          = $TaskId
        max_budget_usd   = $MaxBudgetUsd
        max_turns        = $MaxTurns
        json_schema      = $JsonSchema
        allowed_tools    = $AllowedTools
        disallowed_tools = $DisallowedTools
        permission_mode  = $PermissionMode
    }
    return $spec
}

# 顶层兜底:任何未捕获异常都以 config_error envelope 输出,保证调用方总能拿到结构化 JSON
function New-CcFailureEnvelope([string]$FailTaskId, [string]$Message) {
    $failAgentRequested = if ($Agent) { $Agent } else { $null }
    $failPreset = Get-ModePreset $Mode
    $failPermRaw = if ($PermissionMode) { $PermissionMode } elseif ($failPreset) { $failPreset.permissionMode } else { $null }
    $failPerm = if ($failPermRaw) { $failPermRaw } else { $null }
    $failModelDeclared = if ($failAgentRequested) { 'unknown' } else { $null }
    return [ordered]@{
        cc_delegate        = '1.0'
        task_id            = $FailTaskId
        mode               = $Mode
        status             = 'config_error'
        exit_code          = -1
        session_id         = $SessionId
        models             = @()
        result             = $null
        is_error           = $null
        num_turns          = $null
        duration_ms        = $null
        tokens             = @{ input = 0; output = 0; cache_read = 0; cache_creation = 0 }
        usage              = $null
        model_usage        = $null
        total_cost_usd     = $null
        permission_denials = @()
        worktree           = $null
        cwd                = $Cwd
        timeout_sec        = $TimeoutSec
        error              = $Message
        started_at         = $null
        finished_at        = [DateTimeOffset]::Now.ToString('o')
        agent_requested          = $failAgentRequested
        agent_resolved           = $null
        agent_source             = $null
        agent_evidence           = 'unknown'
        effective_policy         = [ordered]@{ mode = $Mode; permission_mode = $failPerm; disallowed_agents = 'Agent,Task'; preset_mode = $Mode }
        agent_model_declared     = $failModelDeclared
        subagent_event_summary   = $null
    }
}

# ---------- 命令分发 ----------
switch ($Command) {
    'doctor' {
        $claudeExe = Resolve-ClaudeExe
        $version = if ($claudeExe) { Get-CcVersion $claudeExe } else { $null }
        $authStatus = $null
        $settingsModel = $null
        try {
            $authRaw = & $claudeExe auth status 2>$null
            $authStatus = ($authRaw | ConvertFrom-Json)
        } catch { }
        try {
            $settingsPath = Join-Path $env:USERPROFILE '.claude\settings.json'
            if (Test-Path $settingsPath) {
                $settings = Read-Utf8File $settingsPath | ConvertFrom-Json -AsHashtable
                $settingsModel = $settings['model']
            }
        } catch { }
        $doctor = [ordered]@{
            ok              = [bool]($claudeExe -and $version)
            claude_exe      = $claudeExe
            version         = $version
            settings_model  = $settingsModel
            auth_logged_in  = if ($authStatus) { $authStatus.loggedIn } else { $null }
            auth_method     = if ($authStatus) { $authStatus.authMethod } else { $null }
            state_dir       = $StateDir
            guard_active    = [bool]$script:RecursionGuard
            pwsh            = $PSVersionTable.PSVersion.ToString()
        }
        $json = $doctor | ConvertTo-Json -Depth 4
        Write-Utf8File (Join-Path $StateDir 'doctor.json') $json
        [Console]::Out.WriteLine($json)
        exit 0
    }

    'run' {
        try {
            $envelope = Invoke-CcTask -Spec (New-SpecFromParams)
        } catch {
            $envelope = New-CcFailureEnvelope -FailTaskId $TaskId -Message $_.Exception.Message
        }
        $json = $envelope | ConvertTo-Json -Depth 8
        if ($OutFile) { Write-Utf8File $OutFile $json }
        [Console]::Out.WriteLine($json)
        switch ($envelope['status']) {
            'ok' { exit 0 }
            'timeout' { exit 20 }
            'cancelled' { exit 21 }
            'config_error' { exit 23 }
            default { exit 22 }
        }
    }

    'resume' {
        if (-not $Resume) { throw 'resume 需要 -Resume <session_id>' }
        try {
            $envelope = Invoke-CcTask -Spec (New-SpecFromParams)
        } catch {
            $envelope = New-CcFailureEnvelope -FailTaskId $TaskId -Message $_.Exception.Message
        }
        $json = $envelope | ConvertTo-Json -Depth 8
        if ($OutFile) { Write-Utf8File $OutFile $json }
        [Console]::Out.WriteLine($json)
        switch ($envelope['status']) {
            'ok' { exit 0 }
            'timeout' { exit 20 }
            'cancelled' { exit 21 }
            'config_error' { exit 23 }
            default { exit 22 }
        }
    }

    'batch' {
        if (-not $TasksFile) { throw 'batch 需要 -TasksFile <tasks.json>' }
        if ($script:RecursionGuard) { throw '递归委派被禁止:当前进程已在 cc-delegate 子代理环境内(CC_DELEGATE_ACTIVE=1)' }
        $cfg = Read-Utf8File $TasksFile | ConvertFrom-Json -AsHashtable
        $taskList = $cfg['tasks']
        if (-not $taskList) { throw 'tasks.json 缺少 tasks 数组' }
        $mpRaw = $MaxParallel
        if ($cfg.ContainsKey('max_parallel') -and $null -ne $cfg['max_parallel']) { $mpRaw = $cfg['max_parallel'] }
        $mpValid = $true; $mpInt = 0
        try { $mpInt = [int]$mpRaw } catch { $mpValid = $false }
        if (-not $mpValid -or $mpInt -lt 1 -or $mpInt -gt 16) {
            $mpEnvelope = New-CcFailureEnvelope -FailTaskId $TaskId -Message "max_parallel 越界或非法: $mpRaw,必须在 1..16 范围内,拒绝启动批次"
            $mpJson = $mpEnvelope | ConvertTo-Json -Depth 8
            if ($OutFile) { Write-Utf8File $OutFile $mpJson }
            [Console]::Out.WriteLine($mpJson)
            exit 23
        }
        $MaxParallel = $mpInt

        # 构建任务规格
        # 启动前预检:批次内显式 task_id / worktree 名称重复的任务标记为 config_error(其余继续),不静默改名/截断
        $seenTaskIds = @{}
        $seenWorktrees = @{}
        $queue = [System.Collections.Generic.Queue[hashtable]]::new()
        foreach ($t in $taskList) {
            $spec = @{
                mode             = if ($t['mode']) { $t['mode'] } else { 'review' }
                prompt           = $t['prompt']
                prompt_file      = $t['prompt_file']
                cwd              = if ($t['cwd']) { $t['cwd'] } else { $Cwd }
                timeout_sec      = if ($t['timeout_sec']) { [int]$t['timeout_sec'] } else { $TimeoutSec }
                session_id       = $t['session_id']
                model            = if ($t['model']) { $t['model'] } else { $Model }
                agent            = if ($t['agent']) { $t['agent'] } else { $Agent }
                allow_unsafe_agent = if ($t.ContainsKey('allow_unsafe_agent') -and $null -ne $t['allow_unsafe_agent']) { [bool]$t['allow_unsafe_agent'] } else { [bool]$AllowUnsafeAgent }
                worktree         = $t['worktree']
                worktree_branch  = $t['worktree_branch']
                task_id          = if ($t['id']) { $t['id'] } else { $null }
                max_budget_usd   = if ($t['max_budget_usd']) { [double]$t['max_budget_usd'] } else { $MaxBudgetUsd }
                max_turns        = if ($t['max_turns']) { [int]$t['max_turns'] } else { $MaxTurns }
                json_schema      = $t['json_schema']
                allowed_tools    = $t['allowed_tools']
                disallowed_tools = $t['disallowed_tools']
                permission_mode  = $t['permission_mode']
            }
            $dupReasons = @()
            $explicitId = if ($t['id']) { [string]$t['id'] } else { $null }
            if ($explicitId) {
                if ($seenTaskIds.ContainsKey($explicitId)) { $dupReasons += "批次内重复 task_id '$explicitId',拒绝启动该任务" } else { $seenTaskIds[$explicitId] = $true }
            }
            $wtNameForDup = if ($t['worktree']) { [string]$t['worktree'] } else { $null }
            if ($wtNameForDup) {
                $wtKey = $wtNameForDup.ToLowerInvariant()
                if ($seenWorktrees.ContainsKey($wtKey)) { $dupReasons += "批次内重复 worktree 名称 '$wtNameForDup',拒绝启动该任务" } else { $seenWorktrees[$wtKey] = $true }
            }
            $spec['_config_error'] = if ($dupReasons.Count -gt 0) { $dupReasons -join '; ' } else { $null }
            $queue.Enqueue($spec)
        }

        # 并行执行(进程级并行,各自独立超时/取消/结果)
        $results = [System.Collections.Generic.List[hashtable]]::new()
        $active = [System.Collections.Generic.List[hashtable]]::new()
        $taskIdSet = @{}
        while ($queue.Count -gt 0 -or $active.Count -gt 0) {
            while ($queue.Count -gt 0 -and $active.Count -lt $MaxParallel) {
                $spec = $queue.Dequeue()
                if (-not $spec._started_at) { $spec._started_at = [DateTimeOffset]::Now.ToString('o') }
                if ($spec.task_id) {
                    $taskId = $spec.task_id
                } else {
                    do { $taskId = New-TaskId } while ($taskIdSet.ContainsKey($taskId))
                }
                $taskIdSet[$taskId] = $true
                $spec.task_id = $taskId
                Remove-Item (Join-Path $script:RegistryDir "$taskId.cancel") -ErrorAction SilentlyContinue
                if ($spec._config_error) {
                    $results.Add((Complete-CcTask -Spec $spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $spec._config_error))
                    continue
                }
                $setupError = $null
                try {
                    if (-not $spec.cwd) { $spec.cwd = (Get-Location).Path }
                    $spec.cwd = (Resolve-Path -LiteralPath $spec.cwd -ErrorAction Stop).Path
                } catch { $setupError = $_.Exception.Message }
                $spec._started_at = [DateTimeOffset]::Now.ToString('o')
                if ($setupError) {
                    $results.Add((Complete-CcTask -Spec $spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $setupError))
                    continue
                }

                $agentError = (Get-CcResumeAgentError $spec)
                if (-not $agentError) { $agentError = (Get-CcAgentValidationError $spec) }
                if ($agentError) {
                    $results.Add((Complete-CcTask -Spec $spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $agentError))
                    continue
                }

                $wtInfo = $null
                $wtError = $null
                try {
                    if ($spec.worktree) {
                        $wtInfo = New-CcWorktree -RepoCwd $spec.cwd -WtName $spec.worktree -WtBranch $spec.worktree_branch
                        $spec.cwd = $wtInfo.path
                    }
                } catch { $wtError = $_.Exception.Message }

                if ($wtError) {
                    $results.Add((Complete-CcTask -Spec $spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $null -ErrorMessage $wtError))
                    continue
                }

                try {
                    $ctx = Start-CcTaskProcess -Spec $spec
                    # running 注册(含 PID 与 session_id),供 cancel/status 使用
                    Write-Utf8File (Join-Path $script:RegistryDir "$taskId.json") (@{
                        task_id = $taskId; status = 'running'; mode = $spec.mode; cwd = $spec.cwd
                        worktree = $wtInfo; timeout_sec = $spec.timeout_sec; started_at = $spec._started_at
                        pid = $ctx.proc.Id; session_id = $spec.session_id; agent = $spec.agent
                    } | ConvertTo-Json -Depth 6)
                    $active.Add(@{ spec = $spec; ctx = $ctx; wt = $wtInfo })
                } catch {
                    $results.Add((Complete-CcTask -Spec $spec -TaskId $taskId -Run @{ stdout = ''; stderr = ''; timedOut = $false; cancelled = $false; exitCode = -1 } -WtInfo $wtInfo -ErrorMessage $_.Exception.Message))
                }
            }
            if ($active.Count -eq 0) { break }
            Start-Sleep -Milliseconds 400
            for ($i = $active.Count - 1; $i -ge 0; $i--) {
                $item = $active[$i]
                $proc = $item.ctx.proc
                $deadlineHit = [DateTimeOffset]::Now -gt $item.ctx.deadline
                $cancelFlag = Join-Path $script:RegistryDir "$($item.spec.task_id).cancel"
                $cancelHit = Test-Path $cancelFlag
                if ($proc.HasExited -or $deadlineHit -or $cancelHit) {
                    if (-not $proc.HasExited) {
                        try { $proc.Kill($true) } catch { }
                    }
                    try { $proc.WaitForExit() } catch { }
                    $run = @{
                        stdout    = (Get-SafeTaskText $item.ctx.outTask '<stdout-unclosed>')
                        stderr    = (Get-SafeTaskText $item.ctx.errTask '<stderr-unclosed>')
                        timedOut  = [bool]$deadlineHit
                        cancelled = [bool]$cancelHit
                        exitCode  = $proc.ExitCode
                    }
                    $results.Add((Complete-CcTask -Spec $item.spec -TaskId $item.spec.task_id -Run $run -WtInfo $item.wt -ErrorMessage $null))
                    $active.RemoveAt($i)
                }
            }
        }

        $summary = [ordered]@{
            cc_delegate = '1.0'
            total       = $results.Count
            ok          = @($results | Where-Object { $_['status'] -eq 'ok' }).Count
            failed      = @($results | Where-Object { $_['status'] -notin @('ok') }).Count
            results     = $results
        }
        $json = $summary | ConvertTo-Json -Depth 8
        if ($OutFile) { Write-Utf8File $OutFile $json }
        [Console]::Out.WriteLine($json)
        if ($summary.failed -gt 0) { exit 22 } else { exit 0 }
    }

    'agents' {
        $catalogCwd = if ($Cwd) { $Cwd } else { (Get-Location).Path }
        $catalog = Get-CcAgentCatalog -Cwd $catalogCwd
        $json = $catalog | ConvertTo-Json -Depth 8
        if ($OutFile) { Write-Utf8File $OutFile $json }
        [Console]::Out.WriteLine($json)
        exit 0
    }

    'status' {
        $items = @()
        foreach ($f in Get-ChildItem $script:RegistryDir -Filter '*.json' -ErrorAction SilentlyContinue) {
            try { $items += (Read-Utf8File $f.FullName | ConvertFrom-Json -AsHashtable) } catch { }
        }
        $list = $items | Sort-Object { $_['started_at'] } | ForEach-Object {
            $alive = $false
            if ($_.ContainsKey('pid') -and $_['pid']) {
                try { $alive = -not (Get-Process -Id $_['pid'] -ErrorAction Stop).HasExited } catch { $alive = $false }
            }
            [ordered]@{
                task_id    = $_['task_id']
                status     = $_['status']
                pid        = $_['pid']
                alive      = $alive
                session_id = $_['session_id']
                mode       = $_['mode']
                started_at = $_['started_at']
                agent      = $_['agent']
            }
        }
        $json = @($list) | ConvertTo-Json -Depth 4
        [Console]::Out.WriteLine($json)
        exit 0
    }

    'cancel' {
        if (-not $TaskId) { throw 'cancel 需要 -TaskId <task_id>' }
        $regPath = Join-Path $script:RegistryDir "$TaskId.json"
        if (-not (Test-Path $regPath)) { throw "未找到任务: $TaskId" }
        $reg = Read-Utf8File $regPath | ConvertFrom-Json -AsHashtable
        # 置取消标记:执行侧轮询到标记后杀进程树并记 cancelled
        Write-Utf8File (Join-Path $script:RegistryDir "$TaskId.cancel") 'cancel'
        $killed = $false
        if ($reg.ContainsKey('pid') -and $reg['pid']) {
            try {
                $p = Get-Process -Id $reg['pid'] -ErrorAction Stop
                $p.Kill($true)
                $killed = $true
            } catch { }
        }
        $resp = [ordered]@{
            task_id     = $TaskId
            previous    = $reg['status']
            status      = 'cancelled'
            killed      = $killed
            session_id  = $reg['session_id']
            note        = '会话未丢失:后续可用 resume -Resume <session_id> 继续'
        }
        [Console]::Out.WriteLine(($resp | ConvertTo-Json -Depth 4))
        exit 0
    }

    'worktree' {
        switch ($WtAction) {
            'create' {
                if (-not $Cwd) { $Cwd = (Get-Location).Path }
                $info = New-CcWorktree -RepoCwd $Cwd -WtName $Name -WtBranch $Branch
                [Console]::Out.WriteLine(($info | ConvertTo-Json -Depth 4))
            }
            'remove' {
                if (-not $Cwd) { $Cwd = (Get-Location).Path }
                if (-not $Name) { throw 'worktree remove 需要 -Name <名称>' }
                $info = Remove-CcWorktree -RepoCwd $Cwd -WtName $Name -Force ([bool]$WtForce) -DelBranch ([bool]$DeleteBranch)
                [Console]::Out.WriteLine(($info | ConvertTo-Json -Depth 4))
            }
            'list' {
                if (-not $Cwd) { $Cwd = (Get-Location).Path }
                $out = & git -C $Cwd worktree list --porcelain 2>$null
                [Console]::Out.WriteLine(($out -join "`n"))
            }
        }
        exit 0
    }
}
