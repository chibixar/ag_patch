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
