# ag_patch

Removes the client-side "ineligible" gate from a locally installed
Antigravity client so it stops refusing to run based on a field it
reads from Google's server response.

This is **one specific, narrow patch**: a single same-length string
replacement (`ineligible` → `inexigible`) inside Antigravity's own
binaries, re-applied automatically after updates. It does **not**
include any proxying, DNS redirection, telemetry, or licensing code —
if you also need to get around an IP-based location check, that's a
separate problem (e.g. your own VPN), not something this repo does.

## What this does and does not fix

Antigravity can refuse to run for two unrelated reasons:

1. **Client-side**: the app itself decides your account/location is
   "ineligible" based on a field in the server's response, and shows
   its own error. **This is what this repo patches.**
2. **Server-side**: Google's backend rejects the API call directly
   (`403 UNSUPPORTED_LOCATION`, `400 FAILED_PRECONDITION`), regardless
   of what the client does. **No client patch can fix this** — it
   happens on servers you don't control. If you're still blocked
   after patching, this is almost certainly why.

## Install

### Linux / macOS

```bash
curl -fsSL https://raw.githubusercontent.com/chibixar/ag_patch/main/install.sh | bash
```

Or from a local clone:

```bash
git clone https://github.com/chibixar/ag_patch.git
cd ag_patch
bash install.sh
```

### Windows 11

```powershell
irm https://raw.githubusercontent.com/chibixar/ag_patch/main/install.ps1 | iex
```

Or from a local clone, in PowerShell:

```powershell
git clone https://github.com/chibixar/ag_patch.git
cd ag_patch
.\install.ps1
```

## What each installer does

| Step | Linux | macOS | Windows |
|---|---|---|---|
| Finds Antigravity | `~/.local/share/antigravity`, `/opt/antigravity`, CLI at `~/.local/bin/agy` | `/Applications/Antigravity.app`, `~/Applications/Antigravity.app` | Any `*Antigravity*` folder under `%LOCALAPPDATA%\Programs`, Program Files |
| Patches it now | ✓ | ✓ (then ad-hoc re-signs the app bundle and clears quarantine, or Gatekeeper refuses to launch it) | ✓ (stops any running Antigravity/language_server process first, since Windows locks open executables) |
| Re-patches after updates | systemd user **path** unit (fires on change) + **timer** every 30 min as a backup | launchd agent with `WatchPaths` + a 30 min interval | Scheduled Task, triggered at logon + every 30 min |
| Needs admin/sudo? | No, if installed per-user (default). `/opt` installs need one manual elevated step — see below. | No | No, if installed per-user (default, under `%LOCALAPPDATA%`). System-wide Program Files installs need Run-as-Administrator. |

If Antigravity isn't in one of the default locations, point at it manually:

```bash
# Linux/macOS
AG_DIRS="/path/to/antigravity" bash install.sh
```
```powershell
# Windows
$env:AG_DIRS = "C:\path\to\antigravity"; .\install.ps1
```

## Checking it worked

- **Linux**: `systemctl --user status ag-patch.path ag-patch.timer`, logs via `journalctl --user -u ag-patch.service`
- **macOS**: `launchctl list | grep agpatch`, logs at `~/.local/share/ag_patch/ag-patch.log`
- **Windows**: `Get-ScheduledTask -TaskName AGPatch | Get-ScheduledTaskInfo`

Any of them can also be run by hand at any time:

- Linux/macOS: `~/.local/bin/ag-patch-run.sh`
- Windows: `& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1"`

## Restoring the original binary

Every file this patches gets a sibling backup written right before each
patch (`<file>.ag-original`), so it always matches whatever version is
currently installed. To revert:

```bash
# example
cp "/path/to/language_server.ag-original" "/path/to/language_server"
```

```powershell
Copy-Item "C:\path\to\language_server.exe.ag-original" "C:\path\to\language_server.exe" -Force
```

## Uninstall

```bash
bash uninstall.sh      # Linux/macOS
```
```powershell
.\uninstall.ps1         # Windows
```

These remove the background service/scheduled task and the installed
scripts. They don't revert the patch itself — use the restore step
above for that.

## Note

- **This evades a restriction this small company puts in place on purpose.**
  Use an account you
  can afford to lose, not your primary one.

## How it works, if you're curious

Antigravity's language server reads a field named `ineligible` out of
the server's response to decide whether to show an "ineligible"
state. `patch_core.py` / `ag-patch.ps1` rewrite every literal
occurrence of that ASCII string to `inexigible` — same length, so no
other byte in the file moves. The client then never recognizes the
field it was gating on. That's the entire mechanism; nothing else in
the binary is touched.
