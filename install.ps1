# ag_patch installer — Windows 11
#
# Run directly from a clone:
#   pwsh -File install.ps1        (or just: .\install.ps1)
#
# Or as a one-liner once this repo is pushed to GitHub:
#   irm https://raw.githubusercontent.com/chibixar/ag_patch/main/install.ps1 | iex
#
# What this does:
#   1. Installs a small patcher script under %LOCALAPPDATA%\AGPatch.
#   2. Runs an initial patch pass against Antigravity's usual per-user
#      install locations.
#   3. Registers a Scheduled Task that re-runs the patch at logon and
#      every 30 minutes, so future Antigravity updates are re-patched
#      automatically.
#
# No admin rights are needed as long as Antigravity is installed
# per-user (the default, under %LOCALAPPDATA%\Programs). If it's
# installed system-wide under Program Files instead, see the README.

$ErrorActionPreference = "Stop"

$InstallDir = Join-Path $env:LOCALAPPDATA "AGPatch"
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

Write-Host "== ag_patch installer (Windows) =="

# --- The actual patcher, written out as its own script ---------------------
# Kept in a separate file (rather than inlined in the Scheduled Task action)
# so it's easy to read, diff, and re-run by hand.

$PatcherPath = Join-Path $InstallDir "ag-patch.ps1"

$PatcherScript = @'
# ag_patch core patcher (Windows)
#
# Finds Antigravity's client binaries under the given root directories
# and rewrites the ASCII field name "ineligible" to "inexigible" (same
# length, so file size and every other byte offset stay untouched).
# That field is what the client uses to decide whether to show an
# "account/location ineligible" state; renaming it removes the
# client-side gate.
#
# This does NOT touch networking, proxies, DNS, telemetry or licensing.
# It never makes a network request itself.
#
# Usage:
#   ag-patch-core.ps1 -Roots <paths>              patch (default)
#   ag-patch-core.ps1 -Roots <paths> -DryRun       report only, no writes
#   ag-patch-core.ps1 -Roots <paths> -Restore      restore from .ag-original
#   ag-patch-core.ps1 -Roots <paths> -Status       report state, no writes
#   ag-patch-core.ps1 -Version                     print version and exit
#
# Deliberately NOT colorized: this script's real-world output is almost
# always captured via `*>&1 | Tee-Object` (see ag-patch-run.ps1), and
# [Console]::IsOutputRedirected does not reliably detect that — it
# reflects the OS-level console handle, which Tee-Object's in-process
# pipeline never touches. Verified concretely (not assumed): running a
# script through a real pty, piped through `*>&1 | Tee-Object`, still
# reports IsOutputRedirected = False. Colorizing based on that signal
# would leak ANSI escape codes into the log file in the single most
# common real-world invocation path. Unlike Unix (where isatty() does
# correctly reflect `| tee`), there's no reliable signal here, so this
# script stays plain text rather than risk it.

param(
    [string[]]$Roots,
    [switch]$DryRun,
    [switch]$Restore,
    [switch]$Status,
    [switch]$Version
)

$AgPatchVersion = "2.0.0"
if ($Version) {
    Write-Host "ag_patch $AgPatchVersion"
    exit 0
}

$Needle = "ineligible"
$Replacement = "inexigible"
$Encoding = [System.Text.Encoding]::GetEncoding("ISO-8859-1")  # 1 byte <-> 1 char, lossless round-trip

function Write-Log {
    # Every line is timestamped and leveled, since this runs unattended
    # from the Scheduled Task most of the time — the only record of
    # what happened is whatever got written to the log file.
    param([string]$Level, [string]$Message)
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$ts] [$Level] $Message"
}

function Stop-AntigravityProcesses {
    # Windows locks an executable while it's running; patching in place
    # requires it to be closed first. Not called for -Status/-Restore,
    # which don't need it (restore still benefits from it, so it is
    # called there too — see bottom of script).
    $names = @("Antigravity", "Antigravity IDE", "language_server", "agy")
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Kill(); $_.WaitForExit(3000) } catch {}
        }
    }
}

function Test-LooksLikePE {
    param([byte[]]$Bytes)
    return ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0x4D -and $Bytes[1] -eq 0x5A)
}

function Get-CandidateFiles {
    # Mirrors patch_core.py's iter_candidate_files: a root may be a
    # single file (the CLI binary passed directly) or a directory to
    # recurse into; backup/temp files are never yielded.
    param([string]$Root)
    if (-not (Test-Path $Root)) { return @() }
    $item = Get-Item $Root
    if ($item.PSIsContainer) {
        return Get-ChildItem -Path $Root -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { -not ($_.Name.EndsWith(".ag-original") -or $_.Name.EndsWith(".ag-patch.tmp") -or $_.Name.EndsWith(".ag-restore.tmp")) } |
            ForEach-Object { $_.FullName }
    } else {
        return @($item.FullName)
    }
}

function Invoke-PatchFile {
    param([string]$Path, [bool]$IsDryRun)

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $false  # unreadable (permissions, in-use, etc.) — skip quietly
    }

    if (-not (Test-LooksLikePE $bytes)) {
        return $false
    }

    $text = $Encoding.GetString($bytes)
    $count = ([regex]::Matches($text, [regex]::Escape($Needle))).Count
    if ($count -eq 0) {
        return $false  # already patched, or nothing to do
    }

    if ($IsDryRun) {
        Write-Log "INFO" "would patch $count occurrence(s): $Path"
        return $true
    }

    $backup = "$Path.ag-original"
    try {
        [System.IO.File]::WriteAllBytes($backup, $bytes)
    } catch {
        Write-Log "WARN" "skip: $Path`: cannot write backup: $($_.Exception.Message)"
        return $false
    }

    $newText = $text.Replace($Needle, $Replacement)
    $newBytes = $Encoding.GetBytes($newText)

    $tmp = "$Path.ag-patch.tmp"
    try {
        [System.IO.File]::WriteAllBytes($tmp, $newBytes)
        Move-Item -Force -Path $tmp -Destination $Path
    } catch {
        Write-Log "WARN" "skip: $Path`: write failed, file may still be running: $($_.Exception.Message)"
        Remove-Item -Force -ErrorAction SilentlyContinue $tmp
        return $false
    }

    Write-Log "INFO" "patched $count occurrence(s): $Path"
    return $true
}

function Invoke-RestoreFile {
    param([string]$Path)

    $backup = "$Path.ag-original"
    if (-not (Test-Path $backup)) {
        return $false
    }

    try {
        $data = [System.IO.File]::ReadAllBytes($backup)
    } catch {
        Write-Log "WARN" "skip restore: $backup`: cannot read backup: $($_.Exception.Message)"
        return $false
    }

    $tmp = "$Path.ag-restore.tmp"
    try {
        [System.IO.File]::WriteAllBytes($tmp, $data)
        Move-Item -Force -Path $tmp -Destination $Path
    } catch {
        Write-Log "WARN" "skip restore: $Path`: $($_.Exception.Message)"
        Remove-Item -Force -ErrorAction SilentlyContinue $tmp
        return $false
    }

    Write-Log "INFO" "restored original: $Path"
    return $true
}

function Get-FileStatus {
    param([string]$Path)

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $null
    }
    if (-not (Test-LooksLikePE $bytes)) {
        return $null
    }

    $text = $Encoding.GetString($bytes)
    if ($text.Contains($Needle)) {
        $state = "UNPATCHED"
    } elseif ($text.Contains($Replacement)) {
        $state = "PATCHED"
    } else {
        $state = "UNKNOWN"
    }

    return [PSCustomObject]@{
        Path   = $Path
        State  = $state
        Backup = Test-Path "$Path.ag-original"
    }
}

if (-not $Roots -or $Roots.Count -eq 0) {
    Write-Log "ERROR" "usage: ag-patch-core.ps1 [-DryRun] [-Restore] [-Status] -Roots <paths>"
    exit 2
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

if ($Status) {
    $results = @()
    foreach ($root in $Roots) {
        foreach ($f in (Get-CandidateFiles -Root $root)) {
            $s = Get-FileStatus -Path $f
            if ($s) { $results += $s }
        }
    }
    foreach ($s in $results) {
        $backupNote = if ($s.Backup) { "(backup present)" } else { "(no backup)" }
        Write-Log "INFO" ("{0,-9} {1,-17} {2}" -f $s.State, $backupNote, $s.Path)
    }
    $patchedN = ($results | Where-Object { $_.State -eq "PATCHED" }).Count
    $unpatchedN = ($results | Where-Object { $_.State -eq "UNPATCHED" }).Count
    $elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
    Write-Log "INFO" "status: $patchedN patched, $unpatchedN unpatched ($($results.Count) binaries checked) [${elapsedSec}s]"
    exit 0
}

if ($Restore) {
    Stop-AntigravityProcesses
    Start-Sleep -Milliseconds 500
    $restoredCount = 0
    foreach ($root in $Roots) {
        foreach ($f in (Get-CandidateFiles -Root $root)) {
            if (Invoke-RestoreFile -Path $f) { $restoredCount++ }
        }
    }
    $elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
    if ($restoredCount -eq 0) {
        Write-Log "INFO" "nothing to restore (no backups found) [${elapsedSec}s]"
    } else {
        Write-Log "INFO" "done: restored $restoredCount file(s) in ${elapsedSec}s"
    }
    exit 0
}

if (-not $DryRun) {
    Stop-AntigravityProcesses
    Start-Sleep -Milliseconds 500  # give the OS a moment to release file handles
}

$patchedCount = 0
$foundAnyPath = $false
foreach ($root in $Roots) {
    $files = Get-CandidateFiles -Root $root
    if ($files.Count -gt 0 -or (Test-Path $root)) { $foundAnyPath = $true }
    foreach ($f in $files) {
        if (Invoke-PatchFile -Path $f -IsDryRun:$DryRun) { $patchedCount++ }
    }
}
$elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
$verb = if ($DryRun) { "would patch" } else { "patched" }

if (-not $foundAnyPath) {
    Write-Log "INFO" "Antigravity not found under any of the given roots"
} elseif ($patchedCount -eq 0) {
    Write-Log "INFO" "nothing to patch (already patched, or no matching binaries found) [${elapsedSec}s]"
} else {
    Write-Log "INFO" "done: $verb $patchedCount file(s) in ${elapsedSec}s"
}
'@

Set-Content -Path $PatcherPath -Value $PatcherScript -Encoding UTF8

# --- Where Antigravity normally lives on Windows ----------------------------

$DefaultRoots = @()
$progDirs = @(
    (Join-Path $env:LOCALAPPDATA "Programs"),
    $env:ProgramFiles,
    ${env:ProgramFiles(x86)}
)
foreach ($base in $progDirs) {
    if ($base -and (Test-Path $base)) {
        Get-ChildItem -Path $base -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "*ntigrav*" } |
            ForEach-Object { $DefaultRoots += $_.FullName }
    }
}

# User-extendable: $env:AG_DIRS = "C:\custom\path;D:\another" before running
if ($env:AG_DIRS) {
    $DefaultRoots += $env:AG_DIRS -split ";"
}

if ($DefaultRoots.Count -eq 0) {
    Write-Host "Antigravity wasn't found in the usual per-user or system locations."
    Write-Host 'If it is installed somewhere else, re-run with e.g.:'
    Write-Host '  $env:AG_DIRS = "C:\path\to\antigravity"; .\install.ps1'
    Write-Host "Continuing to set up the Scheduled Task anyway — it will pick"
    Write-Host "it up automatically later if the path is added to AG_DIRS."
}

# Save the resolved roots so the Scheduled Task always uses the same list
$RootsFile = Join-Path $InstallDir "roots.json"
$DefaultRoots | ConvertTo-Json | Set-Content -Path $RootsFile -Encoding UTF8

# The Scheduled Task runs hidden with no console — without this, there is
# no record anywhere of whether a background re-patch ever ran, or what
# it found. Rotated by line count so the log never grows unbounded.
$LogPath = Join-Path $InstallDir "ag-patch.log"
$MaxLogBytes = 1048576  # 1 MiB

$RunnerPath = Join-Path $InstallDir "ag-patch-run.ps1"
Set-Content -Path $RunnerPath -Encoding UTF8 -Value @"
# Supports: ag-patch-run.ps1 [-DryRun] [-Restore] [-Status]
# Forwarded to the core patcher by building a hashtable and splatting
# it (@coreParams) — array splatting binds purely positionally and
# would NOT recognize -DryRun/-Restore/-Status as named switches at
# all (confirmed by direct testing), so this is not a style choice.
param([switch]`$DryRun, [switch]`$Restore, [switch]`$Status)

`$LogPath = '$LogPath'
if ((Test-Path `$LogPath) -and (Get-Item `$LogPath).Length -gt $MaxLogBytes) {
    `$tail = Get-Content -Path `$LogPath -Tail 500
    Set-Content -Path `$LogPath -Value `$tail -Encoding UTF8
}

`$roots = Get-Content -Raw -Path '$RootsFile' | ConvertFrom-Json
`$coreParams = @{ Roots = `$roots }
if (`$DryRun)  { `$coreParams["DryRun"]  = `$true }
if (`$Restore) { `$coreParams["Restore"] = `$true }
if (`$Status)  { `$coreParams["Status"]  = `$true }

# *>&1 merges ALL streams (Write-Host/Write-Warning included — these are
# NOT the success stream in modern PowerShell) into the one stream
# Tee-Object actually captures. Without it, the log file stays empty
# while output still appears to work fine on screen.
& '$PatcherPath' @coreParams *>&1 | Tee-Object -FilePath `$LogPath -Append
"@

Write-Host ""
Write-Host "Running initial patch pass..."
& $RunnerPath
Write-Host ""
Write-Host "Log file: $LogPath"

# --- Scheduled Task for auto re-patch ---------------------------------------

$TaskName = "AGPatch"
$Action = New-ScheduledTaskAction -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$RunnerPath`""
$LogonTrigger = New-ScheduledTaskTrigger -AtLogOn
$IntervalTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date) `
    -RepetitionInterval (New-TimeSpan -Minutes 30) `
    -RepetitionDuration (New-TimeSpan -Days 3650)
$Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $Action `
    -Trigger $LogonTrigger, $IntervalTrigger -Settings $Settings `
    -Description "Re-applies the Antigravity ineligible-field patch" `
    -Force | Out-Null

Write-Host ""
Write-Host "Registered Scheduled Task: $TaskName"
Write-Host "It re-patches at every logon and every 30 minutes."
Write-Host "Check status:  Get-ScheduledTask -TaskName AGPatch | Get-ScheduledTaskInfo"
Write-Host "Run by hand:   & `"$RunnerPath`""
Write-Host "Check the log: Get-Content `"$LogPath`" -Tail 20"
Write-Host ""
Write-Host "Done."
