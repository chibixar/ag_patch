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

Around that one patch, this repo is a complete toolkit: one-command
installers for Linux, macOS and Windows, `--dry-run`/`--status`/
`--restore` commands, leveled and log-rotated output, and a real,
automated test suite for both platforms' core logic (see Testing
below) — but the patch itself is deliberately kept small and auditable
rather than growing in scope.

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

## Commands

The installer runs a patch pass automatically, but the same script
stays available afterward for anything else you need — nothing here
requires re-running the installer:

| | Linux/macOS | Windows |
|---|---|---|
| Patch (default) | `~/.local/bin/ag-patch-run.sh` | `& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1"` |
| Preview only, change nothing | `ag-patch-run.sh --dry-run` | `ag-patch-run.ps1 -DryRun` |
| Check current state | `ag-patch-run.sh --status` | `ag-patch-run.ps1 -Status` |
| Revert to the original vendor files | `ag-patch-run.sh --restore` | `ag-patch-run.ps1 -Restore` |
| Print the version | `python3 patch_core.py --version` | `ag-patch-core.ps1 -Version` |

`--status` reports each binary as `PATCHED` or `UNPATCHED`, with
whether a backup exists, and touches nothing. `--restore` and
`--dry-run` are mutually clear about which one actually writes
anything — only the plain, flag-less run and `--restore` do.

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
patch (`<file>.ag-original`), refreshed every time so it always matches
whatever version is currently installed (not a stale copy from an
earlier update). The built-in command above does this automatically:

```bash
~/.local/bin/ag-patch-run.sh --restore
```
```powershell
& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1" -Restore
```

That's just automating the same thing this does by hand, if you'd
rather:

```bash
cp "/path/to/language_server.ag-original" "/path/to/language_server"
```
```powershell
Copy-Item "C:\path\to\language_server.exe.ag-original" "C:\path\to\language_server.exe" -Force
```

## Uninstall

```bash
bash uninstall.sh                 # Linux/macOS — leaves the patch in place
bash uninstall.sh --restore       # ...or also revert every patched file first
```
```powershell
.\uninstall.ps1                   # Windows — leaves the patch in place
.\uninstall.ps1 -Restore          # ...or also revert every patched file first
```

Either way, this removes the background service/scheduled task and the
installed scripts. Without `--restore`/`-Restore`, the patch itself is
left exactly as it was — some people uninstall just the automation
while keeping Antigravity patched, which is why this isn't automatic.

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

## Output

Interactive runs on Linux/macOS are colorized (green `INFO`, yellow
`WARN`, red `ERROR`) when attached to a real terminal; set `NO_COLOR=1`
or `TERM=dumb` to turn that off, and it's automatically off whenever
output is piped anywhere (e.g. into the log file) rather than shown
directly to you. Windows output is deliberately plain text always —
not an oversight: `[Console]::IsOutputRedirected`, the usual way to
detect this in PowerShell, doesn't reliably reflect being piped
through `Tee-Object` the way this tool's own logging does (verified by
testing it through a real pseudo-terminal, not assumed), so there's no
safe signal to colorize on without risking escape codes leaking into
the log file. Plain text beats getting that wrong.

## Testing

Both core patchers have real, automated test suites — not just manual
spot-checks — covering fresh patches, idempotency, the backup-freshness
behavior across a simulated Antigravity update, file-vs-directory
roots, non-binary safety scoping, dry-run, restore, status, the macOS
App Management/EPERM message, and the exact `codesign`/`xattr` call
sequencing for `--resign`:

```bash
python3 -m unittest test_patch_core -v     # patch_core.py (Linux/macOS)
pwsh -NoProfile -File test-patch-core.ps1  # ag-patch-core.ps1 (Windows)
```

Neither needs anything beyond Python 3.7+/PowerShell 7+ — no test
framework dependency. `.github/workflows/test.yml` runs both on real
Linux, macOS *and Windows* GitHub-hosted runners on every push, plus a
check that `install.sh`'s and `install.ps1`'s embedded copies of the
core scripts haven't drifted from the standalone files they're kept in
sync with.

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
  / `ag-patch-core.ps1` before running them — they're short and
  straightforward on purpose, specifically so this is easy to verify.
- **It re-applies itself automatically.** That's the point, but it
  also means a background component keeps running indefinitely until
  you uninstall it.
- You're trusting whatever is in this repo at install time. If you
  didn't write it yourself, read it first.

## How it works, if you're curious

Antigravity's language server reads a field named `ineligible` out of
the server's response to decide whether to show an "ineligible"
state. `patch_core.py` (Linux/macOS) / `ag-patch-core.ps1` (Windows)
rewrite every literal occurrence of that ASCII string to `inexigible`
— same length, so no other byte in the file moves. The client then
never recognizes the field it was gating on. That's the entire
mechanism; nothing else in the binary is touched, and nothing here
ever makes a network request of its own.

## Files in this repo

- `install.sh` / `install.ps1` — one-command installers; fully
  self-contained (each embeds its own copy of the core patcher below,
  so neither depends on any other file in this repo being present).
- `patch_core.py` / `ag-patch-core.ps1` — the standalone core patchers,
  kept in sync with the copies embedded above (checked in CI).
- `test_patch_core.py` / `test-patch-core.ps1` — their test suites.
- `uninstall.sh` / `uninstall.ps1` — remove the background
  service/task, optionally reverting the patch with `--restore`/`-Restore`.
- `systemd/` — the three systemd user units (also embedded in
  `install.sh` directly; kept standalone here for readability).
- `.github/workflows/test.yml` — CI across Linux, macOS and Windows.
