# AGENTS.md

## Project

`ag_patch` rewrites the ASCII field name `ineligible` to `inexigible` in
ag's client binaries (same length, so byte offsets do not move).
It targets Linux, macOS, and Windows, and installs a background
re-patch mechanism so vendor updates are picked up automatically.

Relevant entry points:

- `src/patch_core.py` - POSIX core patcher
- `src/ag-patch-core.ps1` - Windows core patcher
- `install.sh` / `install.ps1` - self-contained installers
- `uninstall.sh` / `uninstall.ps1` - service removal and optional restore
- `tests/test_patch_core.py` / `tests/test-patch-core.ps1` - test suites
- `systemd/` - reference systemd user units
- `.github/workflows/test.yml` - CI across Linux, macOS, and Windows

## Hard constraints

- Keep the patch scoped to the `ineligible` -> `inexigible` byte rewrite.
  Never add networking, proxy, DNS, telemetry, or licensing changes.
- Use only the standard library. Do not add runtime or test dependencies.
- `install.ps1`, `uninstall.ps1`, `src/ag-patch-core.ps1`, and
  `tests/test-patch-core.ps1` must stay pure ASCII. Windows PowerShell 5.1
  decodes BOM-less files with the system ANSI code page; one non-ASCII
  byte can silently break parsing. Use a plain `-`, never an em dash.
- `install.sh` embeds a byte-identical copy of `src/patch_core.py`.
  `install.ps1` embeds a copy of `src/ag-patch-core.ps1` (without the final
  newline). Any edit to a standalone core must be synced into its
  embedded copy in the same change.
- Keep the version string identical in all four places:
  `src/patch_core.py`, `install.sh`, `src/ag-patch-core.ps1`, and `install.ps1`.
- Treat the current working tree as the source of truth. Do not revert,
  reset, or discard existing changes. Do not commit or push unless the
  user explicitly asks.

## Commands

Run these from the repository root:

```bash
python3 -m unittest discover -s tests -v
python3 -m py_compile src/patch_core.py
bash -n install.sh uninstall.sh
shellcheck install.sh uninstall.sh
pwsh -NoProfile -File tests/test-patch-core.ps1
```

Notes:

- `pwsh` may not be installed locally. PowerShell coverage still runs in
  CI under both PowerShell 7+ and Windows PowerShell 5.1.
- The install integration tests in `tests/test_patch_core.py` run only on
  Linux by design.
- CI also runs the embedded-copy equality checks, the standalone
  systemd-unit sync check, and the four-way version consistency check in
  `.github/workflows/test.yml`. Run those checks after touching either
  embedded copy or the committed units.
- CI byte-scans `install.ps1`, `uninstall.ps1`, `src/ag-patch-core.ps1`, and
  `tests/test-patch-core.ps1` for non-ASCII bytes.

## Core behavior invariants

- A patch writes `<file>.ag-original` before editing and
  `<file>.ag-patched` with the SHA-256 of the bytes actually written.
  Internal backup/temp/sidecar writes use freshly created sibling temp
  files and atomic replacement so planted symlinks/reparse points are
  not followed and overlapping runs do not collide on fixed temp names.
  The hash is recorded only after any macOS re-signing step, since
  `codesign` rewrites the binary; a stale pre-resign hash would make
  restore falsely refuse a normal patched file.
- `SKIP_SUFFIXES` / the PowerShell equivalent must always exclude
  `.ag-original`, `.ag-patch.tmp`, `.ag-restore.tmp`, and `.ag-patched`.
  Apply the suffix check to the resolved path too: a symlink with an
  innocuous name must not smuggle a backup/temp/sidecar in as a target.
- Restore must refuse to overwrite a binary that changed after patching
  (exit code `3` when any file is refused or fails). A missing target is
  safe to recreate from its backup. Restore must be idempotent: a repeat
  restore, or one after the backup was copied over the target by hand,
  succeeds (`already restored`) instead of being refused. For a legacy
  backup with no sidecar, restore still accepts an already-patched file
  (or one whose bytes equal the backup) and refuses a file that looks
  like neither marker (`use --force` to override). `uninstall.sh` and
  `uninstall.ps1` must exit with the restore status so a caller can
  tell an incomplete restore from success; `uninstall.sh` invokes the
  runner through `bash` so a lost exec bit cannot block restore.
- Restore should stream the backup and preserve the target's mode,
  ownership, and POSIX xattrs when the target still exists. Apply
  ownership before mode so a `chown` cannot silently clear setuid/setgid
  bits. Refuse (do not attempt) a target that exists but is not a regular
  file, and never hash or open a FIFO/device as part of a guard.
- Explicit backup/temp/sidecar paths must never be patch targets, and a
  root that is a symlink to a directory must be traversed, not treated
  as a single file. A symlinked backup must restore its own target.
  Candidate iteration yields regular files only (after resolving
  symlinks), so FIFOs, devices, and dangling links are never opened.
  Overlapping roots (e.g. a directory and a file inside it) must count
  each binary once per run.
- Windows filesystem access must use `-LiteralPath` (or .NET APIs),
  because `[` and `]` are legal filename characters but wildcards for
  `-Path`. Candidate loops must cheaply check the 2-byte `MZ` header
  before loading a file into memory, and must skip nested reparse-point
  files so a file symlink cannot bypass the backup suffix checks.
- The macOS launchd agent must never `WatchPaths` the install dir or
  anything under it (the runner writes its log and pause marker there),
  or every run retriggers the watcher. Resolve both the root and the
  install dir physically before comparing them, so a symlinked alias of
  the install dir cannot bypass the exclusion. The generated systemd
  `.path` unit must apply the same exclusion and must be built from the
  resolved roots (defaults plus `AG_DIRS`), not a hardcoded list; its
  default output must match the committed `systemd/ag-patch.path`. Windows must
  disable/stop the scheduled task before restoring; `uninstall.sh` must
  stop a running
  `ag-patch.service` before restoring (disabling the path/timer does not
  terminate an in-flight oneshot run).
- `AG_DIRS` entries must be absolute before they reach the background
  runner (resolve relative entries at install time), and the generated
  runner must be shell-quoted (`%q` on POSIX) and pass `bash -n` before the
  installer reports success. Bake the absolute `python3` path into the
  runner: systemd/launchd start with a minimal `PATH`. Runtime log
  rotation must use a unique temp file, never a fixed sibling name that
  could be a planted symlink or collide with an overlapping run. Duplicate
  roots are processed once. The generated systemd service must quote
  `ExecStart` for spaces in `$HOME`.
- `--pause` / `-Pause` creates `<install dir>/paused`; background and
  plain runs skip while it exists. `--status`, `--restore`, `--dry-run`,
  `--version`, `-h`/`--help` still work. `--resume` / `-Resume` removes
  the marker and runs a normal patch pass.
- `--status`/`-Status` reports `PATCHED`, `UNPATCHED`, or `UNKNOWN` and
  must not write anything.

## Style

- Comments should explain why, not restate the code.
- Keep log lines timestamped and leveled (`INFO`, `WARN`, `ERROR`).
- Warnings should tell the user what to do next (`use --force`,
  `use --resume`, grant App Management, etc.).
- Do not reformat or refactor unrelated code while fixing a bug.
- Update `README.md` when user-visible behavior or commands change.
- Bump the shared version for behavior changes; minor for new features,
  patch for fixes.

## Verification before finishing

1. Run the Python tests and `py_compile`.
2. Run `bash -n` and ShellCheck if available.
3. Run the PowerShell tests if `pwsh` is available.
4. Confirm the embedded copies match their standalone sources.
5. Confirm all four version strings agree.
6. Confirm the four `.ps1` files are pure ASCII.
7. Review `git diff` and do not commit unless asked.
