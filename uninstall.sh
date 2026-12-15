#!/usr/bin/env bash
# Removes ag_patch's background service and scripts.
#
# By default this does NOT revert the binary patch. Pass --restore to
# also revert every patched file to its original, using the exact
# roots that were patched — this has to happen before the script that
# knows those roots (ag-patch-run.sh) is deleted below.

set -uo pipefail

RESTORE=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --restore) RESTORE=1 ;;
    --force)   FORCE=1 ;;
  esac
done

OS="$(uname -s)"

# Disable the background mechanism FIRST: a timer/watch that happens to
# fire during the restore below would otherwise re-patch the files we
# just reverted.
if [ "$OS" = "Darwin" ]; then
  PLIST_PATH="$HOME/Library/LaunchAgents/com.agpatch.patch.plist"
  # bootout mirrors the bootstrap used by install.sh; unload is the
  # fallback for older launchd sessions that don't accept the modern
  # domain-target form.
  launchctl bootout "gui/$(id -u)/com.agpatch.patch" >/dev/null 2>&1 \
    || launchctl unload "$PLIST_PATH" >/dev/null 2>&1
  rm -f "$PLIST_PATH"
  echo "Unloaded and removed launchd agent."
else
  if command -v systemctl >/dev/null 2>&1; then
    # Stop new triggers first, then any already-running oneshot: disabling
    # the path/timer units does not interrupt a service that is in flight.
    systemctl --user disable --now ag-patch.path ag-patch.timer >/dev/null 2>&1
    systemctl --user stop ag-patch.service >/dev/null 2>&1
  fi
  rm -f "$HOME/.config/systemd/user/ag-patch.service"
  rm -f "$HOME/.config/systemd/user/ag-patch.path"
  rm -f "$HOME/.config/systemd/user/ag-patch.timer"
  command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload
  echo "Disabled and removed systemd user units."
fi

RESTORE_STATUS=0
RUNNER="$HOME/.local/bin/ag-patch-run.sh"
if [ "$RESTORE" = "1" ]; then
  if [ -f "$RUNNER" ]; then
    echo "Restoring original binaries..."
    if [ "$FORCE" = "1" ]; then
      bash "$RUNNER" --restore --force
    else
      bash "$RUNNER" --restore
    fi
    RESTORE_STATUS=$?
    echo
  else
    echo "Installed runner not found; cannot perform an automatic restore."
    RESTORE_STATUS=1
  fi
fi

rm -f "$RUNNER"
rm -rf "$HOME/.local/share/ag_patch"

echo "ag_patch scripts and background service removed."
if [ "$RESTORE" = "1" ]; then
  if [ "$RESTORE_STATUS" = "0" ]; then
    echo "Restore pass completed (see output above)."
  else
    echo "Some binaries were not restored (see WARN lines above)."
    echo "Their .ag-original backups remain next to the binaries;"
    echo "reinstall and run --restore --force to overwrite a newer vendor build."
  fi
else
  echo "Patched binaries were left as-is. Re-run with --restore to revert them."
fi

# Propagate the restore outcome: 3 when any file was refused or failed, 0
# otherwise. Callers must be able to tell an incomplete restore from success.
exit "$RESTORE_STATUS"
