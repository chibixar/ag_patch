# Automated tests for ag-patch-core.ps1.
#
# Run with:  pwsh -NoProfile -File test-patch-core.ps1
#
# No external test framework (e.g. Pester) required — plain assertions,
# so this runs anywhere pwsh does, including GitHub Actions' hosted
# runners with zero setup. Exits non-zero if any assertion fails.

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$CorePath = Join-Path $ScriptDir "ag-patch-core.ps1"

$script:TestsRun = 0
$script:TestsFailed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:TestsRun++
    if (-not $Condition) {
        $script:TestsFailed++
        Write-Host "FAIL: $Message" -ForegroundColor Red
    } else {
        Write-Host "ok:   $Message" -ForegroundColor Green
    }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    Assert-True ($Expected -eq $Actual) "$Message (expected [$Expected], got [$Actual])"
}

function New-ScratchDir {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ag_patch_pstest_" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $dir | Out-Null
    return $dir
}

function New-FakePE {
    param([string]$Path, [string]$Payload)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $bytes = [byte[]](0x4D, 0x5A) + ([byte[]](,0x00 * 50)) + [System.Text.Encoding]::ASCII.GetBytes($Payload) + ([byte[]](,0x00 * 20))
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

function Invoke-Core {
    # Hashtable splatting (@params), not array splatting (@array) — an
    # array splat binds purely positionally, so a flag-like string in
    # it is NOT recognized as a named parameter; it silently becomes a
    # positional value instead. This was caught by actually running it:
    # "-Roots" ended up as a literal value of -Roots itself rather than
    # a switch, and the real path argument was dropped entirely.
    param([string]$RootPath, [switch]$DryRunFlag, [switch]$RestoreFlag, [switch]$StatusFlag)
    $params = @{ Roots = @($RootPath) }
    if ($DryRunFlag) { $params["DryRun"] = $true }
    if ($RestoreFlag) { $params["Restore"] = $true }
    if ($StatusFlag) { $params["Status"] = $true }
    & $CorePath @params *>&1 | Out-String
}

# --- Fresh patch: same length, backup matches original, content correct ---
$dir = New-ScratchDir
$file = Join-Path $dir "language_server.exe"
New-FakePE -Path $file -Payload "ineligible_tiers and ineligible stuff"
$originalBytes = [System.IO.File]::ReadAllBytes($file)

Invoke-Core -RootPath $dir | Out-Null

$patchedBytes = [System.IO.File]::ReadAllBytes($file)
Assert-Equal $originalBytes.Length $patchedBytes.Length "fresh patch: file length unchanged"
$patchedText = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($patchedBytes)
Assert-True (-not $patchedText.Contains("ineligible")) "fresh patch: 'ineligible' no longer present"
Assert-True $patchedText.Contains("inexigible") "fresh patch: 'inexigible' now present"

$backupFile = "$file.ag-original"
Assert-True (Test-Path $backupFile) "fresh patch: backup file created"
$backupBytes = [System.IO.File]::ReadAllBytes($backupFile)
Assert-True ([System.Linq.Enumerable]::SequenceEqual($backupBytes, $originalBytes)) "fresh patch: backup matches original exactly"
Remove-Item -Recurse -Force $dir

# --- Idempotent: second run is a no-op ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
Invoke-Core -RootPath $dir | Out-Null
$out2 = Invoke-Core -RootPath $dir
Assert-True ($out2 -match "nothing to patch") "idempotent: second run reports nothing to patch"
Remove-Item -Recurse -Force $dir

# --- Single-file root (not a directory) ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
Invoke-Core -RootPath $file | Out-Null
$bytes = [System.IO.File]::ReadAllBytes($file)
$text = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($bytes)
Assert-True $text.Contains("inexigible") "single-file root: patched correctly"
Remove-Item -Recurse -Force $dir

# --- Update simulation: backup refreshes to match the new pristine version ---
$dir = New-ScratchDir
$file = Join-Path $dir "language_server.exe"
New-FakePE -Path $file -Payload "ineligible v1"
Invoke-Core -RootPath $dir | Out-Null
New-FakePE -Path $file -Payload "ineligible v2 NEWVERSION"
Invoke-Core -RootPath $dir | Out-Null
$backupBytes = [System.IO.File]::ReadAllBytes("$file.ag-original")
$backupText = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($backupBytes)
Assert-True $backupText.Contains("NEWVERSION") "update: backup reflects the fresh pre-patch version, not stale"
Remove-Item -Recurse -Force $dir

# --- Non-PE file is never touched, even if it contains the literal string ---
$dir = New-ScratchDir
$file = Join-Path $dir "readme.txt"
Set-Content -Path $file -Value "some config mentioning ineligible accounts" -Encoding ASCII
Invoke-Core -RootPath $dir | Out-Null
$content = Get-Content -Path $file -Raw
Assert-True $content.Contains("ineligible") "non-PE file: left untouched"
Remove-Item -Recurse -Force $dir

# --- Dry-run reports but does not modify ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
$before = [System.IO.File]::ReadAllBytes($file)
$out = Invoke-Core -RootPath $dir -DryRunFlag
Assert-True ($out -match "would patch") "dry-run: reports 'would patch'"
$after = [System.IO.File]::ReadAllBytes($file)
Assert-True ([System.Linq.Enumerable]::SequenceEqual($before, $after)) "dry-run: file unchanged"
Assert-True (-not (Test-Path "$file.ag-original")) "dry-run: no backup created"
Remove-Item -Recurse -Force $dir

# --- Restore: exact round trip ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible_tiers and ineligible"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
Invoke-Core -RootPath $dir -RestoreFlag | Out-Null
$restored = [System.IO.File]::ReadAllBytes($file)
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, $restored)) "restore: exact byte-for-byte round trip"
Remove-Item -Recurse -Force $dir

# --- Restore with no backup is a no-op, not an error ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "inexigible already patched, no backup exists"
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "nothing to restore") "restore: no-backup case reports nothing to restore"
Remove-Item -Recurse -Force $dir

# --- Status: reports UNPATCHED / PATCHED correctly, modifies nothing ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
$before = [System.IO.File]::ReadAllBytes($file)
$out = Invoke-Core -RootPath $dir -StatusFlag
Assert-True ($out -match "UNPATCHED") "status: reports UNPATCHED before patching"
$afterStatusCheck = [System.IO.File]::ReadAllBytes($file)
Assert-True ([System.Linq.Enumerable]::SequenceEqual($before, $afterStatusCheck)) "status: does not modify the file"

Invoke-Core -RootPath $dir | Out-Null
$out = Invoke-Core -RootPath $dir -StatusFlag
Assert-True ($out -match "PATCHED") "status: reports PATCHED after patching"
Assert-True ($out -match "backup present") "status: reports backup presence"
Remove-Item -Recurse -Force $dir

# --- Version flag ---
$out = & $CorePath -Version *>&1 | Out-String
Assert-True ($out -match "ag_patch \d+\.\d+\.\d+") "version: prints a semver-looking string"

# --- No roots given is a clean, reported error (not a crash) ---
$dir = New-ScratchDir
Push-Location $dir
try {
    & $CorePath *>&1 | Out-Null
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}
Assert-Equal 2 $exitCode "no-roots: exits with code 2"
Remove-Item -Recurse -Force $dir

Write-Host ""
Write-Host "Ran $($script:TestsRun) assertions, $($script:TestsFailed) failed." -ForegroundColor $(if ($script:TestsFailed -eq 0) { "Green" } else { "Red" })
if ($script:TestsFailed -gt 0) { exit 1 }
exit 0
