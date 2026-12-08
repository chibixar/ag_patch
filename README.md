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

> The one-liners above only work once `https://github.com/chibixar/ag_patch`
> actually exists as a **public** repo (or a private one with a token
> embedded in the URL). If you'd rather not publish it, just use the
> local-clone commands — they do the exact same thing.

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

Every run — the initial one, and every background re-patch after it —
is logged with a timestamp and level (`INFO`/`WARN`/`ERROR`) to the
same plain-text log file, on all three platforms, auto-rotated (kept
to roughly the last 500 lines) so it never grows unbounded:

- **Linux**: `~/.local/share/ag_patch/ag-patch.log`, plus `journalctl --user -u ag-patch.service` for the service's own start/stop events. Service status: `systemctl --user status ag-patch.path ag-patch.timer`
- **macOS**: `~/.local/share/ag_patch/ag-patch.log`. Agent status: `launchctl list | grep agpatch`
- **Windows**: `%LOCALAPPDATA%\AGPatch\ag-patch.log`. Task status: `Get-ScheduledTask -TaskName AGPatch | Get-ScheduledTaskInfo`

A line like `[2026-12-08 10:41:58] [INFO] patched 1 occurrence(s): ...`
means it worked; `[WARN]` means it found something but couldn't write
(e.g. the macOS App Management permission, or a file still in use) —
the message explains why and what to do about it.

Any of them can also be run by hand at any time, which prints the same
leveled lines to the screen as well as the log file:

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

## macOS-specific notes

- **Grant "App Management" permission first.** Since macOS Ventura,
  modifying anything inside a signed `.app` — even one you own, even
  as yourself — requires explicit permission: **System Settings →
  Privacy & Security → App Management → enable your terminal app**
  (Terminal, iTerm, etc.). Without it, every write fails with a plain
  "Operation not permitted"; the installer will tell you this is
  likely the cause if it happens.
- **Each patched binary is re-signed individually, ad hoc,** not just
  the bundle as a whole. On Apple Silicon the kernel checks a Mach-O's
  code-signature hashes on *every* launch (not just the first), so an
  edited-but-unsigned binary gets killed outright. A single bundle-wide
  `codesign --deep` afterward isn't reliable here — it only walks
  recognized nested-bundle structures (`.framework`, `.xpc`), not a
  loose executable sitting in `Resources/bin/`, which is where
  Antigravity's `language_server` actually lives.
- **Quarantine is stripped from the whole bundle separately**, so
  Gatekeeper doesn't additionally flag it as "damaged" on first launch
  after its outer seal no longer matches.
- **The background re-patch mechanism is a launchd agent**, not
  systemd — it watches `/Applications/Antigravity.app` (and
  `~/Applications/Antigravity.app`) and also re-checks every 30
  minutes.

## Windows-specific notes

- **No equivalent of macOS's re-signing step is needed.** Windows
  doesn't enforce executable code-signature validity at launch the way
  Apple Silicon's kernel does — a patched `.exe` just runs. The one
  soft barrier is SmartScreen, which can show a one-time "keep running
  anyway" prompt for a downloaded, unsigned/low-reputation file; that's
  about the file's origin (Mark-of-the-Web), not about this patch
  specifically, and it's a click-through, not a hard block.
- **Running processes are stopped before patching**, since Windows
  (unlike Linux/macOS) locks an executable file while it's open —
  `language_server.exe`, `agy.exe`, and the main `Antigravity.exe` /
  `Antigravity IDE.exe` processes are closed automatically first.
- **The background re-patch mechanism is a Scheduled Task** (not a
  service), triggered at every logon and every 30 minutes.
- If Antigravity is installed system-wide under `Program Files`
  instead of per-user, both the initial patch and the Scheduled Task
  need to run elevated (Run as Administrator) to write there.

## Risks, honestly

- **This evades a restriction Google puts in place on purpose.**
  Patching their client and working around their eligibility check
  almost certainly violates their Terms of Service. Use an account you
  can afford to lose, not your primary one.
- **This only fixes the client-side signal.** If Google's backend is
  rejecting the request itself, this patch changes nothing for you —
  see "What this does and does not fix" above.
- **It writes to another vendor's binaries and re-signs them (macOS)
  or stops their processes to do so (Windows).** Read `patch_core.py`
  / `install.ps1` before running them — they're short and
  straightforward on purpose, specifically so this is easy to verify.
- **It re-applies itself automatically.** That's the point, but it
  also means a background component keeps running indefinitely until
  you uninstall it.
- You're trusting whatever is in this repo at install time. If you
  didn't write it yourself, read it first.

## How it works, if you're curious

Antigravity's language server reads a field named `ineligible` out of
the server's response to decide whether to show an "ineligible"
state. `patch_core.py` / `ag-patch.ps1` rewrite every literal
occurrence of that ASCII string to `inexigible` — same length, so no
other byte in the file moves. The client then never recognizes the
field it was gating on. That's the entire mechanism; nothing else in
the binary is touched.
