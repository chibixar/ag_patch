#!/usr/bin/env bash
# ag_patch installer — Linux and macOS
#
# Fully self-contained: this one file writes out everything it needs
# (the patcher and the systemd/launchd service definitions) itself.
# It does not depend on any other file in this repo being present
# alongside it, and it makes no network requests of its own.
#
# Run it directly:
#   bash install.sh
#
# Or as a one-liner, once this repo is pushed to GitHub:
#   curl -fsSL https://raw.githubusercontent.com/chibixar/ag_patch/main/install.sh | bash
#
# What this does:
#   1. Writes the patcher to a stable location under your home directory.
#   2. Runs an initial patch pass against the directories Antigravity is
#      normally installed in.
#   3. Registers a background re-patch mechanism (systemd on Linux,
#      launchd on macOS) so future Antigravity updates get re-patched
#      automatically, without you doing anything by hand again.
#
# Nothing here needs root/sudo as long as Antigravity itself is installed
# per-user (the default). If it's installed system-wide (e.g. under
# /opt on Linux), see the README for the one extra step that needs sudo.

set -euo pipefail

INSTALL_DIR="$HOME/.local/share/ag_patch"
BIN_DIR="$HOME/.local/bin"

OS="$(uname -s)"

echo "== ag_patch installer =="
echo "Detected OS: $OS"

mkdir -p "$INSTALL_DIR" "$BIN_DIR"

if ! command -v python3 >/dev/null 2>&1; then
  echo "python3 is required but not found."
  if [ "$OS" = "Darwin" ]; then
    echo "Install it with: xcode-select --install   (or: brew install python3)"
  else
    echo "Install it with your distro's package manager, e.g.: sudo apt install python3"
  fi
  exit 1
fi

# --- The patcher itself, written out verbatim -------------------------------
# Kept as its own file (rather than inlined in the service action) so it's
# easy to read, diff, and re-run by hand: python3 ~/.local/share/ag_patch/patch_core.py

cat > "$INSTALL_DIR/patch_core.py" <<'PATCH_CORE_PY_EOF'
#!/usr/bin/env python3
"""
ag_patch core patcher (Linux + macOS)

Finds Antigravity's client binaries under the given root directories and
rewrites the ASCII field name "ineligible" to "inexigible" (same length,
so file size and every other byte offset stay untouched). That field is
what the client uses to decide whether to show an "account/location
ineligible" state; renaming it removes the client-side gate.

This does NOT touch networking, proxies, DNS, telemetry or licensing.
It only edits bytes in binaries you already have installed, under
directories you point it at. It never makes a network request itself.

Safe to run any number of times:
  - Already-patched files are left alone (the literal "ineligible" bytes
    are gone, so there is nothing left to find).
  - A fresh, unpatched vendor backup is written next to the file
    (<file>.ag-original) every time a patch is actually applied, so the
    backup always matches whatever version is currently installed.
  - Non-executable, non-binary files are skipped by content inspection
    (ELF / Mach-O magic bytes), not by trusting file extensions.
  - Its own backup (*.ag-original) and temp (*.ag-patch.tmp) files are
    excluded from scanning, so it never "patches" its own backups.

Usage:
    python3 patch_core.py [--resign] [--dry-run] ROOT [ROOT ...]
    python3 patch_core.py --status ROOT [ROOT ...]
    python3 patch_core.py --restore ROOT [ROOT ...]
    python3 patch_core.py --version

  --resign    After patching a file inside a macOS .app bundle, ad-hoc
              re-sign that file and strip the bundle's quarantine flag,
              so neither Gatekeeper nor the kernel's own code-signature
              check refuses to run it. Only meaningful on macOS;
              harmless no-op elsewhere.
  --dry-run   Report what would be patched without writing anything.
  --restore   Restore original files from their .ag-original backups
              instead of patching. Ignores --resign/--dry-run.
  --status    Report each candidate file's current state (PATCHED /
              UNPATCHED) without changing anything. Ignores the above.
  --version   Print the version and exit.
"""

import argparse
import datetime
import os
import stat
import subprocess
import sys
import time

if sys.version_info < (3, 7):
    sys.stderr.write("ag_patch requires Python 3.7 or newer\n")
    raise SystemExit(1)

VERSION = "2.0.0"

NEEDLE = b"ineligible"
REPLACEMENT = b"inexigible"
assert len(NEEDLE) == len(REPLACEMENT)

SKIP_SUFFIXES = (".ag-original", ".ag-patch.tmp", ".ag-restore.tmp")

# Executable-format magic numbers we accept as "this might be a client
# binary worth inspecting". Content (the literal NEEDLE) still gates
# whether anything is actually written.
MACHO_MAGICS = (
    b"\xfe\xed\xfa\xce",  # Mach-O 32-bit, big-endian
    b"\xce\xfa\xed\xfe",  # Mach-O 32-bit, little-endian
    b"\xfe\xed\xfa\xcf",  # Mach-O 64-bit, big-endian
    b"\xcf\xfa\xed\xfe",  # Mach-O 64-bit, little-endian
    b"\xca\xfe\xba\xbe",  # Mach-O universal/fat (FAT_MAGIC) — always
                          # big-endian on disk, no byte-swapped variant
    b"\xca\xfe\xba\xbf",  # Mach-O universal/fat, 64-bit (FAT_MAGIC_64)
)

_LEVEL_COLORS = {"INFO": "\033[32m", "WARN": "\033[33m", "ERROR": "\033[31m"}
_RESET = "\033[0m"


def _supports_color(stream) -> bool:
    # Verified correct on Linux/macOS: isatty() genuinely reflects
    # whether this process's stdout/stderr is attached to a real
    # terminal, including correctly reporting False when piped through
    # `| tee`, which is exactly how every real invocation of this
    # script is actually run (see install.sh). NO_COLOR and TERM=dumb
    # are both honored as an explicit opt-out.
    if os.environ.get("NO_COLOR") is not None:
        return False
    if os.environ.get("TERM") == "dumb":
        return False
    try:
        return stream.isatty()
    except Exception:
        return False


def _log(level: str, msg: str, stream=None) -> None:
    # Every line is timestamped and leveled, since this runs unattended
    # from a background service/timer most of the time — the only
    # record of what happened is whatever got logged.
    stream = stream or sys.stdout
    ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    if _supports_color(stream):
        color = _LEVEL_COLORS.get(level, "")
        print(f"[{ts}] {color}[{level}]{_RESET} {msg}", file=stream, flush=True)
    else:
        print(f"[{ts}] [{level}] {msg}", file=stream, flush=True)


def looks_like_binary(data: bytes) -> bool:
    if data[:4] == b"\x7fELF":
        return True
    if data[:4] in MACHO_MAGICS:
        return True
    return False


def enclosing_app_bundle(path: str):
    """Walk upward from `path` and return the first ancestor ending in
    '.app', or None. Used only to know what to re-sign on macOS."""
    cur = os.path.dirname(os.path.abspath(path))
    for _ in range(12):
        if cur.endswith(".app"):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent
    return None


def resign_file(path: str) -> bool:
    # Ad-hoc re-sign the modified binary ITSELF, not just the bundle it
    # lives in. On Apple Silicon the kernel checks a Mach-O's per-page
    # code-signature hashes on every exec (not just on first launch —
    # that's Gatekeeper, handled separately by quarantine removal
    # below), so a patched-but-unsigned binary is killed with "Code
    # Signature Invalid" before it ever runs. A single `codesign --deep`
    # pass on the outer bundle doesn't reliably reach this: --deep only
    # walks recognized nested-bundle structures (.framework, .xpc), not
    # an arbitrary loose executable sitting in Resources/bin/.
    #
    # Entitlements are deliberately NOT carried over: a restricted
    # entitlement from the vendor's original signing identity (e.g.
    # allow-jit) would make AMFI kill an ad-hoc-signed binary outright.
    # The bundle identifier IS worth preserving where one exists, so
    # try that first and fall back to a plain ad-hoc sign for a binary
    # that was never signed to begin with (nothing to preserve).
    def run(preserve_identifier: bool) -> bool:
        args = ["/usr/bin/codesign", "--force", "--sign", "-"]
        if preserve_identifier:
            args.append("--preserve-metadata=identifier")
        args.append(path)
        try:
            r = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return r.returncode == 0
        except FileNotFoundError:
            return False

    if run(True):
        return True
    return run(False)


def strip_quarantine(bundle_path: str) -> bool:
    # A patched bundle no longer matches its outer seal, so Gatekeeper
    # would assess it as damaged on first launch unless the quarantine
    # flag that triggers that assessment is removed first. Recursive,
    # and fine to call again for every file patched inside the same
    # bundle — xattr on an already-cleared path is a harmless no-op.
    try:
        r = subprocess.run(
            ["/usr/bin/xattr", "-dr", "com.apple.quarantine", bundle_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        return r.returncode == 0
    except FileNotFoundError:
        return False  # xattr not present; nothing more we can do here


def _explain_write_error(path: str, e: OSError) -> str:
    # EPERM inside a .app bundle on macOS is almost always the "App
    # Management" protection introduced in Ventura: even the file's
    # owner can't modify anything inside a signed bundle without it,
    # and the OS reports it as a plain, otherwise-unhelpful EPERM.
    if sys.platform == "darwin" and e.errno == 1 and enclosing_app_bundle(path):
        return (
            "macOS blocked this write (likely needs App Management permission: "
            "System Settings -> Privacy & Security -> App Management -> enable "
            "your terminal app, then try again)"
        )
    return f"write failed, file may be running: {e}"


def iter_candidate_files(root: str):
    """Yield every real (symlink-resolved) path under `root`, whether
    `root` is a single file (e.g. a CLI binary passed directly) or a
    directory to recurse into. Backup/temp files are never yielded."""
    if os.path.isfile(root) or os.path.islink(root):
        yield os.path.realpath(root)
        return
    if not os.path.isdir(root):
        return
    for dirpath, _dirnames, filenames in os.walk(root, followlinks=True):
        for name in filenames:
            if name.endswith(SKIP_SUFFIXES):
                continue
            yield os.path.realpath(os.path.join(dirpath, name))


def patch_one(path: str, do_resign: bool, dry_run: bool = False) -> bool:
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return False

    if not looks_like_binary(data):
        return False

    count = data.count(NEEDLE)
    if count == 0:
        return False

    if dry_run:
        _log("INFO", f"would patch {count} occurrence(s): {path}")
        return True

    mode = stat.S_IMODE(os.stat(path).st_mode)

    backup = path + ".ag-original"
    try:
        with open(backup, "wb") as fh:
            fh.write(data)
    except OSError as e:
        _log("WARN", f"skip: {path}: {_explain_write_error(path, e)}", sys.stderr)
        return False

    new_data = data.replace(NEEDLE, REPLACEMENT)
    tmp = path + ".ag-patch.tmp"
    try:
        with open(tmp, "wb") as fh:
            fh.write(new_data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError as e:
        _log("WARN", f"skip: {path}: {_explain_write_error(path, e)}", sys.stderr)
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False

    _log("INFO", f"patched {count} occurrence(s): {path}")

    if do_resign and sys.platform == "darwin":
        if not resign_file(path):
            _log("WARN", f"could not re-sign (codesign unavailable or failed): {path}")
        bundle = enclosing_app_bundle(path)
        if bundle and not strip_quarantine(bundle):
            _log("WARN", f"could not strip quarantine flag (xattr unavailable or failed): {bundle}")

    return True


def restore_one(path: str) -> bool:
    backup = path + ".ag-original"
    if not os.path.isfile(backup):
        return False

    try:
        with open(backup, "rb") as fh:
            data = fh.read()
    except OSError as e:
        _log("WARN", f"skip restore: {backup}: cannot read backup: {e}", sys.stderr)
        return False

    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        mode = 0o755  # original file is gone for some reason; best effort

    tmp = path + ".ag-restore.tmp"
    try:
        with open(tmp, "wb") as fh:
            fh.write(data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError as e:
        _log("WARN", f"skip restore: {path}: {_explain_write_error(path, e)}", sys.stderr)
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False

    _log("INFO", f"restored original: {path}")
    return True


def status_one(path: str):
    """Return a dict describing this candidate file's state, or None
    if it isn't a recognized binary at all (nothing to report)."""
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return None

    if not looks_like_binary(data):
        return None

    if NEEDLE in data:
        state = "UNPATCHED"
    elif REPLACEMENT in data:
        state = "PATCHED"
    else:
        state = "UNKNOWN"  # a binary we recognize, but neither marker present

    return {
        "path": path,
        "state": state,
        "backup": os.path.exists(path + ".ag-original"),
    }


def walk_patch(root: str, do_resign: bool, dry_run: bool) -> int:
    return sum(1 for p in iter_candidate_files(root) if patch_one(p, do_resign, dry_run))


def walk_restore(root: str) -> int:
    return sum(1 for p in iter_candidate_files(root) if restore_one(p))


def walk_status(root: str, out: list) -> None:
    for p in iter_candidate_files(root):
        s = status_one(p)
        if s:
            out.append(s)


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="patch_core.py",
        description="Rewrites Antigravity's client-side 'ineligible' field to "
                     "'inexigible' in the given binaries/directories.",
    )
    p.add_argument("roots", nargs="*", metavar="ROOT",
                    help="Files or directories to scan")
    p.add_argument("--resign", action="store_true",
                    help="macOS: ad-hoc re-sign + strip quarantine after patching")
    p.add_argument("--dry-run", action="store_true",
                    help="Report what would be patched without writing anything")
    p.add_argument("--restore", action="store_true",
                    help="Restore originals from .ag-original backups instead of patching")
    p.add_argument("--status", action="store_true",
                    help="Report current patch status without changing anything")
    p.add_argument("--version", action="version", version=f"ag_patch {VERSION}")
    return p


def main(argv):
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if not args.roots:
        parser.print_usage(sys.stderr)
        _log("ERROR", "no ROOT given", sys.stderr)
        return 2

    start = time.monotonic()

    if args.status:
        statuses = []
        for root in args.roots:
            walk_status(root, statuses)
        for s in statuses:
            backup_note = "(backup present)" if s["backup"] else "(no backup)"
            _log("INFO", f"{s['state']:<9} {backup_note:<17} {s['path']}")
        patched_n = sum(1 for s in statuses if s["state"] == "PATCHED")
        unpatched_n = sum(1 for s in statuses if s["state"] == "UNPATCHED")
        elapsed = time.monotonic() - start
        _log("INFO", f"status: {patched_n} patched, {unpatched_n} unpatched "
                      f"({len(statuses)} binaries checked) [{elapsed:.2f}s]")
        return 0

    if args.restore:
        total = 0
        for root in args.roots:
            total += walk_restore(root)
        elapsed = time.monotonic() - start
        if total == 0:
            _log("INFO", f"nothing to restore (no backups found) [{elapsed:.2f}s]")
        else:
            _log("INFO", f"done: restored {total} file(s) in {elapsed:.2f}s")
        return 0

    total = 0
    for root in args.roots:
        total += walk_patch(root, args.resign, args.dry_run)
    elapsed = time.monotonic() - start

    verb = "would patch" if args.dry_run else "patched"
    if total == 0:
        _log("INFO", f"nothing to patch (already patched, or not found yet) [{elapsed:.2f}s]")
    else:
        _log("INFO", f"done: {verb} {total} file(s) in {elapsed:.2f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

PATCH_CORE_PY_EOF
chmod +x "$INSTALL_DIR/patch_core.py"

# --- Where Antigravity normally lives, per OS ------------------------------

if [ "$OS" = "Darwin" ]; then
  DEFAULT_ROOTS=(
    "/Applications/Antigravity.app"
    "$HOME/Applications/Antigravity.app"
  )
  CLI_DIRS=(
    "/usr/local/bin"
    "/opt/homebrew/bin"
    "$HOME/.local/bin"
  )
  RESIGN_FLAG="--resign"
else
  DEFAULT_ROOTS=(
    "$HOME/.local/share/antigravity"
    "/opt/antigravity"
  )
  CLI_DIRS=(
    "$HOME/.local/bin"
  )
  RESIGN_FLAG=""
fi

# User-extendable: AG_DIRS="/custom/path:/another" bash install.sh
if [ -n "${AG_DIRS:-}" ]; then
  IFS=':' read -ra EXTRA <<< "$AG_DIRS"
  DEFAULT_ROOTS+=("${EXTRA[@]}")
fi

ROOTS=()
for r in "${DEFAULT_ROOTS[@]}"; do
  [ -e "$r" ] && ROOTS+=("$r")
done
# CLI binary, matched by exact name only (these dirs hold unrelated
# programs too, so we don't want to broadly scan everything in them).
for d in "${CLI_DIRS[@]}"; do
  [ -x "$d/agy" ] && ROOTS+=("$d/agy")
done

if [ ${#ROOTS[@]} -eq 0 ]; then
  echo "Antigravity wasn't found in any of the usual locations."
  echo "If it's installed somewhere else, re-run with:"
  echo "  AG_DIRS=\"/path/to/antigravity\" bash install.sh"
  echo "Continuing to set up the background service anyway — it will pick"
  echo "it up automatically once installed, if the path matches."
fi

# --- Wrapper script the service/agent will actually call -------------------
# Logs to a file as well as stdout, since this runs unattended from the
# background service/timer most of the time, with simple size-based
# rotation so the log never grows unbounded.

LOG_FILE="$INSTALL_DIR/ag-patch.log"
MAX_LOG_BYTES=1048576  # 1 MiB

cat > "$BIN_DIR/ag-patch-run.sh" <<EOF
#!/usr/bin/env bash
# Generated by ag_patch install.sh — safe to re-run any time.
# Logs to $LOG_FILE (auto-rotated past ~1 MiB) as well as stdout.
# Extra arguments are forwarded as-is, e.g.:
#   ag-patch-run.sh --status     check current state, change nothing
#   ag-patch-run.sh --restore    revert to the original vendor binaries
#   ag-patch-run.sh --dry-run    preview without writing anything

if [ -f "$LOG_FILE" ] && [ "\$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)" -gt $MAX_LOG_BYTES ]; then
  tail -n 500 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE"
fi

python3 "$INSTALL_DIR/patch_core.py" $RESIGN_FLAG \\
EOF
for r in "${ROOTS[@]}"; do
  printf '  "%s" \\\n' "$r" >> "$BIN_DIR/ag-patch-run.sh"
done
cat >> "$BIN_DIR/ag-patch-run.sh" <<'EOF'
  "$@" \
EOF
cat >> "$BIN_DIR/ag-patch-run.sh" <<EOF
  2>&1 | tee -a "$LOG_FILE"
exit "\${PIPESTATUS[0]}"
EOF
chmod +x "$BIN_DIR/ag-patch-run.sh"

echo
echo "Running initial patch pass..."
"$BIN_DIR/ag-patch-run.sh" || true
echo
echo "Log file: $LOG_FILE"

# --- Background auto re-patch, per OS --------------------------------------

if [ "$OS" = "Darwin" ]; then
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST_PATH="$PLIST_DIR/com.agpatch.patch.plist"
  mkdir -p "$PLIST_DIR"

  WATCH_XML=""
  for r in "${DEFAULT_ROOTS[@]}"; do
    [ -e "$r" ] && WATCH_XML="$WATCH_XML        <string>$r</string>
"
  done

  cat > "$PLIST_PATH" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.agpatch.patch</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_DIR/ag-patch-run.sh</string>
    </array>
    <key>WatchPaths</key>
    <array>
$WATCH_XML    </array>
    <key>StartInterval</key>
    <integer>1800</integer>
    <key>StandardOutPath</key>
    <string>$INSTALL_DIR/ag-patch.log</string>
    <key>StandardErrorPath</key>
    <string>$INSTALL_DIR/ag-patch.log</string>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
PLIST

  GUI_DOMAIN="gui/$(id -u)"
  launchctl bootout "$GUI_DOMAIN/com.agpatch.patch" >/dev/null 2>&1 || true
  launchctl unload "$PLIST_PATH" >/dev/null 2>&1 || true
  # bootstrap is the modern subcommand (10.11+) and what current macOS
  # expects; load -w is legacy and kept only as a fallback for the rare
  # session where bootstrap is refused.
  if launchctl bootstrap "$GUI_DOMAIN" "$PLIST_PATH" 2>/tmp/ag-launchctl-err.$$ \
     || launchctl load -w "$PLIST_PATH" 2>>/tmp/ag-launchctl-err.$$; then
    echo
    echo "Installed and loaded launchd agent: com.agpatch.patch"
    echo "It re-patches on login, every 30 minutes, and whenever"
    echo "/Applications/Antigravity.app changes (e.g. after an update)."
    echo "Logs: $INSTALL_DIR/ag-patch.log"
    echo "Check status:  launchctl print $GUI_DOMAIN/com.agpatch.patch"
  else
    echo
    echo "The one-time patch above still applied, but launchd refused to"
    echo "load the background agent:"
    sed 's/^/  /' /tmp/ag-launchctl-err.$$
    echo "This can happen if Antigravity itself needs App Management"
    echo "permission granted to your terminal first (System Settings ->"
    echo "Privacy & Security -> App Management). You can retry by hand"
    echo "later with:"
    echo "  launchctl bootstrap \"$GUI_DOMAIN\" \"$PLIST_PATH\""
  fi
  rm -f /tmp/ag-launchctl-err.$$

else
  UNIT_DIR="$HOME/.config/systemd/user"
  mkdir -p "$UNIT_DIR"

  cat > "$UNIT_DIR/ag-patch.service" <<'SERVICE_EOF'
[Unit]
Description=Re-apply the Antigravity ineligible-field patch

[Service]
Type=oneshot
ExecStart=%h/.local/bin/ag-patch-run.sh
SERVICE_EOF

  cat > "$UNIT_DIR/ag-patch.path" <<'PATH_EOF'
[Unit]
Description=Watch Antigravity's install directory for updates

[Path]
PathChanged=%h/.local/share/antigravity
PathChanged=%h/.local/bin/agy
Unit=ag-patch.service

[Install]
WantedBy=default.target
PATH_EOF

  cat > "$UNIT_DIR/ag-patch.timer" <<'TIMER_EOF'
[Unit]
Description=Periodic fallback re-patch for Antigravity

[Timer]
OnBootSec=2min
OnUnitActiveSec=30min

[Install]
WantedBy=default.target
TIMER_EOF

  if ! command -v systemctl >/dev/null 2>&1; then
    echo "systemctl not found — this system may not run systemd."
    echo "The initial patch above still applied; you'll need another way"
    echo "to re-run $BIN_DIR/ag-patch-run.sh after updates (e.g. cron)."
    exit 0
  fi

  if systemctl --user daemon-reload 2>/tmp/ag-systemctl-err.$$ \
     && systemctl --user enable --now ag-patch.path ag-patch.timer 2>>/tmp/ag-systemctl-err.$$; then
    echo
    echo "Installed and enabled systemd user units: ag-patch.path, ag-patch.timer"
    echo "They re-patch whenever Antigravity's install directory changes"
    echo "(e.g. after an update), plus every 30 minutes as a safety net."
    echo "Check status:  systemctl --user status ag-patch.path ag-patch.timer"
    echo "Logs:          journalctl --user -u ag-patch.service"
  else
    echo
    echo "The one-time patch above still applied, but your systemd user"
    echo "session isn't reachable right now, so the background service"
    echo "could not be enabled:"
    sed 's/^/  /' /tmp/ag-systemctl-err.$$
    echo "This is common in WSL (without systemd enabled), minimal"
    echo "containers, or some SSH sessions. If this is a normal desktop"
    echo "login, try: loginctl enable-linger \$USER, then re-run this"
    echo "installer. You can also just re-run $BIN_DIR/ag-patch-run.sh"
    echo "by hand after updates instead."
  fi
  rm -f /tmp/ag-systemctl-err.$$
fi

echo
echo "Done."
