# ag_patch

Removes the client-side "ineligible" gate from a locally installed
ag client so it stops refusing to run based on a field it
reads from the server's response.

This is **one specific, narrow patch**: a single same-length string
replacement (`ineligible` → `inexigible`) inside ag's own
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

ag can refuse to run for two unrelated reasons:

1. **Client-side**: the app itself decides your account/location is
   "ineligible" based on a field in the server's response, and shows
   its own error. **This is what this repo patches.**
2. **Server-side**: the backend rejects the API call directly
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
| Force a restore despite a newer/changed binary | `ag-patch-run.sh --restore --force` | `ag-patch-run.ps1 -Restore -Force` |
| Pause background re-patching | `ag-patch-run.sh --pause` | `ag-patch-run.ps1 -Pause` |
| Resume background re-patching (and patch now) | `ag-patch-run.sh --resume` | `ag-patch-run.ps1 -Resume` |
| Patch without stopping running processes | n/a (not locked on POSIX) | `ag-patch-run.ps1 -NoKill` |
| Print the version | `python3 ~/.local/share/ag_patch/patch_core.py --version` | `& "$env:LOCALAPPDATA\AGPatch\ag-patch.ps1" -Version` |

`--status` reports each binary as `PATCHED`, `UNPATCHED`, or `UNKNOWN`
(recognized binary, but neither marker found — the vendor may have
renamed the field; it also emits a `WARN` when that happens), with
whether a backup exists, and touches nothing. `--status` and
`--dry-run` never write; only the plain, flag-less run and `--restore`
do. `--restore` ignores `--dry-run` (it always restores), so pass
`--restore` alone when you mean to revert files.

`--pause`/`-Pause` stops the background service, timer, or Scheduled
Task from applying new patches; `--status`, `--restore`, `--dry-run`,
`--version`, and `-h`/`--help` still work while paused. `--resume`/`-Resume`
removes the pause marker and immediately runs a normal patch pass. A manual
restore does not pause automatically, so use `--restore --pause` if you want
to revert and keep the timer from re-patching.

## What each installer does

| Step | Linux | macOS | Windows |
|---|---|---|---|
| Finds ag | `~/.local/share/antigravity`, `/opt/antigravity`, CLI at `~/.local/bin/agy` | `/Applications/Antigravity.app`, `~/Applications/Antigravity.app` | Any `*Antigravity*` folder under `%LOCALAPPDATA%\Programs`, Program Files |
| Patches it now | ✓ | ✓ (then ad-hoc re-signs the app bundle and clears quarantine, or Gatekeeper refuses to launch it) | ✓ (stops any running ag/language_server process first, since Windows locks open executables) |
| Re-patches after updates | systemd user **path** unit (fires on change, generated from the resolved roots including `AG_DIRS`) + **timer** every 30 min as a backup | launchd agent with `WatchPaths` for existing roots/parents + a 30 min interval | Scheduled Task, triggered at logon + every 30 min |
| Needs admin/sudo? | No, if installed per-user (default). `/opt` installs need one manual elevated step — see below. | No | No, if installed per-user (default, under `%LOCALAPPDATA%`). System-wide Program Files installs need Run-as-Administrator. |

The installers bake in the *candidate* install locations even when
ag isn't there yet, and re-check the defaults before each
Windows run, so installing ag after ag_patch still gets picked
up by the next background run without re-running the installer.

If ag isn't in one of the default locations, point at it manually:

```bash
# Linux/macOS
AG_DIRS="/path/to/ag" bash install.sh
```
```powershell
# Windows
$env:AG_DIRS = "C:\path\to\ag"; .\install.ps1
```

A relative `AG_DIRS` entry is resolved against the directory the installer
was run from on both platforms, since the background runner does not start
there. Paths containing spaces or shell metacharacters (`$`, quotes,
backticks) are quoted into the generated runner; afterwards the installer
sanity-checks it with `bash -n` and fails loudly rather than installing a
script that would silently patch the wrong place.

## Checking it worked

Every run — the initial one, and every background re-patch after it —
is logged with a timestamp and level (`INFO`/`WARN`/`ERROR`) to the
same plain-text log file, on all three platforms, auto-rotated (kept
to roughly the last 500 lines) so it never grows unbounded:

- **Linux**: `~/.local/share/ag_patch/ag-patch.log`, plus `journalctl --user -u ag-patch.service` for the service's own start/stop events. Service status: `systemctl --user status ag-patch.path ag-patch.timer`
- **macOS**: `~/.local/share/ag_patch/ag-patch.log`. Agent status: `launchctl list | grep agpatch`
- **Windows**: `%LOCALAPPDATA%\AGPatch\ag-patch.log`. Task status: `schtasks /Query /TN AGPatch /V /FO LIST` (works whether the task was registered via the cmdlets or the `schtasks.exe` fallback — see below)

A line like `[2026-12-08 10:41:58] [INFO] patched 1 occurrence(s): ...`
means it worked; `[WARN]` means it found something but couldn't write
(e.g. the macOS App Management permission, or a file still in use) —
the message explains why and what to do about it. `[INFO] ag
not found under any of the given roots` is a normal, routine state —
expected every 30 minutes on a machine where it isn't installed yet,
not a sign anything is broken.

Any of them can also be run by hand at any time, which prints the same
leveled lines to the screen as well as the log file:

- Linux/macOS: `~/.local/bin/ag-patch-run.sh`
- Windows: `& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1"`

## Restoring the original binary

Every file this patches gets a sibling backup written right before each
patch (`<file>.ag-original`), refreshed every time so it always matches
whatever version is currently installed (not a stale copy from an
earlier update). A second tiny sidecar (`<file>.ag-patched`) records a
hash of what was actually written, so `--restore`/`-Restore` can refuse
to put an old backup over a binary the vendor replaced after patching:
in that case it logs a `WARN` and restores nothing unless you add
`--force`/`-Force`. Restore exits nonzero when any file was refused or
failed, so uninstallers no longer report an incomplete restore as a
success. A binary that was deleted after patching is recreated from its
backup with its recorded permissions, since there is nothing newer to
clobber. Backups, temp files, and the sidecar are written through freshly
created sibling temp files and moved into place, so a symlink planted at
one of those internal paths is replaced rather than followed. Restore is
idempotent: running it twice, or restoring after copying the backup over
the binary by hand, succeeds with `already restored` instead of refusing. If a
binary predates the sidecar (only its `.ag-original` backup exists),
restore still accepts it when the file is already patched or when its
backup matches the current bytes; a legacy backup whose current file
looks like neither the patch nor the backup is refused the same way
(`use --force` to override) rather than overwriting a newer vendor
build. The built-in command above does this automatically:

```bash
~/.local/bin/ag-patch-run.sh --restore
~/.local/bin/ag-patch-run.sh --restore --force   # override the guard
~/.local/bin/ag-patch-run.sh --restore --pause   # revert and stop the timer
```
```powershell
& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1" -Restore
& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1" -Restore -Force  # override
& "$env:LOCALAPPDATA\AGPatch\ag-patch-run.ps1" -Restore -Pause  # revert and stop the task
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
bash uninstall.sh --restore --force  # ...even if a binary changed since patching
```
```powershell
.\uninstall.ps1                   # Windows — leaves the patch in place
.\uninstall.ps1 -Restore          # ...or also revert every patched file first
.\uninstall.ps1 -Restore -Force   # ...even if a binary changed since patching
```

Either way, this removes the background service/scheduled task and the
installed scripts. The service/task is disabled *before* any restore,
so a timer that fires mid-restore cannot re-patch what was just
reverted. Without `--restore`/`-Restore`, the patch itself is left
exactly as it was — some people uninstall just the automation while
keeping ag patched, which is why this isn't automatic. If a
restore is refused or fails because a binary changed after patching,
uninstall says so instead of claiming success; the `.ag-original`
backups remain next to the binaries, so you can reinstall and retry with
`--force`.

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
  ag's `language_server` actually lives.
- **Quarantine is stripped from the whole bundle separately**, so
  Gatekeeper doesn't additionally flag it as "damaged" on first launch
  after its outer seal no longer matches.
- **The background re-patch mechanism is a launchd agent**, not
  systemd — it watches existing roots and their parent directories
  (for example `/Applications`, `~/Applications`, and `~/.local/bin`)
  so a late install in an existing location is picked up immediately,
  and also re-checks every 30 minutes. launchd drops `WatchPaths`
  entries that do not exist when the agent loads, and does not watch
  recursively, so the timer remains the fallback for
  `~/Applications/Antigravity.app` on a fresh account and for changes
  deep inside an existing bundle.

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
  `Antigravity IDE.exe` processes are closed automatically first. It
  first does a non-writing scan and only stops processes when something
  actually needs patching, and only processes whose executable lives
  under one of the roots being patched. Use `-NoKill` to skip this
  entirely (a running file will then just fail to patch with a `WARN`).
- **The background re-patch mechanism is a Scheduled Task** (not a
  service), triggered at every logon and every 30 minutes. If
  `Register-ScheduledTask` is access-denied for your account (the
  ScheduledTasks CIM provider is restricted on some hardened Windows 11
  builds, even for a per-user task), the installer automatically falls
  back to registering the identical task via `schtasks.exe /Create /XML`
  instead, which uses a different, unrestricted API. `uninstall.ps1`
  mirrors this with a `schtasks /Delete` fallback.
- **The ag CLI installs separately from the IDE**, at
  `%LOCALAPPDATA%\agy\bin\agy.exe` rather than anywhere under
  `%LOCALAPPDATA%\Programs` — confirmed on a real install, and searched
  for explicitly alongside the IDE's `*ntigrav*` directory search.
- If ag is installed system-wide under `Program Files`
  instead of per-user, both the initial patch and the Scheduled Task
  need to run elevated (Run as Administrator) to write there.
- **The four `.ps1` files must stay pure ASCII.** Windows 11's default
  shell is Windows PowerShell 5.1, not the `pwsh` 7+ used to develop
  and test this repo — and 5.1 decodes a script file with no byte-order
  mark using the system ANSI code page, not UTF-8. A single em dash
  byte-decoded that way becomes a "smart" right double quotation mark,
  which PowerShell's tokenizer accepts as a legitimate string delimiter
  — silently truncating whatever double-quoted string it landed in and
  breaking the parse, but *only* under 5.1, never under `pwsh`, which
  is exactly why this shipped once before anyone using the default
  Windows shell hit it. CI now checks this on every push (`ascii-purity`
  job) and runs the full test suite plus a real end-to-end
  install/uninstall under the genuine Windows PowerShell 5.1 shell
  (`windows-powershell-51` and `windows-install-smoke-test` jobs) —
  not just `pwsh` on a Windows runner, which would have missed this.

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
behavior across a simulated ag update, file-vs-directory
roots, non-binary safety scoping, dry-run, restore (including recreating
a deleted binary and refusing a stale backup), pause/resume control of
the generated runner, status, the macOS App Management/EPERM message,
and the exact `codesign`/`xattr` call sequencing for `--resign`:

```bash
python3 -m unittest discover -s tests -v       # src/patch_core.py (Linux/macOS)
pwsh -NoProfile -File tests/test-patch-core.ps1  # src/ag-patch-core.ps1 (Windows)
```

Neither needs anything beyond Python 3.7+/PowerShell 7+ — no test
framework dependency. `.github/workflows/test.yml` runs both on real
Linux, macOS *and Windows* GitHub-hosted runners on every push, plus a
check that `install.sh`'s and `install.ps1`'s embedded copies of the
core scripts, plus the standalone systemd units, haven't drifted from
what the installers generate, and that all four version strings agree.
The suite also covers `AG_DIRS` quoting (`%q` + `bash -n`), relative
root resolution, the generated `.path` unit, and the launchd plist via
stubbed platform commands.

## Risks, honestly

- **This evades a restriction the vendor puts in place on purpose.**
  Patching their client and working around their eligibility check
  almost certainly violates their Terms of Service. Use an account you
  can afford to lose, not your primary one.
- **This only fixes the client-side signal.** If the backend is
  rejecting the request itself, this patch changes nothing for you —
  see "What this does and does not fix" above.
- **It writes to another vendor's binaries and re-signs them (macOS)
  or stops their processes to do so (Windows).** Read `src/patch_core.py`
  / `src/ag-patch-core.ps1` before running them — they're short and
  straightforward on purpose, specifically so this is easy to verify.
- **It re-applies itself automatically.** That's the point, but it
  also means a background component keeps running indefinitely until
  you uninstall it.
- You're trusting whatever is in this repo at install time. If you
  didn't write it yourself, read it first.

## How it works, if you're curious

ag's language server reads a field named `ineligible` out of
the server's response to decide whether to show an "ineligible"
state. `src/patch_core.py` (Linux/macOS) / `src/ag-patch-core.ps1` (Windows)
rewrite every literal occurrence of that ASCII string to `inexigible`
— same length, so no other byte in the file moves. The client then
never recognizes the field it was gating on. That's the entire
mechanism; nothing else in the binary is touched, and nothing here
ever makes a network request of its own.

## Files in this repo

- `install.sh` / `install.ps1` — one-command installers; fully
  self-contained (each embeds its own copy of the core patcher in
  `src/`, so neither depends on any other file in this repo being present).
- `uninstall.sh` / `uninstall.ps1` — remove the background
  service/task, optionally reverting the patch with `--restore`/`-Restore`.
- `src/patch_core.py` / `src/ag-patch-core.ps1` — the standalone core
  patchers, kept in sync with the copies embedded above (checked in CI).
- `tests/test_patch_core.py` / `tests/test-patch-core.ps1` — their test
  suites.
- `systemd/ag-patch.service`, `systemd/ag-patch.path`,
  `systemd/ag-patch.timer` — reference systemd user units. The service
  and timer are embedded in `install.sh`; the `.path` unit is generated
  from the resolved roots (defaults plus `AG_DIRS`), and its default
  output matches the committed `systemd/ag-patch.path` (checked in CI/tests).
- `.github/workflows/test.yml` — CI across Linux, macOS and Windows.
- `AGENTS.md` — contributor/agent instructions: scope, embedding rules,
  verification commands, and style constraints.
- `LICENSE` — GPL-3.0.
- `.gitignore` — ignores Python bytecode caches.

## License

GPL-3.0. See [LICENSE](LICENSE).
