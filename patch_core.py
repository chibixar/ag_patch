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
    b"\xca\xfe\xba\xbe",  # Mach-O universal/fat (FAT_MAGIC) — always
                          # big-endian on disk, no byte-swapped variant
    b"\xca\xfe\xba\xbf",  # Mach-O universal/fat, 64-bit (FAT_MAGIC_64)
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


def resign_file(path: str) -> None:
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
        return
    run(False)


def strip_quarantine(bundle_path: str) -> None:
    # A patched bundle no longer matches its outer seal, so Gatekeeper
    # would assess it as damaged on first launch unless the quarantine
    # flag that triggers that assessment is removed first. Recursive,
    # and fine to call again for every file patched inside the same
    # bundle — xattr on an already-cleared path is a harmless no-op.
    try:
        subprocess.run(
            ["/usr/bin/xattr", "-dr", "com.apple.quarantine", bundle_path],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except FileNotFoundError:
        pass  # xattr not present; nothing more we can do here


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
        print(f"skip ({_explain_write_error(path, e)}): {path}", file=sys.stderr)
        return False

    new_data = data.replace(NEEDLE, REPLACEMENT)
    tmp = path + ".ag-patch.tmp"
    try:
        with open(tmp, "wb") as fh:
            fh.write(new_data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except OSError as e:
        print(f"skip ({_explain_write_error(path, e)}): {path}", file=sys.stderr)
        try:
            os.remove(tmp)
        except OSError:
            pass
        return False

    print(f"patched {count} occurrence(s): {path}")

    if do_resign and sys.platform == "darwin":
        resign_file(path)
        bundle = enclosing_app_bundle(path)
        if bundle:
            strip_quarantine(bundle)

    return True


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
