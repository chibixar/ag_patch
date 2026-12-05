# Removes ag_patch's Scheduled Task and scripts.
# Does NOT revert the binary patch — see README "Restoring the original
# binary" if you want Antigravity back to its unpatched state.

$ErrorActionPreference = "SilentlyContinue"

Unregister-ScheduledTask -TaskName "AGPatch" -Confirm:$false
Write-Host "Removed Scheduled Task: AGPatch"

Remove-Item -Recurse -Force (Join-Path $env:LOCALAPPDATA "AGPatch")
Write-Host "Removed installed scripts under %LOCALAPPDATA%\AGPatch"

Write-Host "ag_patch removed. Patched binaries were left as-is."
