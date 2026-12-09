# Removes ag_patch's Scheduled Task and scripts.
#
# By default this does NOT revert the binary patch. Pass -Restore to
# also revert every patched file to its original, using the exact
# roots that were patched — this has to happen before the script that
# knows those roots (ag-patch-run.ps1) is deleted below.

param([switch]$Restore)

$ErrorActionPreference = "SilentlyContinue"

$InstallDir = Join-Path $env:LOCALAPPDATA "AGPatch"
$RunnerPath = Join-Path $InstallDir "ag-patch-run.ps1"

if ($Restore -and (Test-Path $RunnerPath)) {
    Write-Host "Restoring original binaries..."
    & $RunnerPath -Restore
    Write-Host ""
}

Unregister-ScheduledTask -TaskName "AGPatch" -Confirm:$false
Write-Host "Removed Scheduled Task: AGPatch"

Remove-Item -Recurse -Force $InstallDir
Write-Host "Removed installed scripts under %LOCALAPPDATA%\AGPatch"

if ($Restore) {
    Write-Host "ag_patch removed. Original binaries were restored (see output above)."
} else {
    Write-Host "ag_patch removed. Patched binaries were left as-is. Re-run with -Restore to revert them."
}
