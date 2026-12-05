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
directories you point it at.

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
    python3 patch_core.py [--resign] ROOT [ROOT ...]

  --resign   After patching a file inside a macOS .app bundle, ad-hoc
             re-sign that bundle and strip its quarantine flag, so
             Gatekeeper doesn't refuse to launch it. Only meaningful on
             macOS; harmless no-op elsewhere.
"""

import os
import stat
import subprocess
import sys

NEEDLE = b"ineligible"
REPLACEMENT = b"inexigible"
assert len(NEEDLE) == len(REPLACEMENT)

SKIP_SUFFIXES = (".ag-original", ".ag-patch.tmp")

# Executable-format magic numbers we accept as "this might be a client
# binary worth inspecting". Content (the literal NEEDLE) still gates
# whether anything is actually written.
MACHO_MAGICS = (
    b"\xfe\xed\xfa\xce",  # Mach-O 32-bit, big-endian
    b"\xce\xfa\xed\xfe",  # Mach-O 32-bit, little-endian
    b"\xfe\xed\xfa\xcf",  # Mach-O 64-bit, big-endian
    b"\xcf\xfa\xed\xfe",  # Mach-O 64-bit, little-endian
    b"\xca\xfe\xba\xbe",  # Mach-O universal/fat, big-endian
    b"\xbe\xba\xfe\xca",  # Mach-O universal/fat, little-endian
)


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


def resign_bundle(bundle_path: str) -> None:
    # Ad-hoc re-sign (no real identity needed) and drop the quarantine
    # flag. Modifying a signed bundle's contents invalidates its
    # signature; without this, Gatekeeper reports the app as "damaged".
    try:
        subprocess.run(
            ["codesign", "--force", "--deep", "--sign", "-", bundle_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        subprocess.run(
            ["xattr", "-dr", "com.apple.quarantine", bundle_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except FileNotFoundError:
        pass  # codesign/xattr not present; nothing more we can do here


def patch_one(path: str, do_resign: bool) -> bool:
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

    mode = stat.S_IMODE(os.stat(path).st_mode)

    backup = path + ".ag-original"
    try:
        with open(backup, "wb") as fh:
            fh.write(data)
    except OSError as e:
        print(f"skip (cannot write backup): {path}: {e}", file=sys.stderr)
        return False

    new_data = data.replace(NEEDLE, REPLACEMENT)
    tmp = path + ".ag-patch.tmp"
    try:
        with open(tmp, "wb") as fh:
            fh.write(new_data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError as e:
        print(f"skip (write failed, file may be running): {path}: {e}", file=sys.stderr)
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False

    print(f"patched {count} occurrence(s): {path}")

    if do_resign and sys.platform == "darwin":
        bundle = enclosing_app_bundle(path)
        if bundle:
            resign_bundle(bundle)

    return True


def walk_root(root: str, do_resign: bool) -> int:
    # A root may be a single file (e.g. the CLI binary passed directly)
    # rather than a directory to recurse into. Resolve symlinks either way.
    if os.path.isfile(root) or os.path.islink(root):
        real = os.path.realpath(root)
        return 1 if patch_one(real, do_resign) else 0

    if not os.path.isdir(root):
        return 0

    patched = 0
    for dirpath, _dirnames, filenames in os.walk(root, followlinks=True):
        for name in filenames:
            if name.endswith(SKIP_SUFFIXES):
                continue
            full = os.path.join(dirpath, name)
            real = os.path.realpath(full)
            if patch_one(real, do_resign):
                patched += 1
    return patched


def main(argv):
    do_resign = False
    roots = []
    for arg in argv:
        if arg == "--resign":
            do_resign = True
        else:
            roots.append(arg)

    if not roots:
        print("usage: patch_core.py [--resign] ROOT [ROOT ...]", file=sys.stderr)
        return 2

    total = 0
    for root in roots:
        total += walk_root(root, do_resign)

    if total == 0:
        print("nothing to patch (already patched, or not found yet)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
