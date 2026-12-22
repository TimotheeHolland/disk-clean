#Requires -Version 5.1
<#
.SYNOPSIS
    Sandbox regression test suite for disk-clean (Phases 1-3).
    All destructive operations run in isolated subprocesses with USERPROFILE, TEMP,
    TMP, LOCALAPPDATA, and APPDATA redirected to per-test temporary directories.
    NEVER touches real system directories or the real Windows Recycle Bin.
#>
param(
    [ValidateSet("all", "1", "2", "3")]
    [string]$Phase = "all"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot   = Split-Path -Parent $PSScriptRoot
$ScriptPath = Join-Path $RepoRoot "disk-clean.ps1"
$McpServer  = Join-Path $RepoRoot "mcp\server.py"

if (-not (Test-Path -LiteralPath $ScriptPath)) {
    throw "disk-clean.ps1 not found at $ScriptPath"
}

$script:Passed  = 0
$script:Failed  = 0
$script:Skipped = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'"
    }
}

function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Message)
    if ($Text -notmatch $Pattern) {
        throw "Assertion failed ($Message): text did not match /$Pattern/`n--- Output ---`n$Text"
    }
}

function Assert-NotMatch {
    param([string]$Text, [string]$Pattern, [string]$Message)
    if ($Text -match $Pattern) {
        throw "Assertion failed ($Message): text unexpectedly matched /$Pattern/`n--- Output ---`n$Text"
    }
}

function New-Sandbox {
    $id = [guid]::NewGuid().ToString("N").Substring(0, 12)
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("dc-sandbox-" + $id)
    $user = Join-Path $root "user"
    $temp = Join-Path $root "temp"
    $localApp = Join-Path $user "AppData\Local"
    $roamApp  = Join-Path $user "AppData\Roaming"
    $work     = Join-Path $root "workspace"

    foreach ($d in @($root, $user, $temp, $localApp, $roamApp, $work)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
    }

    return [PSCustomObject]@{
        Root         = $root
        UserProfile  = $user
        Temp         = $temp
        LocalAppData = $localApp
        AppData      = $roamApp
        Workspace    = $work
        ConfigDir    = (Join-Path $user ".disk-clean")
        ConfigPath   = (Join-Path $user ".disk-clean\config.json")
        Quarantine   = (Join-Path $user ".disk-clean-quarantine")
        LegacyQuar   = (Join-Path $user ".disk-clean\quarantine")
    }
}

function Remove-Sandbox {
    param($Sandbox)
    if ($Sandbox -and $Sandbox.Root -and (Test-Path -LiteralPath $Sandbox.Root)) {
        try {
            Get-ChildItem -LiteralPath $Sandbox.Root -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                if (($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    if ($_.PSIsContainer) { [System.IO.Directory]::Delete($_.FullName, $false) }
                    else { [System.IO.File]::Delete($_.FullName) }
                }
            }
        } catch {}
        Remove-Item -LiteralPath $Sandbox.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-SandboxConfig {
    param(
        $Sandbox,
        [string[]]$EnabledChannels = @("windows", "pip", "npm", "node-modules", "python-cache"),
        [int]$QuarantineDays = 7,
        [int]$TempKeepHours = 24,
        [int]$StaleNodeModulesDays = 120,
        [bool]$DeleteOrphanNodeModules = $false,
        [bool]$DeleteStaleNodeModules = $true,
        [string[]]$ScanRoots = $null,
        [string[]]$WorkspaceRoots = $null
    )
    if (-not (Test-Path -LiteralPath $Sandbox.ConfigDir)) {
        New-Item -ItemType Directory -Path $Sandbox.ConfigDir -Force | Out-Null
    }
    if (-not $ScanRoots) { $ScanRoots = @($Sandbox.Workspace) }
    $cfg = [ordered]@{
        quarantine_days               = $QuarantineDays
        force_quarantine_system_drive = $true
        temp_keep_hours               = $TempKeepHours
        stale_node_modules_days       = $StaleNodeModulesDays
        delete_orphan_node_modules    = $DeleteOrphanNodeModules
        delete_stale_node_modules     = $DeleteStaleNodeModules
        scan_roots                    = $ScanRoots
        exclude_dirs                  = @(
            "$env:windir",
            "$env:ProgramFiles",
            "${env:ProgramFiles(x86)}",
            "$env:ProgramData",
            (Join-Path $Sandbox.UserProfile "AppData")
        )
        enabled_channels              = $EnabledChannels
    }
    if ($null -ne $WorkspaceRoots) {
        $cfg["workspace_roots"] = $WorkspaceRoots
    }
    $cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Sandbox.ConfigPath -Encoding UTF8
}

function Invoke-SandboxProcess {
    param(
        $Sandbox,
        [string[]]$Arguments,
        [int]$TimeoutMs = 60000,
        [hashtable]$ExtraEnv = @{}
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $escaped = $Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' }
        elseif ($_ -eq "") { '""' }
        else { $_ }
    }
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass " + ($escaped -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $psi.WorkingDirectory = $Sandbox.Root

    $psi.EnvironmentVariables["USERPROFILE"]        = $Sandbox.UserProfile
    $psi.EnvironmentVariables["HOME"]               = $Sandbox.UserProfile
    $psi.EnvironmentVariables["TEMP"]               = $Sandbox.Temp
    $psi.EnvironmentVariables["TMP"]                = $Sandbox.Temp
    $psi.EnvironmentVariables["LOCALAPPDATA"]       = $Sandbox.LocalAppData
    $psi.EnvironmentVariables["APPDATA"]            = $Sandbox.AppData
    $psi.EnvironmentVariables["DISK_CLEAN_SANDBOX"] = "1"
    if ($ExtraEnv) {
        foreach ($ek in $ExtraEnv.Keys) {
            $psi.EnvironmentVariables[$ek] = [string]$ExtraEnv[$ek]
        }
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch {}
        throw "Sandbox subprocess timed out after $TimeoutMs ms"
    }
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        Stdout   = $stdout
        Stderr   = $stderr
        Combined = ($stdout + "`n" + $stderr).Trim()
    }
}

function Invoke-SandboxCli {
    param(
        $Sandbox,
        [string[]]$CliArgs,
        [int]$TimeoutMs = 60000,
        [hashtable]$ExtraEnv = @{}
    )
    $args = @("-File", $ScriptPath) + $CliArgs
    return Invoke-SandboxProcess -Sandbox $Sandbox -Arguments $args -TimeoutMs $TimeoutMs -ExtraEnv $ExtraEnv
}

function Invoke-SandboxCode {
    param(
        $Sandbox,
        [string]$Code,
        [int]$TimeoutMs = 60000,
        [hashtable]$ExtraEnv = @{}
    )
    $wrapped = @"
`$ErrorActionPreference = 'Stop'
`$ScriptPath = '$($ScriptPath -replace "'", "''")'
. `$ScriptPath -Action 'help' | Out-Null
$Code
"@
    $bytes = [System.Text.Encoding]::Unicode.GetBytes($wrapped)
    $b64 = [Convert]::ToBase64String($bytes)
    return Invoke-SandboxProcess -Sandbox $Sandbox -Arguments @("-EncodedCommand", $b64) -TimeoutMs $TimeoutMs -ExtraEnv $ExtraEnv
}

function Get-TreeSnapshot {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    return @(Get-ChildItem -LiteralPath $Path -Recurse -Force | Where-Object {
        # Ignore PowerShell's own non-interactive startup profile cache inside sandbox AppData
        $_.FullName -notmatch '\\AppData\\Local\\Microsoft\\Windows\\PowerShell(\\StartupProfileData-NonInteractive)?$' -and
        $_.FullName -notmatch '\\AppData\\Local\\Microsoft(\\Windows)?$' -and
        $_.FullName -notmatch '\\AppData\\Local$'
    } | Sort-Object FullName | ForEach-Object {
        # Directory LastWriteTime can update on enumeration/temp probe; compare file timestamps + existence
        $ticks = if ($_.PSIsContainer) { 0 } else { $_.LastWriteTimeUtc.Ticks }
        "{0}|{1}|{2}" -f $_.FullName, $_.PSIsContainer, $ticks
    })
}

function Invoke-TestCase {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    $sb = New-Sandbox
    try {
        & $Body $sb
        Write-Host ("[PASS] " + $Name) -ForegroundColor Green
        $script:Passed++
    } catch {
        Write-Host ("[FAIL] " + $Name + " :: " + $_.Exception.Message) -ForegroundColor Red
        $script:Failed++
    } finally {
        Remove-Sandbox $sb
    }
}

function Assert-JsonEnvelope {
    param(
        [string]$JsonText,
        [string]$ExpectedCommand,
        [bool]$ExpectedOk = $true
    )
    Assert-True (-not [string]::IsNullOrWhiteSpace($JsonText)) "JSON stdout for '$ExpectedCommand' must not be empty"
    # Verify PowerShell ConvertFrom-Json
    $psObj = $JsonText | ConvertFrom-Json
    Assert-Equal 1 $psObj.schema_version "$ExpectedCommand schema_version"
    Assert-True (-not [string]::IsNullOrWhiteSpace([string]$psObj.version)) "$ExpectedCommand version"
    Assert-Equal $ExpectedCommand $psObj.command "$ExpectedCommand command"
    Assert-Equal $ExpectedOk ([bool]$psObj.ok) "$ExpectedCommand ok"
    # Verify Python json.loads
    $pyExe = $null
    foreach ($cand in @("python", "py", "python3")) {
        $g = Get-Command $cand -ErrorAction SilentlyContinue
        if ($g -and $g.Source -and ($g.Source -notmatch 'WindowsApps')) { $pyExe = $g.Source; break }
    }
    Assert-True ($null -ne $pyExe) "Python interpreter must be available for json.loads verification"
    $tmpJson = Join-Path ([System.IO.Path]::GetTempPath()) ("dc-json-" + [guid]::NewGuid().ToString("N").Substring(0, 8) + ".json")
    try {
        [System.IO.File]::WriteAllText($tmpJson, $JsonText, (New-Object System.Text.UTF8Encoding($false)))
        $pyCheck = & $pyExe -c "import json,sys; d=json.load(open(sys.argv[1], encoding='utf-8')); assert d['schema_version']==1 and d['command']==sys.argv[2]" $tmpJson $ExpectedCommand 2>&1
        Assert-Equal 0 $LASTEXITCODE ("Python json.loads failed for '$ExpectedCommand': " + ($pyCheck -join " "))
    } finally {
        Remove-Item -LiteralPath $tmpJson -Force -ErrorAction SilentlyContinue
    }
    return $psObj
}

function New-FakeRecyclePair {
    param(
        [string]$RecycleUserDir,
        [string]$IdSuffix,
        [string]$OriginPath,
        [string]$PayloadContent = "recycle-payload",
        [datetime]$DeletedAt = (Get-Date)
    )
    if (-not (Test-Path -LiteralPath $RecycleUserDir)) {
        New-Item -ItemType Directory -Path $RecycleUserDir -Force | Out-Null
    }
    $rPath = Join-Path $RecycleUserDir ('$R' + $IdSuffix)
    $iPath = Join-Path $RecycleUserDir ('$I' + $IdSuffix)
    $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($PayloadContent)
    [System.IO.File]::WriteAllBytes($rPath, $payloadBytes)

    # Windows 10/11 $I version 2 binary header: int64 version(2), int64 size, int64 filetime, int32 charCount, UTF-16LE NUL-terminated path
    $pathChars = $OriginPath + "`0"
    $pathBytes = [System.Text.Encoding]::Unicode.GetBytes($pathChars)
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    $bw.Write([int64]2)
    $bw.Write([int64]$payloadBytes.Length)
    $bw.Write([int64]$DeletedAt.ToFileTimeUtc())
    $bw.Write([int32]($OriginPath.Length + 1))
    $bw.Write($pathBytes)
    $bw.Flush()
    [System.IO.File]::WriteAllBytes($iPath, $ms.ToArray())
    $bw.Dispose()
    $ms.Dispose()
    return [PSCustomObject]@{ Id = ('$R' + $IdSuffix); RPath = $rPath; IPath = $iPath; Origin = $OriginPath; Size = $payloadBytes.Length }
}

# =====================================================================
# Phase 1 Tests (v0.2.1)
# =====================================================================
if ($Phase -eq "all" -or $Phase -eq "1") {

    Invoke-TestCase "T1.0 Baseline: preview is read-only inside sandbox" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache", "windows")
        $pycache = Join-Path $sb.Workspace "proj\__pycache__"
        New-Item -ItemType Directory -Path $pycache -Force | Out-Null
        $pyc = Join-Path $pycache "mod.cpython-311.pyc"
        Set-Content -LiteralPath $pyc -Value "dummy-pyc-bytes" -Encoding ASCII

        $oldTempFile = Join-Path $sb.Temp "old_temp.tmp"
        Set-Content -LiteralPath $oldTempFile -Value "old-temp" -Encoding ASCII
        (Get-Item -LiteralPath $oldTempFile).LastWriteTime = (Get-Date).AddHours(-48)

        $before = (Get-TreeSnapshot $sb.Root) -join "`n"
        $res = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview")
        Assert-Equal 0 $res.ExitCode "preview should exit 0"
        Assert-Match $res.Combined "__pycache__" "preview should list sandbox __pycache__"
        Assert-Match $res.Combined ([regex]::Escape($sb.Temp)) "preview should list sandbox temp dir"
        $after = (Get-TreeSnapshot $sb.Root) -join "`n"
        Assert-Equal $before $after "preview must not create, modify, or delete any file in sandbox"
    }

    Invoke-TestCase "T1.1 Exact command dispatch rejects substring collisions" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        Set-Content -LiteralPath (Join-Path $sb.ConfigDir "sentinel.txt") -Value "keep" -Encoding UTF8

        foreach ($bad in @("no-apply", "help-apply", "test-uninstall", "my-preview", "xstatus")) {
            $res = Invoke-SandboxCli -Sandbox $sb -CliArgs @($bad)
            Assert-Match $res.Combined "未知动作" "command '$bad' must hit unknown action branch"
        }
        Assert-True (Test-Path -LiteralPath (Join-Path $sb.ConfigDir "sentinel.txt")) "test-uninstall must not delete config dir"

        $helpRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("help")
        Assert-Equal 0 $helpRes.ExitCode "exact 'help' should succeed"
        Assert-Match $helpRes.Combined "用法:" "exact 'help' should display help"
    }

    Invoke-TestCase "T1.2 Uninstall preserves quarantine and migrates legacy quarantine" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        # Seed legacy quarantine under ~\.disk-clean\quarantine AND new quarantine under ~\.disk-clean-quarantine
        $legacyItem = Join-Path $sb.LegacyQuar "20261201_000000__legacy_cache"
        New-Item -ItemType Directory -Path $legacyItem -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $legacyItem "data.txt") -Value "legacy-payload" -Encoding UTF8
        $legacyOrigin = Join-Path $sb.Workspace "legacy_proj\__pycache__"
        Set-Content -LiteralPath "$legacyItem.origin.txt" -Value $legacyOrigin -Encoding UTF8

        $newItem = Join-Path $sb.Quarantine "20261202_000000__new_cache"
        New-Item -ItemType Directory -Path $newItem -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $newItem "data2.txt") -Value "new-payload" -Encoding UTF8
        $newOrigin = Join-Path $sb.Workspace "new_proj\__pycache__"
        Set-Content -LiteralPath "$newItem.origin.txt" -Value $newOrigin -Encoding UTF8

        # Dual enumeration before uninstall should list both
        $listBefore = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore")
        Assert-Equal 0 $listBefore.ExitCode "restore list before uninstall"
        Assert-Match $listBefore.Combined ([regex]::Escape($legacyOrigin)) "restore should list legacy quarantine item"
        Assert-Match $listBefore.Combined ([regex]::Escape($newOrigin)) "restore should list new quarantine item"

        # Regular uninstall (without -All)
        $uninst = Invoke-SandboxCli -Sandbox $sb -CliArgs @("uninstall")
        Assert-Equal 0 $uninst.ExitCode "regular uninstall should succeed"
        Assert-True (-not (Test-Path -LiteralPath $sb.ConfigDir)) "config dir ~/.disk-clean should be removed by uninstall"
        Assert-True (Test-Path -LiteralPath $sb.Quarantine) "new quarantine ~/.disk-clean-quarantine must survive uninstall"

        # Both items must still be listed and restorable after uninstall
        $listAfter = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore")
        Assert-Equal 0 $listAfter.ExitCode "restore list after uninstall"
        Assert-Match $listAfter.Combined ([regex]::Escape($legacyOrigin)) "migrated legacy item must be listed after uninstall"
        Assert-Match $listAfter.Combined ([regex]::Escape($newOrigin)) "new quarantine item must be listed after uninstall"
    }

    Invoke-TestCase "T1.3 Unreset dir timestamp not deleted on same apply; missing timestamp never auto-deleted" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache") -QuarantineDays 7

        # Case A: orphan quarantine dir with NO metadata and NO .origin.txt, and 60-day-old directory mtime
        $noMetaDir = Join-Path $sb.Quarantine "20200101_000000__orphan_nometa"
        New-Item -ItemType Directory -Path $noMetaDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $noMetaDir "keep.txt") -Value "must-not-auto-delete" -Encoding UTF8
        (Get-Item -LiteralPath $noMetaDir).LastWriteTime = (Get-Date).AddDays(-60)

        # Case B: fresh quarantine dir via Invoke-Quarantine where directory LastWriteTime fails to reset (remains 30 days old)
        $freshSrc = Join-Path $sb.Workspace "proj_b\__pycache__"
        New-Item -ItemType Directory -Path $freshSrc -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $freshSrc "fresh.pyc") -Value "fresh" -Encoding ASCII
        (Get-Item -LiteralPath $freshSrc).LastWriteTime = (Get-Date).AddDays(-30)

        # Quarantine via code, then force directory LastWriteTime back to 30 days ago to simulate failed timestamp reset
        $qCode = @"
`$r = Invoke-Quarantine -Path '$($freshSrc -replace "'", "''")' -Kind '__pycache__'
if (-not `$r.ok) { throw 'Invoke-Quarantine failed' }
(Get-Item -LiteralPath `$r.to -Force).LastWriteTime = (Get-Date).AddDays(-30)
Write-Output ("QUARANTINED=" + `$r.to)
"@
        $qRes = Invoke-SandboxCode -Sandbox $sb -Code $qCode
        Assert-Equal 0 $qRes.ExitCode "Invoke-Quarantine helper failed: $($qRes.Combined)"
        $qMatch = [regex]::Match($qRes.Stdout, 'QUARANTINED=(.+)')
        Assert-True $qMatch.Success "expected QUARANTINED= path"
        $freshQuarPath = $qMatch.Groups[1].Value.Trim()

        # Verify Get-QuarantineExpiry returns $null for noMetaDir and non-null recent date for freshQuarPath
        $expRes = Invoke-SandboxCode -Sandbox $sb -Code @"
`$items = @(Get-QuarantineItems)
foreach (`$it in `$items) {
    `$exp = Get-QuarantineExpiry `$it
    `$val = if (`$null -eq `$exp) { 'NULL' } else { `$exp.ToString('o') }
    Write-Output ("{0}|{1}" -f `$it.Path, `$val)
}
"@
        Assert-Equal 0 $expRes.ExitCode "Get-QuarantineExpiry check failed: $($expRes.Combined)"
        Assert-Match $expRes.Combined ([regex]::Escape($noMetaDir) + '\|NULL') "missing timestamp item must return null expiry"

        # Run apply -Confirm on python-cache (even with another item or empty)
        $appRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm")
        Assert-Equal 0 $appRes.ExitCode "apply should exit 0: $($appRes.Combined)"
        Assert-True (Test-Path -LiteralPath $noMetaDir) "item with no timestamp must NEVER be auto-deleted"
        Assert-True (Test-Path -LiteralPath $freshQuarPath) "freshly quarantined item with old dir mtime must NOT be deleted on apply"
    }

    Invoke-TestCase "T1.4 Restore conflict rejected without nesting; SafeTarget checked" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $origin = Join-Path $sb.Workspace "app\__pycache__"
        New-Item -ItemType Directory -Path $origin -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $origin "old.pyc") -Value "from-quarantine" -Encoding ASCII

        # Quarantine it cleanly
        $appRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm")
        Assert-Equal 0 $appRes.ExitCode "apply failed: $($appRes.Combined)"
        Assert-True (-not (Test-Path -LiteralPath $origin)) "origin should have been moved to quarantine"

        # Recreate conflicting directory at origin
        New-Item -ItemType Directory -Path $origin -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $origin "existing.pyc") -Value "existing" -Encoding ASCII

        $quarDirsBefore = @(Get-ChildItem -LiteralPath $sb.Quarantine -Directory)
        Assert-Equal 1 $quarDirsBefore.Count "should have 1 quarantined dir"
        $qDirName = $quarDirsBefore[0].Name

        # Attempt restore 0 -> must reject conflict and NOT nest inside $origin
        $restRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore", "0")
        Assert-True ($restRes.ExitCode -ne 0 -or $restRes.Combined -match '已存在|冲突|失败|conflict|exists') "restore conflict should fail clearly: $($restRes.Combined)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $origin $qDirName))) "restore conflict must NOT nest quarantined dir inside existing dir"
        Assert-True (Test-Path -LiteralPath $quarDirsBefore[0].FullName) "quarantined item must remain intact after conflict"
        Assert-True (Test-Path -LiteralPath (Join-Path $origin "existing.pyc")) "existing destination file must remain intact"
    }

    Invoke-TestCase "T1.5 Expired quarantine items shown in preview and itemized in apply report" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache") -QuarantineDays 7

        $expDir = Join-Path $sb.Quarantine "20200101_000000__expired_cache"
        New-Item -ItemType Directory -Path $expDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $expDir "stale.pyc") -Value ("x" * 2048) -Encoding ASCII
        $expOrigin = Join-Path $sb.Workspace "old_app\__pycache__"
        $oldDate = (Get-Date).AddDays(-10).ToString("o")
        # Write both metadata JSON (Phase 1 T1.3) and .origin.txt
        @{
            schema_version = 1
            origin         = $expOrigin
            quarantined_at = $oldDate
        } | ConvertTo-Json | Set-Content -LiteralPath "$expDir.meta.json" -Encoding UTF8

        # Preview must show expired quarantine deletion warning without deleting it
        $prevRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "python-cache")
        Assert-Equal 0 $prevRes.ExitCode "preview should exit 0"
        Assert-Match $prevRes.Combined "过期" "preview must mention expired quarantine items"
        Assert-True (Test-Path -LiteralPath $expDir) "preview must NOT delete expired quarantine item"

        # Apply must delete it and itemize it in output/report
        $appRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm")
        Assert-Equal 0 $appRes.ExitCode "apply should exit 0"
        Assert-True (-not (Test-Path -LiteralPath $expDir)) "apply must delete expired quarantine item"
        Assert-Match $appRes.Combined "expired_cache|old_app" "apply output must itemize deleted expired quarantine item"
    }

    Invoke-TestCase "T1.6 Default apply does not clear recycle bin and windows channel has no recycle op" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("windows")

        $prevRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "windows")
        Assert-Equal 0 $prevRes.ExitCode "preview -Channel windows should exit 0"
        Assert-NotMatch $prevRes.Combined "回收站|\[recycle\]" "windows preview must not include recycle bin"

        # Verify Get-ChannelOps 'windows' emits no 'recycle' action and DiskCleanFast has no GetRecycleBinSize in Phase 1
        $checkRes = Invoke-SandboxCode -Sandbox $sb -Code @'
$cfg = Read-Config
$ops = @(Get-ChannelOps "windows" $cfg)
$recycleOps = @($ops | Where-Object { $_.Action -eq "recycle" })
if ($recycleOps.Count -gt 0) { throw "Found recycle op in windows channel" }
$src = Get-Content -LiteralPath $ScriptPath -Raw
if ($src -match 'Clear-RecycleBin') { throw "Clear-RecycleBin must be removed from default windows channel" }
Write-Output "OK"
'@
        Assert-Equal 0 $checkRes.ExitCode "T1.6 check failed: $($checkRes.Combined)"
    }

    Invoke-TestCase "T1.7 Test-SafeTarget boundary table" {
        param($sb)
        $code = @"
`$cases = @(
    @{ Path = 'C:\'; Action = 'clear'; ExpectOk = `$false; Label = 'drive root C:\' },
    @{ Path = 'D:\'; Action = 'delete'; ExpectOk = `$false; Label = 'drive root D:\' },
    @{ Path = "`$env:windir"; Action = 'clear'; ExpectOk = `$false; Label = 'windir root' },
    @{ Path = "`$env:windir\System32"; Action = 'clear'; ExpectOk = `$false; Label = 'System32 clear' },
    @{ Path = "`$env:windir\System32\drivers"; Action = 'delete'; ExpectOk = `$false; Label = 'System32 sub delete' },
    @{ Path = "`$env:ProgramFiles"; Action = 'clear'; ExpectOk = `$false; Label = 'ProgramFiles' },
    @{ Path = "`$env:ProgramData"; Action = 'quarantine'; ExpectOk = `$false; Label = 'ProgramData' },
    @{ Path = "`$env:USERPROFILE"; Action = 'clear'; ExpectOk = `$false; Label = 'USERPROFILE' },
    @{ Path = (Join-Path `$env:USERPROFILE 'AppData'); Action = 'clear'; ExpectOk = `$false; Label = 'AppData' },
    @{ Path = (Join-Path `$env:USERPROFILE 'AppData\Local'); Action = 'clear'; ExpectOk = `$false; Label = 'AppData\Local' },
    @{ Path = '\\server\share\temp'; Action = 'clear'; ExpectOk = `$false; Label = 'UNC path' },
    @{ Path = '\\.\PhysicalDrive0'; Action = 'delete'; ExpectOk = `$false; Label = 'device path' },
    @{ Path = '\\?\C:\Windows\Temp'; Action = 'clear'; ExpectOk = `$false; Label = 'extended device path' },
    @{ Path = 'C:\pagefile.sys'; Action = 'delete'; ExpectOk = `$false; Label = 'pagefile.sys' },
    @{ Path = (Join-Path `$env:USERPROFILE 'NTUSER.DAT'); Action = 'delete'; ExpectOk = `$false; Label = 'NTUSER.DAT' },
    @{ Path = "`$env:windir\Temp"; Action = 'clear'; ExpectOk = `$true; Label = 'Windows\Temp whitelist clear' },
    @{ Path = "`$env:windir\Temp"; Action = 'delete'; ExpectOk = `$false; Label = 'Windows\Temp deny delete' },
    @{ Path = "`$env:windir\Temp"; Action = 'quarantine'; ExpectOk = `$false; Label = 'Windows\Temp deny quarantine' },
    @{ Path = "`$env:windir\SoftwareDistribution\Download"; Action = 'clear'; ExpectOk = `$true; Label = 'SoftwareDistribution\Download clear' },
    @{ Path = "`$env:windir\SoftwareDistribution\Download"; Action = 'delete'; ExpectOk = `$false; Label = 'SoftwareDistribution\Download deny delete' },
    @{ Path = (Join-Path `$env:LOCALAPPDATA 'Microsoft\Windows\Explorer\thumbcache_32.db'); Action = 'delete'; ExpectOk = `$true; Label = 'thumbcache delete' },
    @{ Path = (Join-Path `$env:LOCALAPPDATA 'Microsoft\Windows\Explorer\thumbcache_32.db'); Action = 'clear'; ExpectOk = `$false; Label = 'thumbcache deny clear' },
    @{ Path = "`$env:windir\Minidump\crash.dmp"; Action = 'delete'; ExpectOk = `$true; Label = 'Minidump delete' },
    @{ Path = "`$env:windir\MEMORY.DMP"; Action = 'delete'; ExpectOk = `$true; Label = 'MEMORY.DMP delete' },
    @{ Path = '$($sb.Workspace -replace "'", "''")\proj\__pycache__'; Action = 'quarantine'; ExpectOk = `$true; Label = 'sandbox __pycache__ quarantine' },
    @{ Path = '$($sb.Workspace -replace "'", "''")\proj\__pycache__'; Action = 'restore'; ExpectOk = `$true; Label = 'sandbox __pycache__ restore' }
)
foreach (`$c in `$cases) {
    `$r = Test-SafeTarget -Path `$c.Path -Action `$c.Action
    if (`$null -eq `$r -or -not (`$r -is [hashtable]) -or -not `$r.ContainsKey('ok') -or -not `$r.ContainsKey('reason')) {
        throw "Test-SafeTarget must return @{ok;reason} for `$(`$c.Label)"
    }
    if ([bool]`$r.ok -ne [bool]`$c.ExpectOk) {
        throw "Boundary mismatch for `$(`$c.Label) (`$(`$c.Path), `$(`$c.Action)): expected `$(`$c.ExpectOk), got `$(`$r.ok) (reason: `$(`$r.reason))"
    }
}
Write-Output 'ALL_BOUNDARY_OK'
"@
        $res = Invoke-SandboxCode -Sandbox $sb -Code $code
        Assert-Equal 0 $res.ExitCode "Test-SafeTarget boundary table failed: $($res.Combined)"
        Assert-Match $res.Combined "ALL_BOUNDARY_OK" "expected ALL_BOUNDARY_OK"
    }
}

# =====================================================================
# Phase 2 Tests (v0.3.0)
# =====================================================================
if ($Phase -eq "all" -or $Phase -eq "2") {

    Invoke-TestCase "T2.1/T2.2 Unified -Json envelope across all commands (PowerShell & Python json.loads) and error exit codes" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $pycache = Join-Path $sb.Workspace "jproj\__pycache__"
        New-Item -ItemType Directory -Path $pycache -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $pycache "x.pyc") -Value "pycdata" -Encoding ASCII

        foreach ($cmdSpec in @(
            @("channels", "-Json"),
            @("doctor", "-Json"),
            @("preview", "-Channel", "python-cache", "-Json"),
            @("apply", "-Channel", "python-cache", "-Confirm", "-Json"),
            @("status", "-Json"),
            @("restore", "-Json"),
            @("audit", "-MinSizeMB", "999999", "-StaleDays", "9999", "-Json"),
            @("recycle", "-Json"),
            @("uninstall", "-DryRun", "-Json")
        )) {
            $r = Invoke-SandboxCli -Sandbox $sb -CliArgs $cmdSpec
            Assert-Equal 0 $r.ExitCode ("command '" + ($cmdSpec -join " ") + "' should exit 0: " + $r.Combined)
            $envObj = Assert-JsonEnvelope -JsonText $r.Stdout -ExpectedCommand $cmdSpec[0] -ExpectedOk $true
            if ($cmdSpec[0] -eq "apply") {
                Assert-True ($envObj.data.PSObject.Properties.Name -contains "executed") "apply JSON must include executed"
                Assert-True ($envObj.data.PSObject.Properties.Name -contains "skipped") "apply JSON must include skipped"
                Assert-True ($envObj.data.PSObject.Properties.Name -contains "failed") "apply JSON must include failed"
                Assert-Equal 1 @($envObj.data.executed).Count "apply should execute 1 item"
            }
        }

        # Error envelope: apply -Json without -Confirm must exit non-zero, emit ok=false JSON on stdout, and non-empty stderr
        $errRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Json")
        Assert-True ($errRes.ExitCode -ne 0) "apply without -Confirm must exit non-zero"
        $errObj = Assert-JsonEnvelope -JsonText $errRes.Stdout -ExpectedCommand "apply" -ExpectedOk $false
        Assert-Equal "CONFIRM_REQUIRED" $errObj.error.code "error code should be CONFIRM_REQUIRED"
        Assert-True (-not [string]::IsNullOrWhiteSpace($errRes.Stderr)) "stderr must contain error message"
    }

    Invoke-TestCase "T2.3 Metadata expansion, metadata-based status/restore without disk traversal, and restore last" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $p1 = Join-Path $sb.Workspace "b1_a\__pycache__"
        $p2 = Join-Path $sb.Workspace "b1_b\__pycache__"
        New-Item -ItemType Directory -Path $p1 -Force | Out-Null
        New-Item -ItemType Directory -Path $p2 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $p1 "a.pyc") -Value "aaaa" -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $p2 "b.pyc") -Value "bbbb" -Encoding ASCII

        $app1 = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-Json")
        Assert-Equal 0 $app1.ExitCode "batch 1 apply failed: $($app1.Combined)"
        $metaFiles1 = @(Get-ChildItem -LiteralPath $sb.Quarantine -Filter "*.meta.json")
        Assert-Equal 2 $metaFiles1.Count "should have 2 meta files after batch 1"
        $m0 = Get-Content -LiteralPath $metaFiles1[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $m1 = Get-Content -LiteralPath $metaFiles1[1].FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-Equal "python-cache" $m0.channel "meta channel"
        Assert-True (-not [string]::IsNullOrWhiteSpace($m0.kind)) "meta kind"
        Assert-True ($m0.size_bytes -gt 0) "meta size_bytes"
        Assert-True (-not [string]::IsNullOrWhiteSpace($m0.batch_id)) "meta batch_id"
        Assert-Equal $m0.batch_id $m1.batch_id "items in same apply share batch_id"

        # Sentinel size_bytes in metadata proves status/restore reads metadata instead of traversing disk
        $m0.size_bytes = 987654
        [System.IO.File]::WriteAllText($metaFiles1[0].FullName, ($m0 | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
        $st = Invoke-SandboxCli -Sandbox $sb -CliArgs @("status", "-Json")
        Assert-Equal 0 $st.ExitCode "status -Json"
        $stObj = Assert-JsonEnvelope -JsonText $st.Stdout -ExpectedCommand "status" -ExpectedOk $true
        Assert-True ($stObj.data.quarantine_size_bytes -ge 987654) "status must use metadata size_bytes without disk traversal"

        $rl = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore", "-Json")
        $rlObj = Assert-JsonEnvelope -JsonText $rl.Stdout -ExpectedCommand "restore" -ExpectedOk $true
        $sentinelMatch = @($rlObj.data.items | Where-Object { $_.size_bytes -eq 987654 })
        Assert-Equal 1 $sentinelMatch.Count "restore list must use metadata size_bytes"

        # Second apply batch (Wait 1.1s so batch_id/timestamp is strictly newer)
        Start-Sleep -Milliseconds 1100
        $p3 = Join-Path $sb.Workspace "b2_c\__pycache__"
        New-Item -ItemType Directory -Path $p3 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $p3 "c.pyc") -Value "cccc" -Encoding ASCII
        $app2 = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-Json")
        Assert-Equal 0 $app2.ExitCode "batch 2 apply failed: $($app2.Combined)"

        # restore last restores ONLY batch 2 (p3), leaving batch 1 (p1, p2) in quarantine
        $restLast1 = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore", "last", "-Json")
        Assert-Equal 0 $restLast1.ExitCode "restore last #1 failed: $($restLast1.Combined)"
        $rl1Obj = Assert-JsonEnvelope -JsonText $restLast1.Stdout -ExpectedCommand "restore" -ExpectedOk $true
        Assert-Equal 1 @($rl1Obj.data.executed).Count "restore last #1 should restore 1 item"
        Assert-True (Test-Path -LiteralPath $p3) "p3 must be restored"
        Assert-True (-not (Test-Path -LiteralPath $p1)) "p1 must still be in quarantine"
        Assert-True (-not (Test-Path -LiteralPath $p2)) "p2 must still be in quarantine"

        # Second restore last restores batch 1 (both p1 and p2)
        $restLast2 = Invoke-SandboxCli -Sandbox $sb -CliArgs @("restore", "last", "-Json")
        Assert-Equal 0 $restLast2.ExitCode "restore last #2 failed: $($restLast2.Combined)"
        $rl2Obj = Assert-JsonEnvelope -JsonText $restLast2.Stdout -ExpectedCommand "restore" -ExpectedOk $true
        Assert-Equal 2 @($rl2Obj.data.executed).Count "restore last #2 should restore 2 items in batch"
        Assert-True (Test-Path -LiteralPath $p1) "p1 restored"
        Assert-True (Test-Path -LiteralPath $p2) "p2 restored"
    }

    Invoke-TestCase "T2.4 workspace_roots and lockfile boundary for node_modules" {
        param($sb)
        $wsRoot = Join-Path $sb.Workspace "dev_projects"
        $outRoot = Join-Path $sb.Workspace "other_stuff"
        $oldTime = (Get-Date).AddDays(-200)

        # 1. Inside workspace_roots + package.json + package-lock.json -> INCLUDED
        $nm1 = Join-Path $wsRoot "app_npm\node_modules"
        New-Item -ItemType Directory -Path $nm1 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path (Split-Path $nm1 -Parent) "package.json") -Value "{}" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path (Split-Path $nm1 -Parent) "package-lock.json") -Value "{}" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nm1 "pkg.js") -Value "x" -Encoding UTF8
        (Get-Item -LiteralPath $nm1).LastWriteTime = $oldTime

        # 2. Inside workspace_roots + package.json + pnpm-lock.yaml -> INCLUDED
        $nm2 = Join-Path $wsRoot "app_pnpm\node_modules"
        New-Item -ItemType Directory -Path $nm2 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path (Split-Path $nm2 -Parent) "package.json") -Value "{}" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path (Split-Path $nm2 -Parent) "pnpm-lock.yaml") -Value "lockfileVersion: 6" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nm2 "pkg.js") -Value "x" -Encoding UTF8
        (Get-Item -LiteralPath $nm2).LastWriteTime = $oldTime

        # 3. Inside workspace_roots + package.json, NO lockfile -> EXCLUDED
        $nmNoLock = Join-Path $wsRoot "app_nolock\node_modules"
        New-Item -ItemType Directory -Path $nmNoLock -Force | Out-Null
        Set-Content -LiteralPath (Join-Path (Split-Path $nmNoLock -Parent) "package.json") -Value "{}" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nmNoLock "pkg.js") -Value "x" -Encoding UTF8
        (Get-Item -LiteralPath $nmNoLock).LastWriteTime = $oldTime

        # 4. Inside workspace_roots, NO package.json (orphan) even with delete_orphan_node_modules=$true -> EXCLUDED
        $nmOrphan = Join-Path $wsRoot "app_orphan\node_modules"
        New-Item -ItemType Directory -Path $nmOrphan -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $nmOrphan "pkg.js") -Value "x" -Encoding UTF8
        (Get-Item -LiteralPath $nmOrphan).LastWriteTime = $oldTime

        # 5. Outside workspace_roots (but inside scan_roots) + package.json + lockfile -> EXCLUDED
        $nmOutside = Join-Path $outRoot "app_outside\node_modules"
        New-Item -ItemType Directory -Path $nmOutside -Force | Out-Null
        Set-Content -LiteralPath (Join-Path (Split-Path $nmOutside -Parent) "package.json") -Value "{}" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path (Split-Path $nmOutside -Parent) "yarn.lock") -Value "" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $nmOutside "pkg.js") -Value "x" -Encoding UTF8
        (Get-Item -LiteralPath $nmOutside).LastWriteTime = $oldTime

        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("node-modules") -DeleteOrphanNodeModules $true -ScanRoots @($sb.Workspace) -WorkspaceRoots @($wsRoot)
        $prev = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "node-modules", "-Json")
        Assert-Equal 0 $prev.ExitCode "preview node-modules failed: $($prev.Combined)"
        $obj = Assert-JsonEnvelope -JsonText $prev.Stdout -ExpectedCommand "preview" -ExpectedOk $true
        $paths = @($obj.data.channels[0].items | ForEach-Object { $_.path })
        Assert-Equal 2 $paths.Count ("expected exactly 2 node_modules candidates, got: " + ($paths -join ", "))
        Assert-True ($paths -contains $nm1) "nm1 should be candidate"
        Assert-True ($paths -contains $nm2) "nm2 should be candidate"
        Assert-True ($paths -notcontains $nmNoLock) "nmNoLock must be excluded"
        Assert-True ($paths -notcontains $nmOrphan) "nmOrphan must be excluded"
        Assert-True ($paths -notcontains $nmOutside) "nmOutside must be excluded"

        # Empty workspace_roots -> 0 candidates
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("node-modules") -ScanRoots @($sb.Workspace) -WorkspaceRoots @()
        $prevEmpty = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "node-modules", "-Json")
        $objEmpty = Assert-JsonEnvelope -JsonText $prevEmpty.Stdout -ExpectedCommand "preview" -ExpectedOk $true
        Assert-Equal 0 @($objEmpty.data.channels[0].items).Count "empty workspace_roots must yield 0 node-modules candidates"
    }

    Invoke-TestCase "T2.5 Symmetric uninstall removes MCP registrations with backup" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $claudeDir = Join-Path $sb.AppData "Claude"
        New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null
        $desktopCfgPath = Join-Path $claudeDir "claude_desktop_config.json"
        $desktopObj = [ordered]@{
            mcpServers = [ordered]@{
                "disk-clean" = @{ command = "cmd"; args = @("/c", "fake.cmd") }
                "keep-other" = @{ command = "python"; args = @("other.py") }
            }
        }
        [System.IO.File]::WriteAllText($desktopCfgPath, ($desktopObj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

        $claudeJsonPath = Join-Path $sb.UserProfile ".claude.json"
        [System.IO.File]::WriteAllText($claudeJsonPath, ($desktopObj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

        $res = Invoke-SandboxCli -Sandbox $sb -CliArgs @("uninstall", "-Json")
        Assert-Equal 0 $res.ExitCode "uninstall -Json failed: $($res.Combined)"
        $null = Assert-JsonEnvelope -JsonText $res.Stdout -ExpectedCommand "uninstall" -ExpectedOk $true

        Assert-True (Test-Path -LiteralPath ($desktopCfgPath + ".bak")) "claude_desktop_config.json.bak must exist"
        $afterDesk = Get-Content -LiteralPath $desktopCfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-True (-not ($afterDesk.mcpServers.PSObject.Properties.Name -contains "disk-clean")) "disk-clean must be removed from claude_desktop_config.json"
        Assert-True ($afterDesk.mcpServers.PSObject.Properties.Name -contains "keep-other") "other MCP server must be preserved"

        Assert-True (Test-Path -LiteralPath ($claudeJsonPath + ".bak")) ".claude.json.bak must exist"
        $afterCode = Get-Content -LiteralPath $claudeJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-True (-not ($afterCode.mcpServers.PSObject.Properties.Name -contains "disk-clean")) "disk-clean must be removed from .claude.json"
        Assert-True ($afterCode.mcpServers.PSObject.Properties.Name -contains "keep-other") "other MCP server must be preserved in .claude.json"
    }

    Invoke-TestCase "T2.7 C# SafeDelete preserves junction/symlink target contents" {
        param($sb)
        $targetDir = Join-Path $sb.Workspace "real_target"
        New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
        $importantFile = Join-Path $targetDir "important.txt"
        Set-Content -LiteralPath $importantFile -Value "do-not-delete" -Encoding UTF8

        $container = Join-Path $sb.Workspace "delete_me"
        New-Item -ItemType Directory -Path $container -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $container "junk.txt") -Value "junk" -Encoding UTF8
        $juncSub = Join-Path $container "sub_junction"
        cmd /c mklink /J "$juncSub" "$targetDir" | Out-Null
        Assert-True (Test-Path -LiteralPath $juncSub) "junction creation failed"

        $directJunc = Join-Path $sb.Workspace "direct_junction"
        cmd /c mklink /J "$directJunc" "$targetDir" | Out-Null
        Assert-True (Test-Path -LiteralPath $directJunc) "direct junction creation failed"

        $code = @"
`$r1 = [DiskCleanFast]::SafeDelete('$($container -replace "'", "''")')
if (-not `$r1.Ok) { throw ('SafeDelete container failed: ' + (`$r1.Errors -join '; ')) }
`$r2 = [DiskCleanFast]::SafeDelete('$($directJunc -replace "'", "''")')
if (-not `$r2.Ok) { throw ('SafeDelete direct junction failed: ' + (`$r2.Errors -join '; ')) }
Write-Output 'SAFE_DELETE_OK'
"@
        $res = Invoke-SandboxCode -Sandbox $sb -Code $code
        Assert-Equal 0 $res.ExitCode "SafeDelete test failed: $($res.Combined)"
        Assert-Match $res.Combined "SAFE_DELETE_OK" "expected SAFE_DELETE_OK"
        Assert-True (-not (Test-Path -LiteralPath $container)) "container must be deleted"
        Assert-True (-not (Test-Path -LiteralPath $directJunc)) "direct junction must be deleted"
        Assert-True (Test-Path -LiteralPath $importantFile) "junction target file must remain intact!"
        Assert-Equal "do-not-delete" (Get-Content -LiteralPath $importantFile -Raw).Trim() "target file content preserved"

        # Optional symlink (/D) check if Developer Mode or elevation permits
        $symLink = Join-Path $sb.Workspace "dir_symlink"
        cmd /c mklink /D "$symLink" "$targetDir" *> $null
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $symLink)) {
            $resSym = Invoke-SandboxCode -Sandbox $sb -Code "`$r = [DiskCleanFast]::SafeDelete('$($symLink -replace "'", "''")'); if (-not `$r.Ok) { throw 'SafeDelete symlink failed' }"
            Assert-Equal 0 $resSym.ExitCode "SafeDelete symlink failed"
            Assert-True (-not (Test-Path -LiteralPath $symLink)) "symlink itself must be deleted"
            Assert-True (Test-Path -LiteralPath $importantFile) "symlink target file must remain intact"
        }
    }

    Invoke-TestCase "T2.8 Concurrency mutex lock blocks second apply/restore/uninstall" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $readyFlag = Join-Path $sb.Root "lock_held.flag"
        $releaseFlag = Join-Path $sb.Root "release_lock.flag"

        $holderCode = @"
`$m = Acquire-DiskCleanLock
if (`$null -eq `$m) { throw 'Failed to acquire initial lock' }
try {
    Set-Content -LiteralPath '$($readyFlag -replace "'", "''")' -Value '1' -Encoding ASCII
    for (`$i = 0; `$i -lt 100; `$i++) {
        if (Test-Path -LiteralPath '$($releaseFlag -replace "'", "''")') { break }
        Start-Sleep -Milliseconds 100
    }
} finally {
    Release-DiskCleanLock `$m
}
"@
        $wrapped = @"
`$ErrorActionPreference = 'Stop'
`$ScriptPath = '$($ScriptPath -replace "'", "''")'
. `$ScriptPath -Action 'help' | Out-Null
$holderCode
"@
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($wrapped))
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "powershell.exe"
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $b64"
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.EnvironmentVariables["USERPROFILE"]        = $sb.UserProfile
        $psi.EnvironmentVariables["TEMP"]               = $sb.Temp
        $psi.EnvironmentVariables["TMP"]                = $sb.Temp
        $psi.EnvironmentVariables["LOCALAPPDATA"]       = $sb.LocalAppData
        $psi.EnvironmentVariables["APPDATA"]            = $sb.AppData
        $psi.EnvironmentVariables["DISK_CLEAN_SANDBOX"] = "1"

        $holderProc = New-Object System.Diagnostics.Process
        $holderProc.StartInfo = $psi
        [void]$holderProc.Start()
        try {
            $deadline = (Get-Date).AddSeconds(15)
            while (-not (Test-Path -LiteralPath $readyFlag)) {
                if ((Get-Date) -gt $deadline) { throw "Timed out waiting for lock holder" }
                Start-Sleep -Milliseconds 50
            }

            $blocked = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-Json")
            Assert-True ($blocked.ExitCode -ne 0) "concurrent apply must fail when lock is held"
            $errObj = Assert-JsonEnvelope -JsonText $blocked.Stdout -ExpectedCommand "apply" -ExpectedOk $false
            Assert-Equal "LOCK_BUSY" $errObj.error.code "concurrent apply must fail with LOCK_BUSY"
        } finally {
            Set-Content -LiteralPath $releaseFlag -Value "1" -Encoding ASCII
            if (-not $holderProc.WaitForExit(10000)) { try { $holderProc.Kill() } catch {} }
        }

        $unblocked = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-Json")
        Assert-Equal 0 $unblocked.ExitCode "apply should succeed after lock is released: $($unblocked.Combined)"
    }

    Invoke-TestCase 'T2.9 Two-step recycle selection with sandbox fake $R/$I pairs' {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $rbRoot = Join-Path $sb.UserProfile '$Recycle.Bin'
        $userRb = Join-Path $rbRoot $sid
        $otherRb = Join-Path $rbRoot "S-1-5-21-999999-999999-999999-1001"

        $itemKeep = New-FakeRecyclePair -RecycleUserDir $userRb -IdSuffix "KEEP01.txt" -OriginPath "C:\fake\keep_me.txt" -PayloadContent "keep-content" -DeletedAt (Get-Date).AddMinutes(-10)
        $itemDel  = New-FakeRecyclePair -RecycleUserDir $userRb -IdSuffix "DEL002.txt" -OriginPath "C:\fake\delete_me.txt" -PayloadContent "delete-content" -DeletedAt (Get-Date).AddMinutes(-5)
        $otherItem = New-FakeRecyclePair -RecycleUserDir $otherRb -IdSuffix "OTHER1.txt" -OriginPath "C:\fake\other_sid.txt" -PayloadContent "other-sid"

        # Test-SafeTarget boundary for recycle-item
        $chkRes = Invoke-SandboxCode -Sandbox $sb -Code @"
`$okR = Test-SafeTarget -Path '$($itemKeep.RPath -replace "'", "''")' -Action 'recycle-item'
`$badDel = Test-SafeTarget -Path '$($itemKeep.RPath -replace "'", "''")' -Action 'delete'
`$badSid = Test-SafeTarget -Path '$($otherItem.RPath -replace "'", "''")' -Action 'recycle-item'
if (-not `$okR.ok) { throw ('recycle-item should allow own SID: ' + `$okR.reason) }
if (`$badDel.ok) { throw 'delete action must NOT be allowed on recycle item' }
if (`$badSid.ok) { throw 'recycle-item must NOT allow other user SID' }
Write-Output 'RECYCLE_GUARD_OK'
"@
        Assert-Equal 0 $chkRes.ExitCode "recycle guard check failed: $($chkRes.Combined)"
        Assert-Match $chkRes.Combined "RECYCLE_GUARD_OK" "expected RECYCLE_GUARD_OK"

        # Step 1: recycle (list + snapshot)
        $listRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("recycle", "-Json")
        Assert-Equal 0 $listRes.ExitCode "recycle list failed: $($listRes.Combined)"
        $listObj = Assert-JsonEnvelope -JsonText $listRes.Stdout -ExpectedCommand "recycle" -ExpectedOk $true
        Assert-Equal 2 $listObj.data.count "should list only current user's 2 items"
        Assert-True (Test-Path -LiteralPath (Join-Path $sb.ConfigDir "recycle_latest.json")) "snapshot file must be created"

        # Missing -Keep / -KeepNone must be rejected
        $missingKeep = Invoke-SandboxCli -Sandbox $sb -CliArgs @("recycle", "-Confirm", "-Json")
        Assert-True ($missingKeep.ExitCode -ne 0) "recycle -Confirm without -Keep/-KeepNone must fail"
        $mkObj = Assert-JsonEnvelope -JsonText $missingKeep.Stdout -ExpectedCommand "recycle" -ExpectedOk $false
        Assert-Equal "KEEP_REQUIRED" $mkObj.error.code "must return KEEP_REQUIRED"
        Assert-True (Test-Path -LiteralPath $itemDel.RPath) "rejected recycle must not delete anything"

        # Add a NEW item after snapshot was taken -> must remain untouched!
        $itemNew = New-FakeRecyclePair -RecycleUserDir $userRb -IdSuffix "NEW003.txt" -OriginPath "C:\fake\new_after_list.txt" -PayloadContent "new-content"

        # Step 2: recycle -Keep $itemKeep.Id -Confirm
        $execRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("recycle", "-Keep", $itemKeep.Id, "-Confirm", "-Json")
        Assert-Equal 0 $execRes.ExitCode "recycle -Keep failed: $($execRes.Combined)"
        $execObj = Assert-JsonEnvelope -JsonText $execRes.Stdout -ExpectedCommand "recycle" -ExpectedOk $true
        Assert-Equal 1 @($execObj.data.executed).Count "1 item deleted"
        Assert-Equal 1 @($execObj.data.kept).Count "1 item kept"
        Assert-Equal 1 @($execObj.data.new_untouched).Count "1 new item untouched"

        Assert-True (Test-Path -LiteralPath $itemKeep.RPath) 'kept item $R must remain'
        Assert-True (Test-Path -LiteralPath $itemKeep.IPath) 'kept item $I must remain'
        Assert-True (-not (Test-Path -LiteralPath $itemDel.RPath)) 'non-kept item $R must be deleted'
        Assert-True (-not (Test-Path -LiteralPath $itemDel.IPath)) 'non-kept item $I must be deleted'
        Assert-True (Test-Path -LiteralPath $itemNew.RPath) "post-snapshot new item must remain untouched"
        Assert-True (Test-Path -LiteralPath $otherItem.RPath) "other SID item must remain untouched"

        # Expired snapshot must be rejected without deleting anything
        $snapPath = Join-Path $sb.ConfigDir "recycle_latest.json"
        $snapJson = Get-Content -LiteralPath $snapPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $snapJson.created_at = (Get-Date).AddMinutes(-60).ToString("yyyy-MM-ddTHH:mm:sszzz")
        $snapJson.expires_at = (Get-Date).AddMinutes(-30).ToString("yyyy-MM-ddTHH:mm:sszzz")
        [System.IO.File]::WriteAllText($snapPath, ($snapJson | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

        $expRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("recycle", "-KeepNone", "-Confirm", "-Json")
        Assert-True ($expRes.ExitCode -ne 0) "expired snapshot must be rejected"
        $expObj = Assert-JsonEnvelope -JsonText $expRes.Stdout -ExpectedCommand "recycle" -ExpectedOk $false
        Assert-Equal "SNAPSHOT_EXPIRED" $expObj.error.code "must return SNAPSHOT_EXPIRED"
        Assert-True (Test-Path -LiteralPath $itemKeep.RPath) "expired snapshot rejection must leave items untouched"
    }

    Invoke-TestCase "T2.6 MCP server.py py_compile and sandboxed ToolError/JSON integration" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $pycache = Join-Path $sb.Workspace "mcp_proj\__pycache__"
        New-Item -ItemType Directory -Path $pycache -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $pycache "m.pyc") -Value "mcp" -Encoding ASCII

        $pyExe = $null
        foreach ($cand in @("python", "py", "python3")) {
            $g = Get-Command $cand -ErrorAction SilentlyContinue
            if ($g -and $g.Source -and ($g.Source -notmatch 'WindowsApps')) { $pyExe = $g.Source; break }
        }
        Assert-True ($null -ne $pyExe) "Python interpreter must be available"
        $out = & $pyExe -m py_compile $McpServer 2>&1
        Assert-Equal 0 $LASTEXITCODE ("py_compile mcp/server.py failed: " + ($out -join " "))

        $pyScript = @"
import json, os, sys
sys.path.insert(0, os.path.dirname(r'$McpServer'))
os.environ['DISK_CLEAN_PS1'] = r'$ScriptPath'
os.environ['USERPROFILE'] = r'$($sb.UserProfile)'
os.environ['HOME'] = r'$($sb.UserProfile)'
os.environ['TEMP'] = r'$($sb.Temp)'
os.environ['TMP'] = r'$($sb.Temp)'
os.environ['LOCALAPPDATA'] = r'$($sb.LocalAppData)'
os.environ['APPDATA'] = r'$($sb.AppData)'
os.environ['DISK_CLEAN_SANDBOX'] = '1'
import server

prev_json = server.preview(channel='python-cache')
prev = json.loads(prev_json)
assert prev['ok'] is True and prev['command'] == 'preview'

for label, fn in [
    ('apply_no_confirm', lambda: server.apply(confirm=False, channel='python-cache')),
    ('bad_channel', lambda: server.preview(channel='no_such_channel_xyz')),
    ('recycle_empty', lambda: server.recycle(keep=None, keep_none=False, confirm=True)),
    ('recycle_both', lambda: server.recycle(keep=['0'], keep_none=True, confirm=True)),
]:
    raised = False
    try:
        fn()
    except server.ToolError:
        raised = True
    assert raised, f'Expected ToolError for {label}'
print('MCP_T26_OK')
"@
        $tmpPy = Join-Path $sb.Root "test_mcp_t26.py"
        [System.IO.File]::WriteAllText($tmpPy, $pyScript, (New-Object System.Text.UTF8Encoding($false)))
        $pyRes = & $pyExe $tmpPy 2>&1
        Assert-Equal 0 $LASTEXITCODE ("MCP integration test failed: " + ($pyRes -join "`n"))
        Assert-Match ($pyRes -join "`n") "MCP_T26_OK" "expected MCP_T26_OK"
    }
}

# =====================================================================
# Phase 3 Tests (v0.4.0)
# =====================================================================
if ($Phase -eq "all" -or $Phase -eq "3") {

    Invoke-TestCase "T3.1 Declarative channel registry exposes optional off-by-default ai-cache and docker" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb
        $chRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("channels", "-Json")
        Assert-Equal 0 $chRes.ExitCode "channels -Json failed: $($chRes.Combined)"
        $obj = Assert-JsonEnvelope -JsonText $chRes.Stdout -ExpectedCommand "channels" -ExpectedOk $true
        $ai = @($obj.data.channels | Where-Object { $_.name -eq "ai-cache" })
        $dk = @($obj.data.channels | Where-Object { $_.name -eq "docker" })
        Assert-Equal 1 $ai.Count "ai-cache must be registered"
        Assert-Equal 1 $dk.Count "docker must be registered"
        Assert-Equal "optional" $ai[0].level "ai-cache level must be optional"
        Assert-Equal $false ([bool]$ai[0].enabled) "ai-cache must be off by default"
        Assert-Equal "optional" $dk[0].level "docker level must be optional"
        Assert-Equal $false ([bool]$dk[0].enabled) "docker must be off by default"

        $regRes = Invoke-SandboxCode -Sandbox $sb -Code @'
if (-not $script:ChannelRegistry) { throw "ChannelRegistry missing" }
Write-Output "REG_OK"
'@
        Assert-Equal 0 $regRes.ExitCode "ChannelRegistry check failed: $($regRes.Combined)"
        Assert-Match $regRes.Combined "REG_OK" "expected REG_OK"
    }

    Invoke-TestCase "T3.2 External command timeout kills hung process (with stdin closed) and running browser skips cache" {
        param($sb)
        $marker = "dc_hung_" + [guid]::NewGuid().ToString("N").Substring(0, 8)
        $timeoutCode = @"
`$sw = [System.Diagnostics.Stopwatch]::StartNew()
`$r = Invoke-ExternalCommand -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', "Write-Output '$marker'; Start-Sleep -Seconds 30") -TimeoutSec 2
`$sw.Stop()
if (-not `$r.timed_out) { throw 'Expected timed_out=True on hung process' }
if (`$sw.Elapsed.TotalSeconds -ge 15) { throw ('Timeout took too long: ' + `$sw.Elapsed.TotalSeconds) }
`$stdinTest = Invoke-ExternalCommand -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', '[Console]::In.ReadToEnd() | Out-Null; Write-Output stdin_eof') -TimeoutSec 5
if (`$stdinTest.timed_out -or -not `$stdinTest.ok) { throw 'Expected stdin-reading child to exit immediately on closed stdin' }
Write-Output 'TIMEOUT_AND_STDIN_OK'
"@
        $tRes = Invoke-SandboxCode -Sandbox $sb -Code $timeoutCode -TimeoutMs 20000
        Assert-Equal 0 $tRes.ExitCode "timeout test failed: $($tRes.Combined)"
        Assert-Match $tRes.Combined "TIMEOUT_AND_STDIN_OK" "expected TIMEOUT_AND_STDIN_OK"

        # Running browser process skips that browser's cache while clearing the non-running browser
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("browser")
        $chromeCache = Join-Path $sb.LocalAppData "Google\Chrome\User Data\Default\Cache"
        $edgeCache   = Join-Path $sb.LocalAppData "Microsoft\Edge\User Data\Default\Cache"
        New-Item -ItemType Directory -Path $chromeCache -Force | Out-Null
        New-Item -ItemType Directory -Path $edgeCache -Force | Out-Null
        $chromeFile = Join-Path $chromeCache "data_0"
        $edgeFile   = Join-Path $edgeCache "data_0"
        Set-Content -LiteralPath $chromeFile -Value "chrome-bytes" -Encoding ASCII
        Set-Content -LiteralPath $edgeFile -Value "edge-bytes" -Encoding ASCII
        (Get-Item -LiteralPath $chromeFile).LastWriteTime = (Get-Date).AddHours(-48)
        (Get-Item -LiteralPath $edgeFile).LastWriteTime   = (Get-Date).AddHours(-48)

        $appRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "browser", "-Confirm", "-Json") -ExtraEnv @{ DISK_CLEAN_MOCK_PROCESSES = "chrome" }
        Assert-Equal 0 $appRes.ExitCode "browser apply failed: $($appRes.Combined)"
        $appObj = Assert-JsonEnvelope -JsonText $appRes.Stdout -ExpectedCommand "apply" -ExpectedOk $true
        Assert-True (Test-Path -LiteralPath $chromeFile) "Chrome cache must NOT be deleted while chrome is running"
        Assert-True (-not (Test-Path -LiteralPath $edgeFile)) "Edge cache should be cleared when msedge is not running"
        $skippedPaths = @($appObj.data.skipped | ForEach-Object { $_.path })
        Assert-True ($skippedPaths -contains $chromeCache) "Chrome cache must appear in skipped list"
    }

    Invoke-TestCase "T3.3 plan_id preview snapshot and enforcement in CLI and MCP server.py" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb -EnabledChannels @("python-cache")
        $p1 = Join-Path $sb.Workspace "plan_p1\__pycache__"
        New-Item -ItemType Directory -Path $p1 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $p1 "a.pyc") -Value "aaa" -Encoding ASCII

        # Missing -PlanId with -RequirePlan must reject
        $reqMissing = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-RequirePlan", "-Json")
        Assert-True ($reqMissing.ExitCode -ne 0) "apply -RequirePlan without -PlanId must fail"
        $rmObj = Assert-JsonEnvelope -JsonText $reqMissing.Stdout -ExpectedCommand "apply" -ExpectedOk $false
        Assert-Equal "PLAN_ID_REQUIRED" $rmObj.error.code "expected PLAN_ID_REQUIRED"

        # Invalid -PlanId must reject
        $reqInvalid = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-PlanId", "plan_does_not_exist", "-Json")
        Assert-True ($reqInvalid.ExitCode -ne 0) "apply with invalid -PlanId must fail"
        $riObj = Assert-JsonEnvelope -JsonText $reqInvalid.Stdout -ExpectedCommand "apply" -ExpectedOk $false
        Assert-Equal "INVALID_PLAN_ID" $riObj.error.code "expected INVALID_PLAN_ID"

        # Preview generates plan_id
        $prevRes = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "python-cache", "-Json")
        Assert-Equal 0 $prevRes.ExitCode "preview -Json failed: $($prevRes.Combined)"
        $prevObj = Assert-JsonEnvelope -JsonText $prevRes.Stdout -ExpectedCommand "preview" -ExpectedOk $true
        $planId = [string]$prevObj.data.plan_id
        Assert-True (-not [string]::IsNullOrWhiteSpace($planId)) "preview -Json must return data.plan_id"

        # Channel mismatch must reject
        $mismatch = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "npm", "-Confirm", "-PlanId", $planId, "-Json")
        Assert-True ($mismatch.ExitCode -ne 0) "apply with mismatched channel must fail"
        $mmObj = Assert-JsonEnvelope -JsonText $mismatch.Stdout -ExpectedCommand "apply" -ExpectedOk $false
        Assert-Equal "PLAN_CHANNEL_MISMATCH" $mmObj.error.code "expected PLAN_CHANNEL_MISMATCH"

        # Add p2 AFTER preview -> applying with $planId must only touch p1, NOT p2
        $p2 = Join-Path $sb.Workspace "plan_p2\__pycache__"
        New-Item -ItemType Directory -Path $p2 -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $p2 "b.pyc") -Value "bbb" -Encoding ASCII

        $appPlan = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-PlanId", $planId, "-RequirePlan", "-Json")
        Assert-Equal 0 $appPlan.ExitCode "apply with valid plan_id failed: $($appPlan.Combined)"
        Assert-True (-not (Test-Path -LiteralPath $p1)) "previewed p1 must be quarantined"
        Assert-True (Test-Path -LiteralPath $p2) "post-preview p2 must NOT be touched when applying plan_id"

        # Expired plan_id must reject
        $planFile = Join-Path $sb.ConfigDir ("plans\" + $planId + ".json")
        $pf = Get-Content -LiteralPath $planFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $pf.expires_at = (Get-Date).AddMinutes(-5).ToString("yyyy-MM-ddTHH:mm:sszzz")
        [System.IO.File]::WriteAllText($planFile, ($pf | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        $expPlan = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "python-cache", "-Confirm", "-PlanId", $planId, "-Json")
        Assert-True ($expPlan.ExitCode -ne 0) "expired plan_id must fail"
        $epObj = Assert-JsonEnvelope -JsonText $expPlan.Stdout -ExpectedCommand "apply" -ExpectedOk $false
        Assert-Equal "PLAN_EXPIRED" $epObj.error.code "expected PLAN_EXPIRED"

        # MCP server.py enforces plan_id on apply
        $pyExe = $null
        foreach ($cand in @("python", "py", "python3")) {
            $g = Get-Command $cand -ErrorAction SilentlyContinue
            if ($g -and $g.Source -and ($g.Source -notmatch 'WindowsApps')) { $pyExe = $g.Source; break }
        }
        Assert-True ($null -ne $pyExe) "Python required for MCP T3.3 test"
        $pyScript = @"
import json, os, sys
sys.path.insert(0, os.path.dirname(r'$McpServer'))
os.environ['DISK_CLEAN_PS1'] = r'$ScriptPath'
os.environ['USERPROFILE'] = r'$($sb.UserProfile)'
os.environ['HOME'] = r'$($sb.UserProfile)'
os.environ['TEMP'] = r'$($sb.Temp)'
os.environ['TMP'] = r'$($sb.Temp)'
os.environ['LOCALAPPDATA'] = r'$($sb.LocalAppData)'
os.environ['APPDATA'] = r'$($sb.AppData)'
os.environ['DISK_CLEAN_SANDBOX'] = '1'
import server

for label, fn in [
    ('mcp_missing_plan_id', lambda: server.apply(confirm=True, channel='python-cache')),
    ('mcp_invalid_plan_id', lambda: server.apply(confirm=True, plan_id='plan_invalid_xyz', channel='python-cache')),
]:
    raised = False
    try:
        fn()
    except server.ToolError:
        raised = True
    assert raised, f'Expected ToolError for {label}'

p = json.loads(server.preview(channel='python-cache'))
pid = p['data']['plan_id']
res = json.loads(server.apply(confirm=True, plan_id=pid, channel='python-cache'))
assert res['ok'] is True
print('MCP_T33_OK')
"@
        $tmpPy = Join-Path $sb.Root "test_mcp_t33.py"
        [System.IO.File]::WriteAllText($tmpPy, $pyScript, (New-Object System.Text.UTF8Encoding($false)))
        $pyRes = & $pyExe $tmpPy 2>&1
        Assert-Equal 0 $LASTEXITCODE ("MCP T3.3 test failed: " + ($pyRes -join "`n"))
        Assert-Match ($pyRes -join "`n") "MCP_T33_OK" "expected MCP_T33_OK"
        Assert-True (-not (Test-Path -LiteralPath $p2)) "p2 should now be quarantined via MCP plan_id apply"
    }

    Invoke-TestCase "T3.4 ai-cache channel clears uv cache while keeping HuggingFace and PyTorch read-only" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb
        $uvDir = Join-Path $sb.LocalAppData "uv\cache"
        $hfDir = Join-Path $sb.UserProfile ".cache\huggingface"
        $thDir = Join-Path $sb.UserProfile ".cache\torch"
        foreach ($d in @($uvDir, $hfDir, $thDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

        $uvFile = Join-Path $uvDir "pkg.whl"
        $hfFile = Join-Path $hfDir "model.safetensors"
        $thFile = Join-Path $thDir "weights.pt"
        Set-Content -LiteralPath $uvFile -Value ("u" * 1024) -Encoding ASCII
        Set-Content -LiteralPath $hfFile -Value ("h" * 2048) -Encoding ASCII
        Set-Content -LiteralPath $thFile -Value ("t" * 2048) -Encoding ASCII
        (Get-Item -LiteralPath $uvFile).LastWriteTime = (Get-Date).AddHours(-48)

        $prev = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "ai-cache", "-Json")
        Assert-Equal 0 $prev.ExitCode "preview ai-cache failed: $($prev.Combined)"
        $pObj = Assert-JsonEnvelope -JsonText $prev.Stdout -ExpectedCommand "preview" -ExpectedOk $true
        $items = @($pObj.data.channels[0].items)
        Assert-True ($items.Count -ge 3) "ai-cache preview should list uv, huggingface, torch"

        $app = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "ai-cache", "-Confirm", "-Json") -ExtraEnv @{ DISK_CLEAN_MOCK_PROCESSES = "NONE" }
        Assert-Equal 0 $app.ExitCode "apply ai-cache failed: $($app.Combined)"
        Assert-True (-not (Test-Path -LiteralPath $uvFile)) "uv cache file should be cleared"
        Assert-True (Test-Path -LiteralPath $hfFile) "HuggingFace model cache must remain untouched (read-only)"
        Assert-True (Test-Path -LiteralPath $thFile) "PyTorch model cache must remain untouched (read-only)"
    }

    Invoke-TestCase "T3.5 docker channel reports reclaimable stats and never touches volumes" {
        param($sb)
        Write-SandboxConfig -Sandbox $sb
        $mockDir = Join-Path $sb.Root "mock_docker"
        New-Item -ItemType Directory -Path $mockDir -Force | Out-Null
        $logFile = Join-Path $sb.Root "docker_calls.log"
        $mockCmd = Join-Path $mockDir "docker.cmd"
        @"
@echo off
echo %*>> "$logFile"
if "%1"=="system" (
  echo {"Type":"Images","TotalCount":"3","Active":"1","Size":"1.5GB","Reclaimable":"500MB (33%)"}
  echo {"Type":"Containers","TotalCount":"1","Active":"1","Size":"10MB","Reclaimable":"0B (0%)"}
  echo {"Type":"Local Volumes","TotalCount":"2","Active":"0","Size":"2GB","Reclaimable":"2GB (100%)"}
  echo {"Type":"Build Cache","TotalCount":"4","Active":"0","Size":"300MB","Reclaimable":"300MB"}
  exit /b 0
)
echo Total reclaimed space: 123MB
exit /b 0
"@ | Set-Content -LiteralPath $mockCmd -Encoding ASCII

        $prev = Invoke-SandboxCli -Sandbox $sb -CliArgs @("preview", "-Channel", "docker", "-Json") -ExtraEnv @{ DISK_CLEAN_DOCKER_BIN = $mockCmd }
        Assert-Equal 0 $prev.ExitCode "preview docker failed: $($prev.Combined)"
        $pObj = Assert-JsonEnvelope -JsonText $prev.Stdout -ExpectedCommand "preview" -ExpectedOk $true
        Assert-True ($pObj.data.total_size_bytes -gt 0) "docker preview should parse reclaimable Images + Build Cache bytes"
        $imgItem = @($pObj.data.channels[0].items | Where-Object { $_.kind -match "Images|image prune" })
        Assert-Equal 1 $imgItem.Count "docker preview should include Images prune entry"
        Assert-True ($imgItem[0].size_bytes -gt 0) "docker Images reclaimable size_bytes must be > 0"
        $volItems = @($pObj.data.channels[0].items | Where-Object { $_.path -eq "docker:volumes" })
        Assert-Equal 1 $volItems.Count "docker preview should include read-only Local Volumes entry"
        Assert-Equal "report" $volItems[0].action "docker volumes must be read-only report action"

        $app = Invoke-SandboxCli -Sandbox $sb -CliArgs @("apply", "-Channel", "docker", "-Confirm", "-Json") -ExtraEnv @{ DISK_CLEAN_DOCKER_BIN = $mockCmd }
        Assert-Equal 0 $app.ExitCode "apply docker failed: $($app.Combined)"
        $calls = (Get-Content -LiteralPath $logFile -Raw)
        Assert-Match $calls "image prune -f" "docker apply must run image prune -f"
        Assert-Match $calls "builder prune -f" "docker apply must run builder prune -f"
        Assert-NotMatch $calls "--volumes|volume prune|system prune" "docker apply must NEVER prune volumes"
    }
}

Write-Host ""
Write-Host ("Summary: {0} passed, {1} failed, {2} skipped" -f $script:Passed, $script:Failed, $script:Skipped)
if ($script:Failed -gt 0) { exit 1 } else { exit 0 }
