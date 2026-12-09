#!/usr/bin/env bash
# Removes ag_patch's background service and scripts.
#
# By default this does NOT revert the binary patch. Pass --restore to
# also revert every patched file to its original, using the exact
# roots that were patched — this has to happen before the script that
# knows those roots (ag-patch-run.sh) is deleted below.

set -uo pipefail

RESTORE=0
for arg in "$@"; do
  [ "$arg" = "--restore" ] && RESTORE=1
done

if [ "$RESTORE" = "1" ] && [ -x "$HOME/.local/bin/ag-patch-run.sh" ]; then
  echo "Restoring original binaries..."
  "$HOME/.local/bin/ag-patch-run.sh" --restore || true
  echo
fi

OS="$(uname -s)"

if [ "$OS" = "Darwin" ]; then
  PLIST_PATH="$HOME/Library/LaunchAgents/com.agpatch.patch.plist"
  launchctl unload "$PLIST_PATH" >/dev/null 2>&1
  rm -f "$PLIST_PATH"
  echo "Unloaded and removed launchd agent."
else
  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now ag-patch.path ag-patch.timer >/dev/null 2>&1
  fi
  rm -f "$HOME/.config/systemd/user/ag-patch.service"
  rm -f "$HOME/.config/systemd/user/ag-patch.path"
  rm -f "$HOME/.config/systemd/user/ag-patch.timer"
  command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload
  echo "Disabled and removed systemd user units."
fi

rm -f "$HOME/.local/bin/ag-patch-run.sh"
rm -rf "$HOME/.local/share/ag_patch"

echo "ag_patch scripts and background service removed."
if [ "$RESTORE" = "1" ]; then
  echo "Original binaries were restored (see output above)."
else
  echo "Patched binaries were left as-is. Re-run with --restore to revert them."
fi
