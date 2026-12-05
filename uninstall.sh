#!/usr/bin/env bash
# Removes ag_patch's background service and scripts.
# Does NOT revert the binary patch — see README "Restoring the original
# binary" if you want Antigravity back to its unpatched state.

set -uo pipefail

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
echo "Patched binaries were left as-is."
