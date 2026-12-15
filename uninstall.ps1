# Removes ag_patch's Scheduled Task and scripts.
#
# By default this does NOT revert the binary patch. Pass -Restore to
# also revert every patched file to its original, using the exact
# roots that were patched - this has to happen before the script that
# knows those roots (ag-patch-run.ps1) is deleted below.

param([switch]$Restore, [switch]$Force)

$ErrorActionPreference = "SilentlyContinue"

$InstallDir = Join-Path $env:LOCALAPPDATA "AGPatch"
$RunnerPath = Join-Path $InstallDir "ag-patch-run.ps1"

# Disable the Scheduled Task FIRST: a run that fires during the restore
# below would otherwise re-patch the files we just reverted. Stop a running
# instance too; Unregister-ScheduledTask does not terminate one.
Stop-ScheduledTask -TaskName "AGPatch" -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName "AGPatch" -Confirm:$false
# Always try the schtasks fallback too. Get-ScheduledTask can return
# nothing on the same accounts where Unregister-ScheduledTask is denied,
# so using it as the gate left the task behind; /Delete is idempotent.
schtasks.exe /Delete /TN "AGPatch" /F 2>$null | Out-Null
Start-Sleep -Milliseconds 500
Write-Host "Removed Scheduled Task: AGPatch"

$RestoreExit = 0
if ($Restore) {
    if (Test-Path -LiteralPath $RunnerPath) {
        Write-Host "Restoring original binaries..."
        $global:LASTEXITCODE = 0
        try {
            if ($Force) {
                & $RunnerPath -Restore -Force
            } else {
                & $RunnerPath -Restore
            }
            $RestoreExit = $LASTEXITCODE
        } catch {
            Write-Host "Restore runner failed: $($_.Exception.Message)"
            $RestoreExit = 1
        }
        # A runner that failed to load/parse never sets an exit code; do not
        # mistake that for a successful restore.
        if ($null -eq $RestoreExit) { $RestoreExit = 1 }
        Write-Host ""
    } else {
        Write-Host "Installed runner not found; cannot perform an automatic restore."
        $RestoreExit = 1
    }
}

# Retry briefly: Windows/Defender can keep a just-closed script or log
# handle open for a moment even after the runner has exited.
for ($i = 0; $i -lt 3; $i++) {
    Remove-Item -Recurse -Force -LiteralPath $InstallDir -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $InstallDir)) { break }
    Start-Sleep -Milliseconds 500
}
if (Test-Path -LiteralPath $InstallDir) {
    Write-Host "Warning: could not fully remove %LOCALAPPDATA%\AGPatch (files may be in use)."
} else {
    Write-Host "Removed installed scripts under %LOCALAPPDATA%\AGPatch"
}

if ($Restore) {
    if ($RestoreExit -eq 0) {
        Write-Host "ag_patch removed. Restore pass completed (see output above)."
    } else {
        Write-Host "ag_patch removed, but some binaries were not restored (see WARN lines above)."
        Write-Host "Their .ag-original backups remain next to the binaries;"
        Write-Host "reinstall and run -Restore -Force to overwrite a newer vendor build."
    }
} else {
    Write-Host "ag_patch removed. Patched binaries were left as-is. Re-run with -Restore to revert them."
}

# Propagate the restore outcome: 3 when any file was refused or failed, 0
# otherwise. Callers must be able to tell an incomplete restore from success.
exit $RestoreExit
