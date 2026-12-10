#Requires -Version 7.0
<#
.SYNOPSIS
  cc-delegate mock 测试套件（纯假 CLI，不打真实 API）。
.DESCRIPTION
  通过 CC_DELEGATE_CLAUDE_EXE 注入 fake-claude.exe：假 CLI 把启动参数逐行写入同目录 args.txt，
  并输出固定 result JSON。默认源路径为任务书指定的假 CLI；运行时将该 exe 复制一份到本套件的
  临时私有目录后使用，使 args.txt 只属于本次运行，避免多个任务共用同目录 args.txt 时互相覆盖。
  本脚本不修改被测脚本、不写真实 ~/.claude：
  每个用例的子进程 USERPROFILE / HOME 指向临时目录，-StateDir 指向临时状态目录，
  fixture 角色从 tests/fixtures 复制到临时项目后使用，临时目录默认在结束时清理（-KeepWorkDir 可保留）。

  输出逐条 [PASS]/[FAIL]/[SKIP] 与汇总；退出码 0 = 无 FAIL，1 = 有 FAIL 或环境缺失。
  SKIP 专用于假 CLI 能力不足的路径（如超时：假 CLI 不支持睡眠环境变量），不计为 PASS。
.EXAMPLE
  pwsh -NoProfile -ExecutionPolicy Bypass -File tests/run-tests.ps1
.EXAMPLE
  pwsh -NoProfile -ExecutionPolicy Bypass -File tests/run-tests.ps1 -KeepWorkDir
#>
[CmdletBinding()]
param(
    [switch]$KeepWorkDir,
    [string]$FakeExePath = ''
)

$ErrorActionPreference = 'Continue'
try { $PSNativeCommandUseErrorActionPreference = $false } catch { }
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
Remove-Item Env:CC_DELEGATE_ACTIVE -ErrorAction SilentlyContinue

$script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:CcScript = Join-Path $script:RepoRoot 'scripts\cc-delegate.ps1'
$script:FixturesRoot = Join-Path $PSScriptRoot 'fixtures'
$pwshCandidate = Join-Path $PSHOME 'pwsh.exe'
if (Test-Path $pwshCandidate) { $script:PwshExe = $pwshCandidate }
else {
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -First 1
    $script:PwshExe = if ($cmd) { $cmd.Source } else { $null }
}

$script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('cc-delegate-tests-' + [System.Guid]::NewGuid().ToString('N').Substring(0, 8))
$script:TempHome = Join-Path $script:TempRoot 'home'
$script:TempState = Join-Path $script:TempRoot 'state'
foreach ($d in @($script:TempRoot, $script:TempHome, $script:TempState)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}

# 假 CLI:默认从 tests/fake/FakeClaude.cs 现场编译(自包含);可用 -FakeExePath 覆盖
$script:FakeSourcePath = [System.IO.Path]::Combine($PSScriptRoot, 'fake', 'FakeClaude.cs')
if (-not $FakeExePath) {
    if (-not (Test-Path -LiteralPath $script:FakeSourcePath)) { throw "未找到假 CLI 源码: $script:FakeSourcePath(可用 -FakeExePath 覆盖)" }
    $buildDir = Join-Path $script:TempRoot 'build'
    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
    $compiled = Join-Path $buildDir 'fake-claude.exe'
    $csc = @(
        'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe',
        'C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $csc) { $cscCmd = Get-Command csc.exe -ErrorAction SilentlyContinue | Select-Object -First 1; if ($cscCmd) { $csc = $cscCmd.Source } }
    if (-not $csc) { throw '未找到 csc.exe,无法编译假 CLI;请用 -FakeExePath 指定现成 exe' }
    & $csc -nologo "-out:$compiled" $script:FakeSourcePath | Out-Null
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $compiled)) { throw "假 CLI 编译失败: $script:FakeSourcePath" }
    $FakeExePath = $compiled
}
$script:FakeExe = $FakeExePath
$script:FakeDir = Split-Path -Parent $FakeExePath
$script:FakeArgsFile = Join-Path $script:FakeDir 'args.txt'
$script:FakeExeEffective = $FakeExePath

# 将假 CLI 复制到临时私有目录：args.txt 写在 exe 同目录，私有副本避免共用目录的并发覆盖
if (Test-Path -LiteralPath $script:FakeExe) {
    $privateFakeDir = Join-Path $script:TempRoot 'fake'
    New-Item -ItemType Directory -Path $privateFakeDir -Force | Out-Null
    Copy-Item -LiteralPath $script:FakeExe -Destination (Join-Path $privateFakeDir 'fake-claude.exe') -Force
    $script:FakeExeEffective = Join-Path $privateFakeDir 'fake-claude.exe'
    $script:FakeArgsFile = Join-Path $privateFakeDir 'args.txt'
}

$script:Results = [System.Collections.Generic.List[object]]::new()

function Add-Result {
    param([string]$Name, [ValidateSet('PASS', 'FAIL', 'SKIP')][string]$Status, [string]$Detail = '')
    $clean = ($Detail -replace "`r|`n", ' ').Trim()
    if ($clean.Length -gt 320) { $clean = $clean.Substring(0, 320) }
    $script:Results.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $clean })
    if ($clean) { Write-Output "[$Status] $Name - $clean" } else { Write-Output "[$Status] $Name" }
}

function Invoke-TestCase {
    param([string]$Name, [scriptblock]$Body)
    try {
        $detail = & $Body
        Add-Result -Name $Name -Status 'PASS' -Detail ([string]$detail)
    } catch {
        Add-Result -Name $Name -Status 'FAIL' -Detail $_.Exception.Message
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Reset-FakeArgs {
    Remove-Item -LiteralPath $script:FakeArgsFile -Force -ErrorAction SilentlyContinue
}

function Get-FakeArgsText {
    if (Test-Path -LiteralPath $script:FakeArgsFile) {
        try { return [System.IO.File]::ReadAllText($script:FakeArgsFile, $script:Utf8NoBom) } catch { return $null }
    }
    return $null
}

function Get-ArgLines {
    param([AllowNull()][string]$Text)
    if (-not $Text) { return @() }
    return @($Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Test-ArgHasAgent {
    param([string[]]$Lines, [string]$Name)
    for ($i = 0; $i -lt $Lines.Count - 1; $i++) {
        if ($Lines[$i] -eq '--agent' -and $Lines[$i + 1] -eq $Name) { return $true }
    }
    return $false
}

function Get-ArgSection {
    param([string[]]$Lines, [string]$Flag)
    $idx = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -eq $Flag) { $idx = $i; break } }
    if ($idx -lt 0) { return @() }
    $out = @()
    for ($j = $idx + 1; $j -lt $Lines.Count; $j++) {
        if ($Lines[$j].StartsWith('--')) { break }
        $out += $Lines[$j]
    }
    return @($out)
}

function ConvertTo-ParsedJson {
    param([AllowNull()][string]$Text)
    if (-not $Text -or -not $Text.Trim()) { return $null }
    try { return ($Text | ConvertFrom-Json -AsHashtable -ErrorAction Stop) } catch { }
    $t = $Text.Trim()
    $first = $t.IndexOf('{'); $last = $t.LastIndexOf('}')
    if ($first -ge 0 -and $last -gt $first) {
        try { return ($t.Substring($first, $last - $first + 1) | ConvertFrom-Json -AsHashtable -ErrorAction Stop) } catch { }
    }
    $firstA = $t.IndexOf('['); $lastA = $t.LastIndexOf(']')
    if ($firstA -ge 0 -and $lastA -gt $firstA) {
        try { return ($t.Substring($firstA, $lastA - $firstA + 1) | ConvertFrom-Json -AsHashtable -ErrorAction Stop) } catch { }
    }
    return $null
}

function Test-PropCi {
    param($Obj, [string[]]$Names)
    if ($null -eq $Obj) { return $false }
    if ($Obj -is [System.Collections.IDictionary]) {
        foreach ($k in @($Obj.Keys)) { foreach ($n in $Names) { if ([string]$k -eq $n) { return $true } } }
        return $false
    }
    foreach ($n in $Names) { if ($Obj.PSObject.Properties[$n]) { return $true } }
    return $false
}

function Get-PropCi {
    param($Obj, [string[]]$Names)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        foreach ($k in @($Obj.Keys)) { foreach ($n in $Names) { if ([string]$k -eq $n) { return $Obj[$k] } } }
        return $null
    }
    foreach ($n in $Names) { $p = $Obj.PSObject.Properties[$n]; if ($p) { return $p.Value } }
    return $null
}

function Get-ArrayItems {
    param($Val)
    if ($null -eq $Val) { return @() }
    if ($Val -is [string]) { return @($Val) }
    if ($Val -is [System.Collections.IDictionary]) { return @($Val) }
    if ($Val -is [System.Collections.IEnumerable]) { return @($Val) }
    return @($Val)
}

function Get-Stringify {
    param($Val)
    if ($null -eq $Val) { return '' }
    try { return ($Val | ConvertTo-Json -Depth 8 -Compress) } catch { return [string]$Val }
}

function Invoke-CcDelegate {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [string]$UserProfileDir,
        [string]$WorkingDirectory,
        [switch]$CollectArgSnapshots
    )
    if (-not $script:PwshExe) { throw '未找到 pwsh.exe' }
    if (-not (Test-Path -LiteralPath $script:CcScript)) { throw "未找到被测脚本: $($script:CcScript)" }
    if (-not (Test-Path -LiteralPath $script:FakeExeEffective)) { throw "未找到假 CLI: $($script:FakeExe)（有效路径 $($script:FakeExeEffective)）" }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:PwshExe
    foreach ($a in @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:CcScript)) {
        [void]$psi.ArgumentList.Add([string]$a)
    }
    foreach ($a in $Arguments) { [void]$psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardInputEncoding = $script:Utf8NoBom
    $psi.StandardOutputEncoding = $script:Utf8NoBom
    $psi.StandardErrorEncoding = $script:Utf8NoBom
    $homeDir = if ($UserProfileDir) { $UserProfileDir } else { $script:TempHome }
    $psi.Environment['CC_DELEGATE_CLAUDE_EXE'] = $script:FakeExeEffective
    $psi.Environment['USERPROFILE'] = $homeDir
    $psi.Environment['HOME'] = $homeDir
    try { [void]$psi.Environment.Remove('CC_DELEGATE_ACTIVE') } catch { }
    $wd = if ($WorkingDirectory) { $WorkingDirectory } else { $script:TempRoot }
    if (Test-Path -LiteralPath $wd) { $psi.WorkingDirectory = $wd }

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    [void]$proc.Start()
    try { $proc.StandardInput.Close() } catch { }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    $snapshots = [System.Collections.Generic.List[string]]::new()
    if ($CollectArgSnapshots) {
        while (-not $proc.HasExited) {
            $txt = Get-FakeArgsText
            if ($txt -and -not $snapshots.Contains($txt)) { $snapshots.Add($txt) }
            Start-Sleep -Milliseconds 10
        }
        $finalTxt = Get-FakeArgsText
        if ($finalTxt -and -not $snapshots.Contains($finalTxt)) { $snapshots.Add($finalTxt) }
    }

    try { $proc.WaitForExit() } catch { }
    $stdout = ''
    $stderr = ''
    try { if ($outTask.Wait(5000)) { $stdout = $outTask.Result } } catch { }
    try { if ($errTask.Wait(5000)) { $stderr = $errTask.Result } } catch { }
    $exitCode = $proc.ExitCode
    try { $proc.Dispose() } catch { }

    return [pscustomobject]@{
        ExitCode  = $exitCode
        Stdout    = $stdout
        Stderr    = $stderr
        ArgsText  = (Get-FakeArgsText)
        Snapshots = @($snapshots.ToArray())
    }
}

function New-TestProject {
    param(
        [string]$Name,
        [string[]]$ProjectAgents = @(),
        [string[]]$UserAgents = @(),
        [switch]$AllProjectAgents
    )
    $proj = Join-Path $script:TempRoot "proj-$Name"
    $projAgentsDir = Join-Path $proj '.claude\agents'
    New-Item -ItemType Directory -Path $projAgentsDir -Force | Out-Null
    $homeDir = Join-Path $script:TempRoot "home-$Name"
    $homeAgentsDir = Join-Path $homeDir '.claude\agents'
    New-Item -ItemType Directory -Path $homeAgentsDir -Force | Out-Null

    $projFixtureDir = Join-Path $script:FixturesRoot 'project-agents'
    if ($AllProjectAgents) {
        Get-ChildItem -LiteralPath $projFixtureDir -File | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $projAgentsDir $_.Name) -Force
        }
    } else {
        foreach ($f in $ProjectAgents) {
            Copy-Item -LiteralPath (Join-Path $projFixtureDir $f) -Destination (Join-Path $projAgentsDir $f) -Force
        }
    }
    $userFixtureDir = Join-Path $script:FixturesRoot 'user-agents'
    foreach ($f in $UserAgents) {
        Copy-Item -LiteralPath (Join-Path $userFixtureDir $f) -Destination (Join-Path $homeAgentsDir $f) -Force
    }
    return [pscustomobject]@{ Project = $proj; UserProfile = $homeDir }
}

function New-RunArguments {
    param(
        [string]$Project,
        [string]$PromptFile,
        [string]$Mode = 'review',
        [AllowNull()][string]$Agent,
        [switch]$AllowUnsafeAgent,
        [int]$TimeoutSec = 30
    )
    $a = [System.Collections.Generic.List[string]]::new()
    foreach ($x in @('run', '-Mode', $Mode, '-PromptFile', $PromptFile, '-Cwd', $Project, '-TimeoutSec', [string]$TimeoutSec, '-StateDir', $script:TempState)) { $a.Add([string]$x) }
    if ($Agent) { $a.Add('-Agent'); $a.Add($Agent) }
    if ($AllowUnsafeAgent) { $a.Add('-AllowUnsafeAgent') }
    return [string[]]$a.ToArray()
}

function Assert-RunOk {
    param($Result, $Parsed)
    Assert-True ($null -ne $Parsed) "stdout 不是合法 JSON。exit=$($Result.ExitCode) stderr=$($Result.Stderr)"
    $status = [string](Get-PropCi $Parsed @('status'))
    Assert-True ($status -eq 'ok') "期望 status=ok，实际 status=$status exit=$($Result.ExitCode) error=$(Get-PropCi $Parsed @('error'))"
}

$exitCode = 1
try {
    if (-not (Test-Path -LiteralPath $script:CcScript)) {
        Add-Result -Name '环境-被测脚本存在' -Status 'FAIL' -Detail "未找到 $($script:CcScript)"
    }
    if (-not (Test-Path -LiteralPath $script:FakeExe)) {
        Add-Result -Name '环境-假CLI存在' -Status 'FAIL' -Detail "未找到假 CLI $($script:FakeExe)（可用 -FakeExePath 覆盖）"
    }

    # 共享的临时项目与 prompt（均在临时目录，fixture 运行时复制）
    $plainProject = Join-Path $script:TempRoot 'proj-plain'
    New-Item -ItemType Directory -Path $plainProject -Force | Out-Null
    $probeInfo = New-TestProject -Name 'probe' -ProjectAgents @('probe.md', 'dangerous.md')
    $promptFile = Join-Path $script:TempRoot 'prompt.md'
    Write-Utf8 $promptFile "mock 任务：只读检查。"

    Invoke-TestCase -Name 'doctor 返回合法 JSON' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments @('doctor', '-StateDir', $script:TempState) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "doctor stdout 不是合法 JSON。exit=$($r.ExitCode) stdout=$($r.Stdout) stderr=$($r.Stderr)"
        Assert-True (Test-PropCi $parsed @('ok')) "doctor JSON 缺少 ok 字段: $(Get-Stringify $parsed)"
        $ok = Get-PropCi $parsed @('ok')
        Assert-True ([bool]$ok) "doctor ok 应为 true（假 CLI 就绪），实际: $(Get-Stringify $ok) version=$(Get-Stringify (Get-PropCi $parsed @('version')))"
        return "ok=true"
    }

    Invoke-TestCase -Name 'run 无 -Agent 时 args 不含 --agent' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent $null) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $lines = Get-ArgLines $r.ArgsText
        Assert-True ($lines.Count -gt 0) '假 CLI 未被启动（args.txt 为空）'
        Assert-True (-not ($lines -contains '--agent')) "无 -Agent 时 args.txt 不应出现 --agent，实际 args: $($lines -join ' | ')"
        return 'status=ok 且无 --agent'
    }

    Invoke-TestCase -Name 'run -Agent probe 时 args 含 --agent probe' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $probeInfo.Project -PromptFile $promptFile -Agent 'probe') -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $lines = Get-ArgLines $r.ArgsText
        Assert-True (Test-ArgHasAgent $lines 'probe') "args.txt 应出现相邻的 --agent / probe，实际: $($lines -join ' | ')"
        return 'status=ok 且 --agent probe 相邻出现'
    }

    Invoke-TestCase -Name 'run -Agent 未知角色 config_error 且不启动假CLI' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $probeInfo.Project -PromptFile $promptFile -Agent 'no-such-role-xyz') -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "期望 config_error JSON，stdout 非法。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $status = [string](Get-PropCi $parsed @('status'))
        Assert-True ($status -eq 'config_error') "期望 status=config_error，实际 $status error=$(Get-PropCi $parsed @('error'))"
        Assert-True ($null -eq (Get-FakeArgsText)) '未知角色时不应启动假 CLI（args.txt 应不存在）'
        Assert-True ($r.ExitCode -eq 23) "期望退出码 23，实际 $($r.ExitCode)"
        return 'config_error 且假 CLI 未启动'
    }

    Invoke-TestCase -Name 'run -Agent 非法名称 ../evil config_error' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent '../evil') -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "期望 config_error JSON，stdout 非法。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $status = [string](Get-PropCi $parsed @('status'))
        Assert-True ($status -eq 'config_error') "期望 status=config_error，实际 $status error=$(Get-PropCi $parsed @('error'))"
        Assert-True ($null -eq (Get-FakeArgsText)) '非法名称时不应启动假 CLI'
        return 'config_error 且假 CLI 未启动'
    }

    Invoke-TestCase -Name 'run -Agent 非法名称（含空格） config_error' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent 'bad name') -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "期望 config_error JSON，stdout 非法。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $status = [string](Get-PropCi $parsed @('status'))
        Assert-True ($status -eq 'config_error') "期望 status=config_error，实际 $status error=$(Get-PropCi $parsed @('error'))"
        Assert-True ($null -eq (Get-FakeArgsText)) '含空格名称时不应启动假 CLI'
        return 'config_error 且假 CLI 未启动'
    }

    Invoke-TestCase -Name 'run 危险角色默认拒绝（bypassPermissions）' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $probeInfo.Project -PromptFile $promptFile -Agent 'dangerous') -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "期望 config_error JSON，stdout 非法。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $status = [string](Get-PropCi $parsed @('status'))
        Assert-True ($status -eq 'config_error') "期望 status=config_error，实际 $status error=$(Get-PropCi $parsed @('error'))"
        Assert-True ($null -eq (Get-FakeArgsText)) '危险角色默认拒绝时不应启动假 CLI'
        return '默认拒绝且假 CLI 未启动'
    }

    Invoke-TestCase -Name 'run 危险角色加 -AllowUnsafeAgent 放行' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $probeInfo.Project -PromptFile $promptFile -Agent 'dangerous' -AllowUnsafeAgent) -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $lines = Get-ArgLines $r.ArgsText
        Assert-True (Test-ArgHasAgent $lines 'dangerous') "放行后 args 应含 --agent dangerous，实际: $($lines -join ' | ')"
        return 'status=ok 且 --agent dangerous'
    }

    Invoke-TestCase -Name 'batch 混合 agent/无agent 两条ok且各自args正确' -Body {
        $tasksFile = Join-Path $script:TempRoot 'batch-mixed.json'
        $outFile = Join-Path $script:TempRoot 'batch-mixed-out.json'
        $cfg = @{
            max_parallel = 1
            tasks = @(
                @{ id = 'batch-with-agent'; mode = 'review'; agent = 'probe'; prompt_file = $promptFile; cwd = $probeInfo.Project; timeout_sec = 30 },
                @{ id = 'batch-no-agent'; mode = 'review'; prompt_file = $promptFile; cwd = $probeInfo.Project; timeout_sec = 30 }
            )
        }
        Write-Utf8 $tasksFile ($cfg | ConvertTo-Json -Depth 6)
        Reset-FakeArgs
        # 单 args.txt 会被后写覆盖；max_parallel=1 时轮询快照收集每条任务启动瞬间的完整 args
        $r = Invoke-CcDelegate -Arguments @('batch', '-TasksFile', $tasksFile, '-OutFile', $outFile, '-StateDir', $script:TempState) -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project -CollectArgSnapshots
        $parsed = ConvertTo-ParsedJson $r.Stdout
        if ($null -eq $parsed -and (Test-Path $outFile)) { $parsed = ConvertTo-ParsedJson ([System.IO.File]::ReadAllText($outFile, $script:Utf8NoBom)) }
        Assert-True ($null -ne $parsed) "batch stdout 非法 JSON。exit=$($r.ExitCode) stderr=$($r.Stderr) stdout=$($r.Stdout)"
        $results = Get-ArrayItems (Get-PropCi $parsed @('results'))
        Assert-True ($results.Count -eq 2) "期望 2 条结果，实际 $($results.Count): $(Get-Stringify $results)"
        foreach ($expectId in @('batch-with-agent', 'batch-no-agent')) {
            $one = @($results | Where-Object { [string](Get-PropCi $_ @('task_id')) -eq $expectId })
            Assert-True ($one.Count -eq 1) "未找到任务 $expectId 的结果"
            $st = [string](Get-PropCi $one[0] @('status'))
            Assert-True ($st -eq 'ok') "任务 $expectId 期望 ok，实际 $st error=$(Get-PropCi $one[0] @('error'))"
        }
        $valid = @()
        foreach ($snap in $r.Snapshots) {
            $ls = Get-ArgLines $snap
            # 完整快照须同时含启动段与 review 模式禁用段尾，避免截断读到的半截 args 冒充无-agent 快照
            if (($ls -contains '-p') -and ($ls -contains 'NotebookEdit')) { $valid += $snap }
        }
        $withAgent = @($valid | Where-Object { Test-ArgHasAgent (Get-ArgLines $_) 'probe' })
        $withoutAgent = @($valid | Where-Object { -not ((Get-ArgLines $_) -contains '--agent') })
        Assert-True ($withAgent.Count -ge 1) "快照中未捕获带 --agent probe 的完整 args（快照数=$($r.Snapshots.Count)，有效=$($valid.Count)）"
        Assert-True ($withoutAgent.Count -ge 1) "快照中未捕获不带 --agent 的完整 args（快照数=$($r.Snapshots.Count)，有效=$($valid.Count)）"
        return "两条 ok；快照捕获 with-agent=$($withAgent.Count)、without-agent=$($withoutAgent.Count)"
    }

    Invoke-TestCase -Name 'batch max_parallel=17 config_error 且不启动假CLI' -Body {
        $tasksFile = Join-Path $script:TempRoot 'batch-max17.json'
        $outFile = Join-Path $script:TempRoot 'batch-max17-out.json'
        $cfg = @{ max_parallel = 17; tasks = @( @{ id = 'only-task'; mode = 'review'; prompt_file = $promptFile; cwd = $plainProject; timeout_sec = 30 } ) }
        Write-Utf8 $tasksFile ($cfg | ConvertTo-Json -Depth 6)
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments @('batch', '-TasksFile', $tasksFile, '-OutFile', $outFile, '-StateDir', $script:TempState) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $combined = "$($r.Stdout)`n$($r.Stderr)"
        $parsed = ConvertTo-ParsedJson $r.Stdout
        if ($null -eq $parsed -and (Test-Path $outFile)) { $parsed = ConvertTo-ParsedJson ([System.IO.File]::ReadAllText($outFile, $script:Utf8NoBom)) }
        $hasSignal = ($combined -match 'config_error') -or ($r.ExitCode -eq 23)
        Assert-True $hasSignal "max_parallel=17 应返回 config_error 信号（exit=23 或输出含 config_error）。exit=$($r.ExitCode) stdout=$($r.Stdout) stderr=$($r.Stderr)"
        Assert-True ($null -eq (Get-FakeArgsText)) 'max_parallel=17 时不应启动假 CLI（args.txt 应不存在）'
        if ($null -ne $parsed) {
            $res = Get-ArrayItems (Get-PropCi $parsed @('results'))
            $allOk = ($res.Count -gt 0) -and (@($res | Where-Object { [string](Get-PropCi $_ @('status')) -ne 'ok' }).Count -eq 0)
            Assert-True (-not $allOk) 'max_parallel=17 不应产生全部 ok 的结果'
        }
        return "config_error 信号成立 exit=$($r.ExitCode) 且假 CLI 未启动"
    }

    Invoke-TestCase -Name 'batch 重复 worktree 名冲突任务 config_error' -Body {
        $repo = Join-Path $script:TempRoot 'duprepo'
        New-Item -ItemType Directory -Path $repo -Force | Out-Null
        & git init -q $repo
        Assert-True ($LASTEXITCODE -eq 0) "git init 失败 exit=$LASTEXITCODE"
        Write-Utf8 (Join-Path $repo 'hello.txt') "hello`n"
        & git -C $repo add .
        & git -C $repo -c user.name=cc-test -c user.email=cc-test@example.invalid commit -q -m init
        Assert-True ($LASTEXITCODE -eq 0) "git commit 初始化失败 exit=$LASTEXITCODE"

        $tasksFile = Join-Path $script:TempRoot 'batch-dupwt.json'
        $outFile = Join-Path $script:TempRoot 'batch-dupwt-out.json'
        $cfg = @{
            max_parallel = 2
            tasks = @(
                @{ id = 'dup-wt-a'; mode = 'modify'; prompt_file = $promptFile; cwd = $repo; worktree = 'dup-wt'; timeout_sec = 30 },
                @{ id = 'dup-wt-b'; mode = 'modify'; prompt_file = $promptFile; cwd = $repo; worktree = 'dup-wt'; timeout_sec = 30 }
            )
        }
        Write-Utf8 $tasksFile ($cfg | ConvertTo-Json -Depth 6)
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments @('batch', '-TasksFile', $tasksFile, '-OutFile', $outFile, '-StateDir', $script:TempState) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        if ($null -eq $parsed -and (Test-Path $outFile)) { $parsed = ConvertTo-ParsedJson ([System.IO.File]::ReadAllText($outFile, $script:Utf8NoBom)) }
        Assert-True ($null -ne $parsed) "batch stdout 非法 JSON。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $results = Get-ArrayItems (Get-PropCi $parsed @('results'))
        Assert-True ($results.Count -eq 2) "期望 2 条结果，实际 $($results.Count)"
        $statuses = @($results | ForEach-Object { [string](Get-PropCi $_ @('status')) })
        $configCount = @($statuses | Where-Object { $_ -eq 'config_error' }).Count
        $allOk = (@($statuses | Where-Object { $_ -ne 'ok' }).Count -eq 0)
        Assert-True (-not $allOk) "重复 worktree 不应两条都 ok，实际 statuses=$($statuses -join ',')"
        Assert-True ($configCount -ge 1) "重复 worktree 名时至少一条冲突任务应 config_error，实际 statuses=$($statuses -join ',')"
        return "statuses=$($statuses -join ',')"
    }

    Invoke-TestCase -Name 'batch 16 路 mock 全量完成' -Body {
        $promptSlash = $promptFile -replace '\\', '/'
        $projSlash = $plainProject -replace '\\', '/'
        $expectIds = @(1..16 | ForEach-Object { 'batch16-{0:D2}' -f $_ })
        $tasks = @($expectIds | ForEach-Object { @{ id = $_; mode = 'review'; prompt_file = $promptSlash; cwd = $projSlash; timeout_sec = 30 } })
        $tasksFile = Join-Path $script:TempRoot 'batch-16.json'
        $outFile = Join-Path $script:TempRoot 'batch-16-out.json'
        $cfg = @{ max_parallel = 16; tasks = $tasks }
        Write-Utf8 $tasksFile ($cfg | ConvertTo-Json -Depth 6)
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments @('batch', '-TasksFile', $tasksFile, '-OutFile', $outFile, '-StateDir', $script:TempState) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        if ($null -eq $parsed -and (Test-Path $outFile)) { $parsed = ConvertTo-ParsedJson ([System.IO.File]::ReadAllText($outFile, $script:Utf8NoBom)) }
        Assert-True ($null -ne $parsed) "batch stdout 非法 JSON。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $results = Get-ArrayItems (Get-PropCi $parsed @('results'))
        Assert-True ($results.Count -eq 16) "期望 16 条结果，实际 $($results.Count): $(Get-Stringify $results)"
        $actualIds = @($results | ForEach-Object { [string](Get-PropCi $_ @('task_id')) })
        Assert-True (@($actualIds | Sort-Object -Unique).Count -eq 16) "task_id 应无重复（唯一数=$(@($actualIds | Sort-Object -Unique).Count)），实际: $($actualIds -join ',')"
        foreach ($expectId in $expectIds) {
            Assert-True ($actualIds -contains $expectId) "结果缺少任务 $expectId，实际 ids: $($actualIds -join ',')"
        }
        Assert-True (@($actualIds | Where-Object { $expectIds -notcontains $_ }).Count -eq 0) "结果含未知 task_id，实际: $($actualIds -join ',')"
        $nonOk = @($results | Where-Object { [string](Get-PropCi $_ @('status')) -ne 'ok' })
        Assert-True ($nonOk.Count -eq 0) "期望 16 条全部 ok，非 ok 条目: $(Get-Stringify $nonOk)"
        return '16/16 ok，task_id 齐全一一对应且无重复'
    }

    Invoke-TestCase -Name 'batch 动态补位(20 任务/16 并发)' -Body {
        $promptSlash = $promptFile -replace '\\', '/'
        $projSlash = $plainProject -replace '\\', '/'
        $expectIds = @(1..20 | ForEach-Object { 'batch20-{0:D2}' -f $_ })
        $tasks = @($expectIds | ForEach-Object { @{ id = $_; mode = 'review'; prompt_file = $promptSlash; cwd = $projSlash; timeout_sec = 30 } })
        $tasksFile = Join-Path $script:TempRoot 'batch-20.json'
        $outFile = Join-Path $script:TempRoot 'batch-20-out.json'
        $cfg = @{ max_parallel = 16; tasks = $tasks }
        Write-Utf8 $tasksFile ($cfg | ConvertTo-Json -Depth 6)
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments @('batch', '-TasksFile', $tasksFile, '-OutFile', $outFile, '-StateDir', $script:TempState) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        if ($null -eq $parsed -and (Test-Path $outFile)) { $parsed = ConvertTo-ParsedJson ([System.IO.File]::ReadAllText($outFile, $script:Utf8NoBom)) }
        Assert-True ($null -ne $parsed) "batch stdout 非法 JSON。exit=$($r.ExitCode) stderr=$($r.Stderr)"
        $results = Get-ArrayItems (Get-PropCi $parsed @('results'))
        Assert-True ($results.Count -eq 20) "期望 20 条结果，实际 $($results.Count): $(Get-Stringify $results)"
        $actualIds = @($results | ForEach-Object { [string](Get-PropCi $_ @('task_id')) })
        Assert-True (@($actualIds | Sort-Object -Unique).Count -eq 20) "task_id 应无重复（唯一数=$(@($actualIds | Sort-Object -Unique).Count)），实际: $($actualIds -join ',')"
        foreach ($expectId in $expectIds) {
            Assert-True ($actualIds -contains $expectId) "队列补位后结果缺少任务 $expectId，实际 ids: $($actualIds -join ',')"
        }
        Assert-True (@($actualIds | Where-Object { $expectIds -notcontains $_ }).Count -eq 0) "结果含未知 task_id，实际: $($actualIds -join ',')"
        $nonOk = @($results | Where-Object { [string](Get-PropCi $_ @('status')) -ne 'ok' })
        Assert-True ($nonOk.Count -eq 0) "期望 20 条全部 ok，非 ok 条目: $(Get-Stringify $nonOk)"
        return '20/20 ok，动态补位无丢失、无重复'
    }

    Invoke-TestCase -Name 'agents 含中文/坏frontmatter/重名 输出JSON且warnings/conflicts存在' -Body {
        $info = New-TestProject -Name 'agents-mixed' -AllProjectAgents -UserAgents @('dup.md')
        $r = Invoke-CcDelegate -Arguments @('agents', '-Cwd', $info.Project, '-StateDir', $script:TempState) -UserProfileDir $info.UserProfile -WorkingDirectory $info.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "agents stdout 不是合法 JSON。exit=$($r.ExitCode) stdout=$($r.Stdout) stderr=$($r.Stderr)"
        Assert-True (Test-PropCi $parsed @('agents')) "agents JSON 缺少 agents 字段: $(Get-Stringify $parsed)"
        Assert-True (Test-PropCi $parsed @('warnings')) "agents JSON 缺少 warnings 字段: $(Get-Stringify $parsed)"
        $agentsVal = Get-PropCi $parsed @('agents')
        $warnVal = Get-PropCi $parsed @('warnings')
        Assert-True ((Get-ArrayItems $warnVal).Count -ge 1) "warnings 应非空（坏 frontmatter 等）: $(Get-Stringify $warnVal)"
        # conflicts 两种合法形态任一成立：顶层 conflicts 数组非空，或任一 agents[] 条目的 conflicts 非空（Phase 1 契约形态）
        $hasConflicts = $false
        if (Test-PropCi $parsed @('conflicts')) {
            if ((Get-ArrayItems (Get-PropCi $parsed @('conflicts'))).Count -ge 1) { $hasConflicts = $true }
        }
        foreach ($item in (Get-ArrayItems $agentsVal)) {
            if ((Test-PropCi $item @('conflicts')) -and ((Get-ArrayItems (Get-PropCi $item @('conflicts'))).Count -ge 1)) { $hasConflicts = $true }
        }
        Assert-True $hasConflicts "应存在非空 conflicts 信息（顶层或 agents[].conflicts，dup 重名）: $(Get-Stringify $parsed)"
        $agentsStr = Get-Stringify $agentsVal
        Assert-True ($agentsStr.Contains('probe')) "agents 清单应含 probe: $agentsStr"
        Assert-True ($agentsStr.Contains('中文角色')) "agents 清单应含中文角色: $agentsStr"
        $combinedStr = Get-Stringify $parsed
        Assert-True ($combinedStr.Contains('dup')) "结果应提及 dup 重名: $combinedStr"
        Assert-True (($combinedStr.Contains('bad-frontmatter')) -or ($combinedStr.Contains('bad'))) "结果应提及坏 frontmatter（bad-frontmatter）: $combinedStr"
        return "agents/warnings/conflicts 均存在且非空"
    }

    Invoke-TestCase -Name 'agents 空目录 agents 为空数组' -Body {
        $info = New-TestProject -Name 'agents-empty'
        $emptyHome = Join-Path $script:TempRoot 'home-agents-empty'
        New-Item -ItemType Directory -Path $emptyHome -Force | Out-Null
        $r = Invoke-CcDelegate -Arguments @('agents', '-Cwd', $info.Project, '-StateDir', $script:TempState) -UserProfileDir $emptyHome -WorkingDirectory $info.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-True ($null -ne $parsed) "agents stdout 不是合法 JSON。exit=$($r.ExitCode) stdout=$($r.Stdout) stderr=$($r.Stderr)"
        if ($parsed -is [System.Collections.IEnumerable] -and $parsed -isnot [System.Collections.IDictionary] -and $parsed -isnot [string]) {
            Assert-True ((Get-ArrayItems $parsed).Count -eq 0) "空目录时顶层数组应为空，实际: $(Get-Stringify $parsed)"
            return '顶层空数组'
        }
        Assert-True (Test-PropCi $parsed @('agents')) "agents JSON 缺少 agents 字段: $(Get-Stringify $parsed)"
        $agentsVal = Get-PropCi $parsed @('agents')
        Assert-True ((Get-ArrayItems $agentsVal).Count -eq 0) "空目录时 agents 应为空数组，实际: $(Get-Stringify $agentsVal)"
        return 'agents=[]'
    }

    Invoke-TestCase -Name 'run envelope 审计字段 agent_requested/agent_resolved/effective_policy' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $probeInfo.Project -PromptFile $promptFile -Agent 'probe') -UserProfileDir $probeInfo.UserProfile -WorkingDirectory $probeInfo.Project
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $keys = if ($parsed -is [System.Collections.IDictionary]) { (@($parsed.Keys) -join ',') } else { '(非对象)' }
        Assert-True (Test-PropCi $parsed @('agent_requested')) "envelope 缺少 agent_requested。现有字段: $keys"
        Assert-True (Test-PropCi $parsed @('agent_resolved')) "envelope 缺少 agent_resolved。现有字段: $keys"
        Assert-True (Test-PropCi $parsed @('effective_policy')) "envelope 缺少 effective_policy。现有字段: $keys"
        $req = [string](Get-PropCi $parsed @('agent_requested'))
        Assert-True ($req -eq 'probe') "agent_requested 应为 probe，实际: $(Get-Stringify (Get-PropCi $parsed @('agent_requested')))"
        $resolvedStr = Get-Stringify (Get-PropCi $parsed @('agent_resolved'))
        Assert-True ($resolvedStr.Contains('probe')) "agent_resolved 应指向 probe（名称或来源对象），实际: $resolvedStr"
        $policyStr = Get-Stringify (Get-PropCi $parsed @('effective_policy'))
        Assert-True ($policyStr -and $policyStr -ne 'null' -and $policyStr.Length -gt 2) "effective_policy 应非空，实际: $policyStr"
        return "agent_requested=probe，审计字段齐全"
    }

    Invoke-TestCase -Name 'run 嵌套 Agent 默认禁用（disallowedTools 含 Agent/Task）' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent $null) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $lines = Get-ArgLines $r.ArgsText
        $disallowed = Get-ArgSection $lines '--disallowedTools'
        $hit = @($disallowed | Where-Object { $_ -eq 'Agent' -or $_ -eq 'Task' })
        Assert-True ($hit.Count -ge 1) "disallowedTools 应含 Agent（或旧名 Task）以禁用嵌套，实际: $($disallowed -join ' | ')"
        return "disallowedTools 含 $($hit[0])"
    }

    Invoke-TestCase -Name 'run review 模式 PowerShell 未被无限制放行' -Body {
        Reset-FakeArgs
        $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent $null) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
        $parsed = ConvertTo-ParsedJson $r.Stdout
        Assert-RunOk $r $parsed
        $lines = Get-ArgLines $r.ArgsText
        $allowed = Get-ArgSection $lines '--allowedTools'
        Assert-True ($allowed.Count -ge 1) 'review 模式 allowedTools 不应为空（应含只读 git）'
        $forbidden = @('Bash(pwsh:*)', 'Bash(pwsh.exe:*)', 'Bash(powershell:*)', 'Bash(powershell.exe:*)', 'PowerShell(pwsh:*)', 'PowerShell(*)', 'PowerShell', 'Bash', 'Bash(*)')
        $lower = @($allowed | ForEach-Object { $_.ToLowerInvariant() })
        foreach ($f in $forbidden) {
            Assert-True (-not ($lower -contains $f.ToLowerInvariant())) "review 模式不应无限制放行 $f，实际 allowed: $($allowed -join ' | ')"
        }
        Assert-True ($lower -contains 'powershell(git log:*)') "review 模式 PowerShell 工具应有只读 git 白名单 PowerShell(git log:*)，实际 allowed: $($allowed -join ' | ')"
        return "allowedTools 无无限制 PowerShell/Bash 且含 PowerShell(git log:*) 只读白名单，count=$($allowed.Count)"
    }

    # 超时路径：假 CLI 源码不支持环境变量睡眠时跳过，不伪造通过
    $fakeSourcePath = $script:FakeSourcePath
    $fakeSource = ''
    if (Test-Path $fakeSourcePath) { try { $fakeSource = [System.IO.File]::ReadAllText($fakeSourcePath, $script:Utf8NoBom) } catch { } }
    if ($fakeSource -match 'CC_DELEGATE_FAKE_SLEEP_MS') {
        Invoke-TestCase -Name 'run 超时路径（假CLI支持睡眠环境变量）' -Body {
            Reset-FakeArgs
            $prevSleep = $env:CC_DELEGATE_FAKE_SLEEP_MS
            try {
                $env:CC_DELEGATE_FAKE_SLEEP_MS = '30000'
                $r = Invoke-CcDelegate -Arguments (New-RunArguments -Project $plainProject -PromptFile $promptFile -Agent $null -TimeoutSec 2) -UserProfileDir $script:TempHome -WorkingDirectory $script:TempRoot
            } finally {
                $env:CC_DELEGATE_FAKE_SLEEP_MS = $prevSleep
            }
            $parsed = ConvertTo-ParsedJson $r.Stdout
            Assert-True ($null -ne $parsed) "期望 timeout JSON，stdout 非法。exit=$($r.ExitCode)"
            $status = [string](Get-PropCi $parsed @('status'))
            Assert-True ($status -eq 'timeout') "期望 status=timeout，实际 $status"
            return 'status=timeout'
        }
    } else {
        Add-Result -Name 'run 超时路径' -Status 'SKIP' -Detail '假 CLI 不支持通过环境变量挂起/睡眠（FakeClaude.cs 无睡眠逻辑），无法确定性触发超时；跳过，不计 PASS'
    }

    $pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
    $fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
    $skip = @($script:Results | Where-Object { $_.Status -eq 'SKIP' }).Count
    Write-Output "SUMMARY pass=$pass fail=$fail skip=$skip total=$($script:Results.Count)"
    Write-Output "TEMP_ROOT $($script:TempRoot) keep=$([bool]$KeepWorkDir)"
    if ($fail -gt 0) { $exitCode = 1 } else { $exitCode = 0 }
} catch {
    Write-Output "[FAIL] 测试脚本框架异常 - $($_.Exception.Message)"
    $exitCode = 1
} finally {
    if (-not $KeepWorkDir) {
        if (Test-Path -LiteralPath $script:TempRoot) {
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

exit $exitCode
