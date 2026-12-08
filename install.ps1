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

param(
    [string[]]$Roots
)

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
    # requires it to be closed first.
    $names = @("Antigravity", "Antigravity IDE", "language_server", "agy")
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Kill(); $_.WaitForExit(3000) } catch {}
        }
    }
}

function Patch-File {
    param([string]$Path)

    if ($Path.EndsWith(".ag-original") -or $Path.EndsWith(".ag-patch.tmp")) {
        return $false
    }

    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    } catch {
        return $false  # unreadable (permissions, in-use, etc.) — skip quietly
    }

    if ($bytes.Length -lt 2 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        return $false  # not a PE binary (no "MZ" header)
    }

    $text = $Encoding.GetString($bytes)
    $count = ([regex]::Matches($text, [regex]::Escape($Needle))).Count
    if ($count -eq 0) {
        return $false  # already patched, or nothing to do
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

Stop-AntigravityProcesses
Start-Sleep -Milliseconds 500  # give the OS a moment to release file handles

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$patchedCount = 0
$foundAnyPath = $false
foreach ($root in $Roots) {
    if (-not (Test-Path $root)) { continue }
    $foundAnyPath = $true
    $item = Get-Item $root
    if ($item.PSIsContainer) {
        Get-ChildItem -Path $root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            if (Patch-File -Path $_.FullName) { $patchedCount++ }
        }
    } else {
        if (Patch-File -Path $item.FullName) { $patchedCount++ }
    }
}
$stopwatch.Stop()
$elapsedSec = [math]::Round($stopwatch.Elapsed.TotalSeconds, 2)

if (-not $foundAnyPath) {
    Write-Log "INFO" "Antigravity not found under any of the given roots"
} elseif ($patchedCount -eq 0) {
    Write-Log "INFO" "nothing to patch (already patched, or no matching binaries found) [${elapsedSec}s]"
} else {
    Write-Log "INFO" "done: patched $patchedCount file(s) in ${elapsedSec}s"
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
`$LogPath = '$LogPath'
if ((Test-Path `$LogPath) -and (Get-Item `$LogPath).Length -gt $MaxLogBytes) {
    `$tail = Get-Content -Path `$LogPath -Tail 500
    Set-Content -Path `$LogPath -Value `$tail -Encoding UTF8
}

`$roots = Get-Content -Raw -Path '$RootsFile' | ConvertFrom-Json
# *>&1 merges ALL streams (Write-Host/Write-Warning included — these are
# NOT the success stream in modern PowerShell) into the one stream
# Tee-Object actually captures. Without it, the log file stays empty
# while output still appears to work fine on screen.
& '$PatcherPath' -Roots `$roots *>&1 | Tee-Object -FilePath `$LogPath -Append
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
