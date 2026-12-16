# Automated tests for src/ag-patch-core.ps1.
#
# Run with:  pwsh -NoProfile -File tests/test-patch-core.ps1
#
# No external test framework (e.g. Pester) required - plain assertions,
# so this runs anywhere pwsh does, including GitHub Actions' hosted
# runners with zero setup. Exits non-zero if any assertion fails.

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = Split-Path -Parent $ScriptDir
$CorePath = Join-Path (Join-Path $RepoRoot "src") "ag-patch-core.ps1"

$script:TestsRun = 0
$script:TestsFailed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:TestsRun++
    if (-not $Condition) {
        $script:TestsFailed++
        Write-Host "FAIL: $Message" -ForegroundColor Red
        Write-Host "::error::FAIL: $Message"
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

function ConvertTo-TestText {
    param([string]$Text)
    # Windows PowerShell 5.1's host wraps Write-Host output at the console
    # width before Out-String sees it, so -Width alone is not enough.
    # Collapse whitespace so exact message phrases stay matchable.
    return ($Text -replace '\s+', ' ')
}

function Invoke-Core {
    # Hashtable splatting (@params), not array splatting (@array) - an
    # array splat binds purely positionally, so a flag-like string in
    # it is NOT recognized as a named parameter; it silently becomes a
    # positional value instead. This was caught by actually running it:
    # "-Roots" ended up as a literal value of -Roots itself rather than
    # a switch, and the real path argument was dropped entirely.
    param([string]$RootPath, [switch]$DryRunFlag, [switch]$RestoreFlag, [switch]$StatusFlag, [switch]$ForceFlag, [switch]$NoKillFlag)
    $params = @{ Roots = @($RootPath) }
    if ($DryRunFlag) { $params["DryRun"] = $true }
    if ($RestoreFlag) { $params["Restore"] = $true }
    if ($StatusFlag) { $params["Status"] = $true }
    if ($ForceFlag) { $params["Force"] = $true }
    if ($NoKillFlag) { $params["NoKill"] = $true }
    $out = ConvertTo-TestText (& $CorePath @params *>&1 | Out-String -Width 4096)
    $global:LASTEXITCODE = $LASTEXITCODE
    return $out
}

# --- Fresh patch: same length, backup matches original, content correct ---
$dir = New-ScratchDir
$file = Join-Path $dir "language_server.exe"
New-FakePE -Path $file -Payload "ineligible_tiers and ineligible stuff"
$originalBytes = [System.IO.File]::ReadAllBytes($file)

Invoke-Core -RootPath $dir | Out-Null
Assert-Equal 0 $LASTEXITCODE "fresh patch: exits with code 0"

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

# --- Late install: root absent at first, binary appears later ---
$dir = New-ScratchDir
$root = Join-Path $dir "not-installed-yet"
$out = Invoke-Core -RootPath $root
Assert-True ($out -match "not found|nothing to patch") "late install: missing root is a clean no-op"
$file = Join-Path $root "language_server.exe"
New-FakePE -Path $file -Payload "ineligible"
Invoke-Core -RootPath $root | Out-Null
$bytes = [System.IO.File]::ReadAllBytes($file)
$text = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($bytes)
Assert-True $text.Contains("inexigible") "late install: binary created later is patched on next run"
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

# --- Restore recreates a binary that was deleted after patching ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible_tiers"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
Remove-Item -Force $file
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "restored original") "restore: missing target is recreated from backup"
$restored = [System.IO.File]::ReadAllBytes($file)
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, $restored)) "restore: recreated file matches original"
Assert-True (-not (Test-Path "$file.ag-patched")) "restore: recreated file clears the sidecar"
Remove-Item -Recurse -Force $dir

# --- Stale backup: restore refuses after the binary changed post-patch ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
Invoke-Core -RootPath $dir | Out-Null
New-FakePE -Path $file -Payload "ineligible v2 NEWVERSION"
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "refusing to restore") "stale restore: refused, not silently applied"
Assert-Equal 3 $LASTEXITCODE "stale restore: exits with code 3"
Assert-True ($out -match "restore incomplete") "stale restore: summary reports an incomplete restore"
$text = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString([System.IO.File]::ReadAllBytes($file))
Assert-True $text.Contains("NEWVERSION") "stale restore: newer vendor binary left intact"

# --- -Force overrides the stale-backup guard ---
$out = Invoke-Core -RootPath $dir -RestoreFlag -ForceFlag
Assert-True ($out -match "restored original") "force restore: overrides the guard"
$text = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString([System.IO.File]::ReadAllBytes($file))
Assert-True $text.Contains("v1") "force restore: original v1 restored"
Assert-True (-not (Test-Path "$file.ag-patched")) "force restore: sidecar removed"
Remove-Item -Recurse -Force $dir

# --- A second restore is idempotent, not a stale-backup refusal ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "restored original") "repeat restore: first restore succeeds"
Assert-Equal 0 $LASTEXITCODE "repeat restore: first restore exits 0"
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "already restored") "repeat restore: repeat is an idempotent success"
Assert-Equal 0 $LASTEXITCODE "repeat restore: repeat exits 0, not 3"
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, [System.IO.File]::ReadAllBytes($file))) "repeat restore: file still matches original"
Assert-True (-not (Test-Path "$file.ag-patched")) "repeat restore: sidecar remains absent"
Remove-Item -Recurse -Force $dir

# --- Restore after a manual backup copy is not refused ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
Copy-Item -Force "$file.ag-original" $file
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "already restored") "manual restore: already-restored file is recognized"
Assert-Equal 0 $LASTEXITCODE "manual restore: exits 0, not 3"
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, [System.IO.File]::ReadAllBytes($file))) "manual restore: file matches original"
Assert-True (-not (Test-Path "$file.ag-patched")) "manual restore: sidecar removed"
Remove-Item -Recurse -Force $dir

# --- An explicit backup file root is never patched ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
Invoke-Core -RootPath $dir | Out-Null
$backup = "$file.ag-original"
$backupBefore = [System.IO.File]::ReadAllBytes($backup)
Invoke-Core -RootPath $backup | Out-Null
Assert-True ([System.Linq.Enumerable]::SequenceEqual($backupBefore, [System.IO.File]::ReadAllBytes($backup))) "file-root: explicit backup is not patched"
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

# --- Status: UNKNOWN when a PE has neither marker (e.g. vendor renamed it) ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "some other field name"
$out = Invoke-Core -RootPath $dir -StatusFlag
Assert-True ($out -match "UNKNOWN") "status: reports UNKNOWN when neither marker is present"
Assert-True ($out -match "renamed the field") "status: warns that the vendor may have renamed the field"
Remove-Item -Recurse -Force $dir

# --- -NoKill: patching still works with process-stopping disabled ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
Invoke-Core -RootPath $dir -NoKillFlag | Out-Null
$bytes = [System.IO.File]::ReadAllBytes($file)
$text = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($bytes)
Assert-True $text.Contains("inexigible") "-NoKill: patching still succeeds"
Remove-Item -Recurse -Force $dir

# --- Legacy restore (no sidecar): a legacy-patched binary still restores ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
Remove-Item -Force "$file.ag-patched"
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "restored original") "legacy restore: patched binary with no sidecar restores"
Assert-Equal 0 $LASTEXITCODE "legacy restore: exits 0"
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, [System.IO.File]::ReadAllBytes($file))) "legacy restore: exact original bytes"
Remove-Item -Recurse -Force $dir

# --- Legacy restore (no sidecar): refuses a binary that is no longer recognizable ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
$original = [System.IO.File]::ReadAllBytes($file)
Invoke-Core -RootPath $dir | Out-Null
Remove-Item -Force "$file.ag-patched"
New-FakePE -Path $file -Payload "some other field name"
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "current file does not look patched") "legacy restore: refuses unknown binary"
Assert-Equal 3 $LASTEXITCODE "legacy restore: unknown binary exits with code 3"
$out = Invoke-Core -RootPath $dir -RestoreFlag -ForceFlag
Assert-True ($out -match "restored original") "legacy restore: -Force overrides the refusal"
Assert-True ([System.Linq.Enumerable]::SequenceEqual($original, [System.IO.File]::ReadAllBytes($file))) "legacy restore: -Force restores the original"
Remove-Item -Recurse -Force $dir

# --- Legacy restore (no sidecar): refuses a non-PE target instead of clobbering it ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible v1"
Invoke-Core -RootPath $dir | Out-Null
Remove-Item -Force "$file.ag-patched"
Set-Content -Path $file -Value "inexigible but not a PE file" -Encoding ASCII
$out = Invoke-Core -RootPath $dir -RestoreFlag
Assert-True ($out -match "not a recognized binary") "legacy restore: refuses a non-PE target"
Assert-Equal 3 $LASTEXITCODE "legacy restore: non-PE target exits with code 3"
$text = Get-Content -Path $file -Raw
Assert-True $text.Contains("not a PE file") "legacy restore: non-PE target left untouched"
Remove-Item -Recurse -Force $dir

# --- Overlapping roots (directory + file inside it) are processed once ---
$dir = New-ScratchDir
$file = Join-Path $dir "agy.exe"
New-FakePE -Path $file -Payload "ineligible"
$out = ConvertTo-TestText (& $CorePath -Roots @($dir, $file) *>&1 | Out-String -Width 4096)
Assert-True ($out -match "patched 1 file") "overlap: patch counts the file once"
$out = ConvertTo-TestText (& $CorePath -Roots @($dir, $file) -Restore *>&1 | Out-String -Width 4096)
Assert-True ($out -match "restored 1 file") "overlap: restore counts the file once"
Remove-Item -Recurse -Force $dir

# --- Paths containing wildcard characters ([ ]) are handled literally ---
$dir = New-ScratchDir
$weird = Join-Path $dir "dir [bracket]"
[System.IO.Directory]::CreateDirectory($weird) | Out-Null
$file = Join-Path $weird "agy.exe"
$bytes = [byte[]](0x4D, 0x5A) + ([byte[]](,0x00 * 50)) + [System.Text.Encoding]::ASCII.GetBytes("ineligible") + ([byte[]](,0x00 * 20))
[System.IO.File]::WriteAllBytes($file, $bytes)
$out = Invoke-Core -RootPath $weird
Assert-True ($out -match "patched 1") "bracket path: patched"
$out = Invoke-Core -RootPath $weird -StatusFlag
Assert-True ($out -match "PATCHED") "bracket path: status finds it"
$out = Invoke-Core -RootPath $weird -RestoreFlag
Assert-True ($out -match "restored original") "bracket path: restore works"
Remove-Item -Recurse -Force -LiteralPath $dir

# --- Version flag ---
$out = ConvertTo-TestText (& $CorePath -Version *>&1 | Out-String -Width 4096)
Assert-True ($out -match "ag_patch \d+\.\d+\.\d+") "version: prints a semver-looking string"

# --- No roots given at all ($Roots is $null) is a usage error ---
$dir = New-ScratchDir
Push-Location $dir
try {
    & $CorePath *>&1 | Out-Null
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}
Assert-Equal 2 $exitCode "no-roots (null): exits with code 2"
Remove-Item -Recurse -Force $dir

# --- -Roots explicitly an empty array is NOT an error (legitimate
#     "nothing installed yet" state, e.g. from the generated runner) ---
$out = ConvertTo-TestText (& $CorePath -Roots @() *>&1 | Out-String -Width 4096)
$exitCode = $LASTEXITCODE
Assert-Equal 0 $exitCode "no-roots (empty array): exits with code 0, not an error"
Assert-True ($out -match "not found") "no-roots (empty array): reported as INFO, not usage error"

Write-Host ""
Write-Host "Ran $($script:TestsRun) assertions, $($script:TestsFailed) failed." -ForegroundColor $(if ($script:TestsFailed -eq 0) { "Green" } else { "Red" })
if ($script:TestsFailed -gt 0) { exit 1 }
exit 0
