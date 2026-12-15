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
#   2. Runs an initial patch pass against the directories ag is
#      normally installed in.
#   3. Registers a background re-patch mechanism (systemd on Linux,
#      launchd on macOS) so future ag updates get re-patched
#      automatically, without you doing anything by hand again.
#
# Nothing here needs root/sudo as long as ag itself is installed
# per-user (the default). If it's installed system-wide (e.g. under
# /opt on Linux), see the README for the one extra step that needs sudo.

set -euo pipefail

INSTALL_DIR="$HOME/.local/share/ag_patch"
BIN_DIR="$HOME/.local/bin"

OS="$(uname -s)"

echo "== ag_patch installer =="
echo "Detected OS: $OS"

mkdir -p "$INSTALL_DIR" "$BIN_DIR"

if ! PYTHON_BIN="$(type -P python3)" || [ -z "$PYTHON_BIN" ]; then
  echo "python3 is required but not found."
  if [ "$OS" = "Darwin" ]; then
    echo "Install it with: xcode-select --install   (or: brew install python3)"
  else
    echo "Install it with your distro's package manager, e.g.: sudo apt install python3"
  fi
  exit 1
fi

# Bake the interpreter we just validated into the generated runner. launchd
# and systemd user services start with a minimal PATH that often omits
# /opt/homebrew/bin or ~/.local/bin, so a bare `python3` would fail at
# background run time even though it worked during installation.
case "$PYTHON_BIN" in
  /*) ;;
  *)  PYTHON_BIN="$(cd "$(dirname "$PYTHON_BIN")" && pwd)/$(basename "$PYTHON_BIN")" ;;
esac
printf -v PYTHON_Q '%q' "$PYTHON_BIN"

# --- The patcher itself, written out verbatim -------------------------------
# Kept as its own file (rather than inlined in the service action) so it's
# easy to read, diff, and re-run by hand: python3 ~/.local/share/ag_patch/patch_core.py

cat > "$INSTALL_DIR/patch_core.py" <<'PATCH_CORE_PY_EOF'
#!/usr/bin/env python3
"""
ag_patch core patcher (Linux + macOS)

Finds ag's client binaries under the given root directories and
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
    python3 patch_core.py --restore [--force] ROOT [ROOT ...]
    python3 patch_core.py --version

  --resign    After patching a file inside a macOS .app bundle, ad-hoc
              re-sign that file and strip the bundle's quarantine flag,
              so neither Gatekeeper nor the kernel's own code-signature
              check refuses to run it. Only meaningful on macOS;
              harmless no-op elsewhere.
  --dry-run   Report what would be patched without writing anything.
  --restore   Restore original files from their .ag-original backups
              instead of patching. Ignores --resign/--dry-run.
  --force     With --restore, restore even if the current file no longer
              matches what was patched (by default a stale backup is
              refused so a vendor update is never silently clobbered).
  --status    Report each candidate file's current state (PATCHED /
              UNPATCHED / UNKNOWN) without changing anything.
  --version   Print the version and exit.
"""

import argparse
import datetime
import hashlib
import mmap
import os
import stat
import subprocess
import sys
import tempfile
import time

if sys.version_info < (3, 7):
    sys.stderr.write("ag_patch requires Python 3.7 or newer\n")
    raise SystemExit(1)

VERSION = "2.2.3"

NEEDLE = b"ineligible"
REPLACEMENT = b"inexigible"
assert len(NEEDLE) == len(REPLACEMENT)

SKIP_SUFFIXES = (".ag-original", ".ag-patch.tmp", ".ag-restore.tmp", ".ag-patched")

# Restore outcomes. A bool cannot distinguish "there was no backup" from
# "the guard refused to touch a newer vendor build", and uninstallers need
# that distinction to avoid claiming success after a refused restore.
RESTORE_RESTORED = "restored"
RESTORE_REFUSED = "refused"
RESTORE_NONE = "none"
RESTORE_ERROR = "error"

# Executable-format magic numbers we accept as "this might be a client
# binary worth inspecting". Content (the literal NEEDLE) still gates
# whether anything is actually written.
MACHO_THIN_MAGICS = (
    b"\xfe\xed\xfa\xce",  # Mach-O 32-bit, big-endian
    b"\xce\xfa\xed\xfe",  # Mach-O 32-bit, little-endian
    b"\xfe\xed\xfa\xcf",  # Mach-O 64-bit, big-endian
    b"\xcf\xfa\xed\xfe",  # Mach-O 64-bit, little-endian
)
# FAT_MAGIC/FAT_MAGIC_64 are big-endian on disk. The same 32-bit
# cafebabe prefix is also Java's class-file magic, so the header must be
# checked too: a Java class stores its version (>= 45) where a fat
# Mach-O stores a small architecture count. Without that check a loose
# .class file containing "ineligible" in its constant pool would be
# corrupted by the patcher.
MACHO_FAT_MAGICS = (
    b"\xca\xfe\xba\xbe",  # Mach-O universal/fat (FAT_MAGIC)
    b"\xca\xfe\xba\xbf",  # Mach-O universal/fat, 64-bit (FAT_MAGIC_64)
)
_MAX_FAT_ARCHS = 32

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
    if data[:4] in MACHO_THIN_MAGICS:
        return True
    if data[:4] in MACHO_FAT_MAGICS:
        if len(data) < 8:
            return False
        nfat = int.from_bytes(data[4:8], "big")
        return 1 <= nfat <= _MAX_FAT_ARCHS
    return False


def enclosing_app_bundle(path: str):
    """Walk upward from `path` and return the first ancestor ending in
    '.app', or None. Used only to know what to re-sign on macOS."""
    cur = os.path.dirname(os.path.abspath(path))
    for _ in range(12):
        if cur.lower().endswith(".app"):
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
        except (OSError, subprocess.SubprocessError):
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
    except (OSError, subprocess.SubprocessError):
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


def iter_candidate_files(root: str, include_backups: bool = False, seen=None):
    """Yield every real (symlink-resolved) path under `root`, whether
    `root` is a single file (e.g. a CLI binary passed directly) or a
    directory to recurse into. Backup/temp files are never yielded.

    When `include_backups` is true, a sibling .ag-original whose target
    has been deleted is yielded as that target path, so restore can
    recreate the original binary. Existing targets are yielded normally,
    once.

    `seen`, when given, is a set of already-yielded paths shared across
    calls so overlapping roots (a directory plus a file inside it, or two
    aliases) do not process the same file twice. When omitted, a fresh
    set is used for this walk so aliases inside a single root are also
    counted once.
    """
    if not root:
        return  # never treat an empty root as the current directory
    if seen is None:
        seen = set()

    def claim(path):
        if path in seen:
            return False
        seen.add(path)
        return True

    real_root = os.path.realpath(root)
    if os.path.isdir(real_root):
        # A root that is itself a symlink to a directory (e.g. a symlinked
        # .app bundle or AG_DIRS entry) must be traversed like a real
        # directory, not yielded as a single "file".
        walk_root = real_root
    elif os.path.isfile(real_root):
        # A symlink whose name looks harmless but which resolves to a
        # backup/temp/sidecar must not bypass SKIP_SUFFIXES.
        if include_backups and os.path.basename(root).endswith(".ag-original"):
            # Strip the suffix from the path the caller gave us before
            # resolving: resolving a symlinked backup first would lose the
            # suffix and compute a garbage target.
            target = os.path.realpath(root[:-len(".ag-original")])
            if claim(target):
                yield target
            return
        if (os.path.basename(root).endswith(SKIP_SUFFIXES)
                or os.path.basename(real_root).endswith(SKIP_SUFFIXES)):
            # An explicit backup/temp/sidecar root is not a patch target.
            return
        if claim(real_root):
            yield real_root
        return
    else:
        # Nonexistent, dangling-symlink, FIFO, device, etc. Reading a FIFO
        # would block forever, so only regular files ever get this far.
        return
    # followlinks=True is intentional (ag installs can live behind
    # symlinks), but without tracking directory identity a symlink cycle
    # makes os.walk recurse forever. (dev, ino) identifies a directory even
    # when reached through a different path.
    visited = set()
    for dirpath, dirnames, filenames in os.walk(walk_root, followlinks=True):
        try:
            st = os.stat(dirpath)
        except OSError:
            dirnames[:] = []
            continue
        key = (st.st_dev, st.st_ino)
        if key in visited:
            dirnames[:] = []  # stop os.walk from following this cycle
            continue
        visited.add(key)
        for name in filenames:
            if name.endswith(".ag-original"):
                if include_backups:
                    # Strip the suffix from the sibling name, then resolve the
                    # target. Resolving the backup itself first is wrong when
                    # the backup is a symlink, because its resolved name is not
                    # guaranteed to end in .ag-original.
                    target = os.path.realpath(os.path.join(dirpath, name[:-len(".ag-original")]))
                    if not os.path.exists(target) and claim(target):
                        yield target
                continue
            if name.endswith(SKIP_SUFFIXES):
                continue
            if not os.path.isfile(os.path.join(dirpath, name)):
                # Skip FIFOs, devices, sockets, and stale symlinks before
                # resolving: opening a FIFO blocks forever.
                continue
            path = os.path.realpath(os.path.join(dirpath, name))
            if os.path.basename(path).endswith(SKIP_SUFFIXES):
                # A harmless-looking symlink pointing at one of our own
                # backup/temp/sidecar files must not be treated as a target.
                continue
            if claim(path):
                yield path


_COPY_CHUNK = 4 * 1024 * 1024


def _copy_mm_range(out, mm, start: int, end: int, hasher=None) -> None:
    # Copy a bounded slice at a time. Slicing the whole mapping at once
    # (mm[:]) would materialize the entire file as a second in-memory copy,
    # which is exactly what this rewrite exists to avoid.
    pos = start
    while pos < end:
        nxt = min(pos + _COPY_CHUNK, end)
        chunk = mm[pos:nxt]
        out.write(chunk)
        if hasher is not None:
            hasher.update(chunk)
        pos = nxt


def _count_needle(mm, needle: bytes) -> int:
    count = 0
    pos = 0
    while True:
        found = mm.find(needle, pos)
        if found == -1:
            return count
        count += 1
        pos = found + len(needle)


def _copy_xattrs(src: str, dst: str) -> None:
    if not hasattr(os, "listxattr"):
        return
    try:
        names = os.listxattr(src)
    except OSError:
        return
    for name in names:
        try:
            os.setxattr(dst, name, os.getxattr(src, name))
        except OSError:
            pass  # not permitted for this xattr; keep the rest


def _new_temp(path: str, suffix: str):
    directory = os.path.dirname(path) or "."
    prefix = "." + os.path.basename(path)[:40] + "."
    fd, tmp = tempfile.mkstemp(prefix=prefix, suffix=suffix, dir=directory)
    return os.fdopen(fd, "wb"), tmp


def _remove_quietly(path) -> None:
    if path is None:
        return
    try:
        os.remove(path)
    except OSError:
        pass


def _file_identity(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns)


def _open_regular_read(path: str):
    # O_NONBLOCK keeps a path swapped to a FIFO between stat and open from
    # blocking this process forever; the fstat check then rejects it.
    flags = os.O_RDONLY
    if hasattr(os, "O_NONBLOCK"):
        flags |= os.O_NONBLOCK
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            return None
        return os.fdopen(fd, "rb"), st
    except OSError:
        try:
            os.close(fd)
        except OSError:
            pass
        return None


def patch_one(path: str, do_resign: bool, dry_run: bool = False) -> bool:
    opened = _open_regular_read(path)
    if opened is None:
        return False
    fh, fst = opened

    mm = None
    try:
        try:
            size = fst.st_size
            if size < len(NEEDLE) or not looks_like_binary(fh.read(8)):
                return False
            mm = mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)
        except (OSError, ValueError):
            return False

        count = _count_needle(mm, NEEDLE)
        if count == 0:
            return False

        if dry_run:
            _log("INFO", f"would patch {count} occurrence(s): {path}")
            return True

        st = fst
        mode = stat.S_IMODE(st.st_mode)

        backup = path + ".ag-original"
        backup_tmp = None
        try:
            bf, backup_tmp = _new_temp(backup, ".ag-patch.tmp")
            try:
                _copy_mm_range(bf, mm, 0, size)
            finally:
                bf.close()
            try:
                os.chown(backup_tmp, st.st_uid, st.st_gid)
            except (OSError, AttributeError):
                pass
            _copy_xattrs(path, backup_tmp)
            # Keep the backup readable even if the vendor binary was not.
            os.chmod(backup_tmp, mode | stat.S_IRUSR)
            os.replace(backup_tmp, backup)
            backup_tmp = None
        except OSError as e:
            _log("WARN", f"skip: {path}: {_explain_write_error(path, e)}", sys.stderr)
            _remove_quietly(backup_tmp)
            return False

        # Stream the patched output instead of building data.replace(...) in
        # memory; scan the mapping again rather than keeping an offset list.
        tmp = None
        hasher = hashlib.sha256()
        try:
            tf, tmp = _new_temp(path, ".ag-patch.tmp")
            try:
                prev = 0
                search = 0
                while True:
                    found = mm.find(NEEDLE, search)
                    if found == -1:
                        break
                    if found > prev:
                        _copy_mm_range(tf, mm, prev, found, hasher)
                    tf.write(REPLACEMENT)
                    hasher.update(REPLACEMENT)
                    prev = found + len(NEEDLE)
                    search = prev
                if prev < size:
                    _copy_mm_range(tf, mm, prev, size, hasher)
            finally:
                tf.close()
            try:
                os.chown(tmp, st.st_uid, st.st_gid)
            except (OSError, AttributeError):
                pass
            _copy_xattrs(path, tmp)
            # chown clears any setuid/setgid bits the vendor set, so apply
            # the exact mode only afterwards.
            os.chmod(tmp, mode)
            try:
                now = os.stat(path)
            except OSError:
                now = None
            if now is None or _file_identity(now) != _file_identity(fst):
                _log("WARN", f"skip: {path}: file changed while patching; "
                              "leaving the current file alone", sys.stderr)
                _remove_quietly(tmp)
                return False
            os.replace(tmp, path)
            tmp = None
        except OSError as e:
            _log("WARN", f"skip: {path}: {_explain_write_error(path, e)}", sys.stderr)
            _remove_quietly(tmp)
            return False

        _log("INFO", f"patched {count} occurrence(s): {path}")

        if do_resign and sys.platform == "darwin":
            if not resign_file(path):
                _log("WARN", f"could not re-sign (codesign unavailable or failed): {path}")
            bundle = enclosing_app_bundle(path)
            if bundle and not strip_quarantine(bundle):
                _log("WARN", f"could not strip quarantine flag (xattr unavailable or failed): {bundle}")

        # Record what we actually wrote so a later --restore can tell "this is
        # still my patched file" from "the vendor replaced it since". A sidecar
        # hash is used instead of mtimes because the patched file is naturally
        # written a moment after its backup, so mtime alone cannot distinguish
        # a normal patched file from a stale backup after an update. On macOS
        # codesign rewrites the binary, so the hash must come after re-signing
        # or the restore guard would wrongly think the file changed.
        if do_resign and sys.platform == "darwin":
            try:
                digest = _sha256_file(path)
            except OSError:
                digest = None
        else:
            digest = hasher.hexdigest()
        marker = path + ".ag-patched"
        if digest is not None:
            marker_tmp = None
            try:
                mf, marker_tmp = _new_temp(marker, ".ag-patch.tmp")
                with mf:
                    mf.write((digest + "\n").encode("ascii"))
                os.replace(marker_tmp, marker)
                marker_tmp = None
            except OSError:
                _remove_quietly(marker_tmp)
                # Do not leave an older sidecar behind to poison restore;
                # without one it falls back to the legacy content check.
                _remove_quietly(marker)
        else:
            # Never leave a stale pre-resign sidecar behind to poison restore.
            _remove_quietly(marker)

        return True
    finally:
        if mm is not None:
            mm.close()
        fh.close()


def _sha256_file(path: str) -> str:
    opened = _open_regular_read(path)
    if opened is None:
        raise OSError(f"not a regular file: {path}")
    fh = opened[0]
    h = hashlib.sha256()
    with fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def _same_file_bytes(a: str, b: str) -> bool:
    # Only consulted on the "would refuse" path. A repeat restore (or a
    # restore after the README's manual `cp backup target`) leaves the target
    # byte-identical to its backup, which is already the desired state and
    # must not be reported as a stale-backup refusal.
    try:
        if not os.path.isfile(a) or not os.path.isfile(b):
            return False
        if os.path.getsize(a) != os.path.getsize(b):
            return False
        return _sha256_file(a) == _sha256_file(b)
    except OSError:
        return False


def _file_contains(path: str, needle: bytes) -> bool:
    # Streaming search used only for the legacy (no-sidecar) restore check,
    # so this never loads a whole binary into memory.
    opened = _open_regular_read(path)
    if opened is None:
        return False
    try:
        with opened[0] as fh:
            overlap = b""
            while True:
                chunk = fh.read(1024 * 1024)
                if not chunk:
                    return False
                if needle in overlap + chunk:
                    return True
                # Keep just enough bytes to catch a match straddling the
                # chunk boundary. For a 1-byte needle there is no carry-over;
                # slicing at 0 would re-append every chunk (unbounded growth).
                keep = len(needle) - 1
                overlap = (overlap + chunk)[-keep:] if keep > 0 else b""
    except OSError:
        return False


def restore_one_with_status(path: str, force: bool = False) -> str:
    backup = path + ".ag-original"
    if not os.path.isfile(backup):
        return RESTORE_NONE

    # Never open, hash, or replace a FIFO/device/directory target (or a
    # symlink to one): reading would block and replacing would destroy it.
    # --force is about stale backups, not about file types.
    if os.path.exists(path) and not os.path.isfile(path):
        _log("WARN", f"refusing to restore: {path}: target is not a regular file",
             sys.stderr)
        return RESTORE_REFUSED

    # Refuse to overwrite a binary that changed after we patched it: that
    # almost always means the vendor shipped an update, and restoring our
    # old backup over it would silently downgrade/corrupt it. A missing
    # target is different: there is nothing to clobber, and recreating it
    # from the backup is exactly what the user asked for.
    marker = path + ".ag-patched"
    if not force and os.path.exists(path):
        if os.path.isfile(marker):
            expected = ""
            opened = _open_regular_read(marker)
            if opened is not None:
                try:
                    with opened[0] as mf:
                        expected = mf.read().decode("ascii").strip()
                except (OSError, ValueError):
                    # UnicodeDecodeError included: a corrupted sidecar is not
                    # a reason to crash the whole restore.
                    expected = ""
            try:
                actual = _sha256_file(path)
            except OSError:
                actual = ""
            if not expected or actual != expected:
                if _same_file_bytes(path, backup):
                    # Already in the restored state (a repeat restore, or the
                    # backup was copied over the target manually). Succeed
                    # instead of warning about a "changed" file.
                    try:
                        os.remove(marker)
                    except OSError:
                        pass
                    _log("INFO", f"already restored: {path}")
                    return RESTORE_RESTORED
                _log("WARN", f"refusing to restore: {path}: current file changed "
                              "since it was patched (use --force to override)", sys.stderr)
                return RESTORE_REFUSED
        elif _same_file_bytes(path, backup):
            # Already in the restored state (a repeat restore, or the backup
            # was copied over the target manually). Succeed instead of
            # warning about a "changed" file.
            _log("INFO", f"already restored: {path}")
            return RESTORE_RESTORED
        elif _file_contains(path, NEEDLE):
            # Legacy installs have no sidecar. If the current binary still
            # contains the original needle, it is an unpatched (newer)
            # vendor build, so the sibling backup is stale.
            _log("WARN", f"refusing to restore: {path}: backup looks stale "
                          "(current file is unpatched; use --force to override)", sys.stderr)
            return RESTORE_REFUSED
        elif not _file_contains(path, REPLACEMENT):
            # Neither our patched field nor the original: the vendor may
            # have renamed it, or this is some unrelated binary sharing a
            # name with the backup. Do not clobber it without --force.
            _log("WARN", f"refusing to restore: {path}: current file does not "
                          "look patched (use --force to override)", sys.stderr)
            return RESTORE_REFUSED

    try:
        st = os.stat(path)
    except OSError:
        st = None
    metadata_src = path
    if st is not None:
        mode = stat.S_IMODE(st.st_mode)
        owner = (st.st_uid, st.st_gid)
    else:
        try:
            bst = os.stat(backup)
        except OSError:
            bst = None
        if bst is not None and stat.S_ISREG(bst.st_mode):
            metadata_src = backup
            owner = (bst.st_uid, bst.st_gid)
            mode = stat.S_IMODE(bst.st_mode)
            if not mode & 0o111:
                # Older backups were created with the default umask mode, so
                # keep the historical executable default for those.
                mode = 0o755
        else:
            owner = None
            mode = 0o755

    # Stream the backup instead of materializing it in memory: backups are
    # full copies of the binaries, which can be hundreds of MB. Metadata is
    # copied from the current target when it still exists, or from the
    # backup when recreating a deleted target.
    tmp = None
    try:
        opened = _open_regular_read(backup)
        if opened is None:
            raise OSError(f"not a regular file: {backup}")
        bf = opened[0]
        try:
            tf, tmp = _new_temp(path, ".ag-restore.tmp")
            try:
                while True:
                    chunk = bf.read(_COPY_CHUNK)
                    if not chunk:
                        break
                    tf.write(chunk)
            finally:
                tf.close()
        finally:
            bf.close()
        if owner is not None:
            try:
                os.chown(tmp, owner[0], owner[1])
            except (OSError, AttributeError):
                pass
        _copy_xattrs(metadata_src, tmp)
        # chown clears setuid/setgid, so restore the exact mode afterwards.
        os.chmod(tmp, mode)
        if st is None:
            appeared = os.path.exists(path)
        else:
            try:
                now = os.stat(path)
            except OSError:
                now = None
            appeared = (now is None or not stat.S_ISREG(now.st_mode)
                        or _file_identity(now) != _file_identity(st))
        if appeared:
            _log("WARN", f"refusing to restore: {path}: target changed during "
                          "the restore; leaving the current file alone", sys.stderr)
            _remove_quietly(tmp)
            return RESTORE_REFUSED
        os.replace(tmp, path)
        tmp = None
    except OSError as e:
        _log("WARN", f"skip restore: {path}: {_explain_write_error(path, e)}", sys.stderr)
        _remove_quietly(tmp)
        return RESTORE_ERROR

    _log("INFO", f"restored original: {path}")
    try:
        os.remove(marker)
    except OSError:
        pass
    return RESTORE_RESTORED


def restore_one(path: str, force: bool = False) -> bool:
    return restore_one_with_status(path, force) == RESTORE_RESTORED


def status_one(path: str):
    """Return a dict describing this candidate file's state, or None
    if it isn't a recognized binary at all (nothing to report)."""
    opened = _open_regular_read(path)
    if opened is None:
        return None
    fh, fst = opened

    mm = None
    try:
        try:
            size = fst.st_size
            if size < 4 or not looks_like_binary(fh.read(8)):
                return None
            mm = mmap.mmap(fh.fileno(), 0, access=mmap.ACCESS_READ)
            if mm.find(NEEDLE) != -1:
                state = "UNPATCHED"
            elif mm.find(REPLACEMENT) != -1:
                state = "PATCHED"
            else:
                state = "UNKNOWN"  # recognized binary, but neither marker present
        except (OSError, ValueError):
            return None
    finally:
        if mm is not None:
            mm.close()
        fh.close()

    return {
        "path": path,
        "state": state,
        "backup": os.path.exists(path + ".ag-original"),
    }


def walk_patch(root: str, do_resign: bool, dry_run: bool, seen=None) -> int:
    return sum(1 for p in iter_candidate_files(root, seen=seen)
               if patch_one(p, do_resign, dry_run))


def walk_restore_report(root: str, force: bool = False, seen=None) -> dict:
    report = {
        RESTORE_RESTORED: 0,
        RESTORE_REFUSED: 0,
        RESTORE_NONE: 0,
        RESTORE_ERROR: 0,
    }
    for path in iter_candidate_files(root, include_backups=True, seen=seen):
        report[restore_one_with_status(path, force)] += 1
    return report


def walk_restore(root: str, force: bool = False, seen=None) -> int:
    return walk_restore_report(root, force, seen)[RESTORE_RESTORED]


def walk_status(root: str, out: list, seen=None) -> None:
    for p in iter_candidate_files(root, seen=seen):
        s = status_one(p)
        if s:
            out.append(s)


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="patch_core.py",
        description="Rewrites ag's client-side 'ineligible' field to "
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
    p.add_argument("--force", action="store_true",
                    help="With --restore, restore even if the current file changed since patching")
    p.add_argument("--status", action="store_true",
                    help="Report current patch status without changing anything")
    p.add_argument("--version", action="version", version=f"ag_patch {VERSION}")
    return p


def main(argv):
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    if args.force and not args.restore:
        _log("WARN", "--force only applies to --restore; ignoring it", sys.stderr)

    # The runner and AG_DIRS can hand us the same location twice (e.g. a
    # directory and a symlinked alias of it). Process each resolved root
    # once so restore/status counts do not double up.
    if args.roots:
        unique_roots = []
        seen_roots = set()
        for root in args.roots:
            if not root:
                continue  # never treat an empty root as the current directory
            key = os.path.realpath(root)
            if key in seen_roots:
                continue
            seen_roots.add(key)
            unique_roots.append(root)
        args.roots = unique_roots

    if not args.roots:
        # The installed runner always supplies roots, but a direct CLI call
        # with only a read-only/manual flag is a legitimate "nothing to do
        # yet" state rather than a usage error. A plain patch with no roots
        # still is a usage error: it is almost certainly a mistake.
        if args.status:
            _log("INFO", "ag not found under any of the given roots")
            return 0
        if args.restore:
            _log("INFO", "nothing to restore (no backups found)")
            return 0
        if args.dry_run:
            _log("INFO", "nothing to patch (already patched, or not found yet)")
            return 0
        parser.print_usage(sys.stderr)
        _log("ERROR", "no ROOT given", sys.stderr)
        return 2

    start = time.monotonic()

    if args.status:
        statuses = []
        seen = set()
        for root in args.roots:
            walk_status(root, statuses, seen=seen)
        for s in statuses:
            backup_note = "(backup present)" if s["backup"] else "(no backup)"
            _log("INFO", f"{s['state']:<9} {backup_note:<17} {s['path']}")
        patched_n = sum(1 for s in statuses if s["state"] == "PATCHED")
        unpatched_n = sum(1 for s in statuses if s["state"] == "UNPATCHED")
        unknown_n = sum(1 for s in statuses if s["state"] == "UNKNOWN")
        if unknown_n:
            _log("WARN", f"{unknown_n} recognized binary/binaries had neither marker; "
                          "the vendor may have renamed the field", sys.stderr)
        elapsed = time.monotonic() - start
        _log("INFO", f"status: {patched_n} patched, {unpatched_n} unpatched, "
                      f"{unknown_n} unknown ({len(statuses)} binaries checked) [{elapsed:.2f}s]")
        return 0

    if args.restore:
        report = {
            RESTORE_RESTORED: 0,
            RESTORE_REFUSED: 0,
            RESTORE_NONE: 0,
            RESTORE_ERROR: 0,
        }
        seen = set()
        for root in args.roots:
            partial = walk_restore_report(root, args.force, seen=seen)
            for key in report:
                report[key] += partial[key]
        elapsed = time.monotonic() - start
        if report[RESTORE_REFUSED] or report[RESTORE_ERROR]:
            _log("WARN", f"restore incomplete: {report[RESTORE_RESTORED]} restored, "
                          f"{report[RESTORE_REFUSED]} refused, {report[RESTORE_ERROR]} failed "
                          f"[{elapsed:.2f}s]", sys.stderr)
            return 3
        if report[RESTORE_RESTORED] == 0:
            _log("INFO", f"nothing to restore (no backups found) [{elapsed:.2f}s]")
        else:
            _log("INFO", f"done: restored {report[RESTORE_RESTORED]} file(s) in {elapsed:.2f}s")
        return 0

    total = 0
    seen = set()
    for root in args.roots:
        total += walk_patch(root, args.resign, args.dry_run, seen=seen)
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

# --- Where ag normally lives, per OS ---------------------------------------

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
# Resolve relative entries against the install-time working directory: the
# background runner starts from the service manager's cwd, where a relative
# root would point somewhere else entirely.
if [ -n "${AG_DIRS:-}" ]; then
  IFS=':' read -ra EXTRA <<< "$AG_DIRS"
  if [ ${#EXTRA[@]} -gt 0 ]; then
    for r in "${EXTRA[@]}"; do
      if [ -z "$r" ]; then
        continue
      fi
      case "$r" in
        /*) DEFAULT_ROOTS+=("$r") ;;
        *)  DEFAULT_ROOTS+=("$PWD/$r") ;;
      esac
    done
  fi
fi

# Always bake in the *candidate* roots, even ones that don't exist yet.
# ag may be installed after ag_patch, so filtering by existence
# here would permanently hide it from the already-installed background
# runner. patch_core.py already treats a nonexistent root as empty, so
# keeping them is safe and makes late installs get picked up on the next
# run. Explicit length guards keep bash 3.2 on macOS (and ShellCheck)
# happy without relying on empty-array expansions under `set -u`.
ROOTS=()
if [ ${#DEFAULT_ROOTS[@]} -gt 0 ]; then
  ROOTS=("${DEFAULT_ROOTS[@]}")
fi
# CLI binary, matched by exact name only (these dirs hold unrelated
# programs too, so we don't want to broadly scan everything in them).
# Added even when absent for the same late-install reason as above.
if [ ${#CLI_DIRS[@]} -gt 0 ]; then
  for d in "${CLI_DIRS[@]}"; do
    ROOTS+=("$d/agy")
  done
fi

# Drop duplicates (AG_DIRS can repeat a default, and the CLI root can collide
# with one). Newline-delimited set rather than an empty-array expansion, which
# bash 3.2 rejects under `set -u`.
if [ ${#ROOTS[@]} -gt 0 ]; then
  DEDUPED_ROOTS=()
  SEEN_ROOTS=$'\n'
  for r in "${ROOTS[@]}"; do
    case "$SEEN_ROOTS" in
      *$'\n'"$r"$'\n'*) continue ;;
    esac
    SEEN_ROOTS="$SEEN_ROOTS$r"$'\n'
    DEDUPED_ROOTS+=("$r")
  done
  ROOTS=("${DEDUPED_ROOTS[@]}")
fi

any_present=0
if [ ${#ROOTS[@]} -gt 0 ]; then
  for r in "${ROOTS[@]}"; do
    if [ -e "$r" ]; then
      any_present=1
    fi
  done
fi
if [ "$any_present" = "0" ]; then
  echo "ag wasn't found in any of the usual locations yet."
  echo "The background service will pick it up automatically once it is"
  echo "installed there. If it will live somewhere else, re-run with:"
  echo "  AG_DIRS=\"/path/to/ag\" bash install.sh"
fi

# --- Wrapper script the service/agent will actually call -------------------
# Logs to a file as well as stdout, since this runs unattended from the
# background service/timer most of the time, with simple size-based
# rotation so the log never grows unbounded.

LOG_FILE="$INSTALL_DIR/ag-patch.log"
MAX_LOG_BYTES=1048576  # 1 MiB

# Shell-quote paths baked into the generated runner. A $HOME containing "$",
# backticks, quotes or brackets would otherwise be re-expanded (or break the
# script's syntax) when the runner runs later.
printf -v LOG_FILE_Q '%q' "$LOG_FILE"
printf -v PAUSE_FILE_Q '%q' "$INSTALL_DIR/paused"
printf -v PATCHER_Q '%q' "$INSTALL_DIR/patch_core.py"

cat > "$BIN_DIR/ag-patch-run.sh" <<EOF
#!/usr/bin/env bash
# Generated by ag_patch install.sh — safe to re-run any time.
# Logs to \$LOG_FILE (auto-rotated past ~1 MiB) as well as stdout.
# Extra arguments are forwarded as-is, e.g.:
#   ag-patch-run.sh --status     check current state, change nothing
#   ag-patch-run.sh --restore    revert to the original vendor binaries
#   ag-patch-run.sh --dry-run    preview without writing anything
#   ag-patch-run.sh --pause      stop background runs until --resume
#   ag-patch-run.sh --resume     allow background runs again (and patch now)

LOG_FILE=$LOG_FILE_Q
PAUSE_FILE=$PAUSE_FILE_Q

log_runner() {
  printf '[%s] [INFO] %s\n' "\$(date '+%Y-%m-%d %H:%M:%S')" "\$1" | tee -a "\$LOG_FILE"
}

mkdir -p "\$(dirname "\$LOG_FILE")"

if [ -f "\$LOG_FILE" ] && [ "\$(wc -c < "\$LOG_FILE" 2>/dev/null || echo 0)" -gt $MAX_LOG_BYTES ]; then
  LOG_TMP="\$(mktemp "\$LOG_FILE.tmp.XXXXXX" 2>/dev/null)" || LOG_TMP=""
  if [ -n "\$LOG_TMP" ]; then
    if tail -n 500 "\$LOG_FILE" > "\$LOG_TMP" 2>/dev/null; then
      mv "\$LOG_TMP" "\$LOG_FILE"
    else
      rm -f "\$LOG_TMP"
    fi
  fi
fi

PAUSE=0
RESUME=0
FORWARD=()
for arg in "\$@"; do
  case "\$arg" in
    --pause)  PAUSE=1 ;;
    --resume) RESUME=1 ;;
    *)        FORWARD+=("\$arg") ;;
  esac
done

if [ "\$PAUSE" = "1" ]; then
  mkdir -p "\$(dirname "\$PAUSE_FILE")"
  : > "\$PAUSE_FILE"
  log_runner "auto-patching paused (run --resume to re-enable)"
  if [ \${#FORWARD[@]} -eq 0 ]; then
    exit 0
  fi
fi

if [ "\$RESUME" = "1" ]; then
  rm -f "\$PAUSE_FILE"
  log_runner "auto-patching resumed"
fi

if [ -f "\$PAUSE_FILE" ] && [ "\$RESUME" != "1" ]; then
  ALLOW_RUN=0
  if [ \${#FORWARD[@]} -gt 0 ]; then
    for fwd in "\${FORWARD[@]}"; do
      case "\$fwd" in
        --status|--restore|--dry-run|--version|-h|--help) ALLOW_RUN=1 ;;
      esac
    done
  fi
  if [ "\$ALLOW_RUN" != "1" ]; then
    log_runner "auto-patching is paused; use --resume to re-enable"
    exit 0
  fi
fi

EOF
cat >> "$BIN_DIR/ag-patch-run.sh" <<EOF
$PYTHON_Q $PATCHER_Q $RESIGN_FLAG \\
EOF
if [ ${#ROOTS[@]} -gt 0 ]; then
  for r in "${ROOTS[@]}"; do
    # %q shell-quotes arbitrary AG_DIRS values. Plain "%s" inside double
    # quotes let "$", backticks, or a literal quote in a path either expand
    # at run time or break the generated script's syntax outright.
    printf '  %q \\\n' "$r" >> "$BIN_DIR/ag-patch-run.sh"
  done
fi
cat >> "$BIN_DIR/ag-patch-run.sh" <<'EOF'
  "${FORWARD[@]}" \
EOF
cat >> "$BIN_DIR/ag-patch-run.sh" <<EOF
  2>&1 | tee -a "\$LOG_FILE"
exit "\${PIPESTATUS[0]}"
EOF
if ! bash -n "$BIN_DIR/ag-patch-run.sh"; then
  echo "Error: the generated background runner is not valid bash." >&2
  echo "This usually means a path in AG_DIRS contains characters the" >&2
  echo "installer could not encode. The installed script was left in" >&2
  echo "place for inspection: $BIN_DIR/ag-patch-run.sh" >&2
  exit 1
fi
chmod +x "$BIN_DIR/ag-patch-run.sh"

echo
echo "Running initial patch pass..."
"$BIN_DIR/ag-patch-run.sh" || true
echo
echo "Log file: $LOG_FILE"

# --- Background auto re-patch, per OS --------------------------------------

# Never watch the install dir or anything under it: the runner appends to
# ag-patch.log and rewrites the paused marker there, so a watcher on those
# paths (possible via AG_DIRS) would retrigger on every run. Defined before
# the OS branch so both the launchd plist and the systemd path unit use it.
physical_path() {
  "$PYTHON_BIN" -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$1" 2>/dev/null || printf '%s' "$1"
}

is_install_path() {
  local p real_p real_install
  p="$1"
  # Resolve symlinks too: AG_DIRS could point at a harmless-looking alias of
  # the install dir, and watching that would retrigger on every run.
  real_install="$(physical_path "$INSTALL_DIR")"
  real_p="$(physical_path "$p")"
  case "$real_p" in
    "$real_install"|"$real_install"/*) return 0 ;;
  esac
  case "$p" in
    "$INSTALL_DIR"|"$INSTALL_DIR"/*) return 0 ;;
  esac
  return 1
}

if [ "$OS" = "Darwin" ]; then
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST_PATH="$PLIST_DIR/com.agpatch.patch.plist"
  mkdir -p "$PLIST_DIR"

  # Paths can legitimately contain '&', '<', etc. (a $HOME with a space is
  # common, and AG_DIRS is arbitrary), so escape them before embedding in
  # the XML plist. Same five characters as install.ps1's ConvertTo-XmlEscaped.
  xml_escape() {
    # Bash >= 5.2 treats "&" in a ${var//.../...} replacement as the matched
    # text (shopt patsub_replacement), which would corrupt "&amp;" etc.
    # Bash 3.2 (macOS /bin/bash) does not know the option at all, so ignore
    # that failure there; in 3.2 "&" is already literal in the replacement.
    shopt -u patsub_replacement 2>/dev/null || true
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    s="${s//\"/&quot;}"
    printf '%s' "$s"
  }

  # launchd drops a WatchPaths entry that does not exist at load time, so
  # only existing paths can be listed. Watching the parent directories of
  # the candidate roots lets launchd notice a late install (for example,
  # the expected app bundle appearing) without waiting for the timer.
  # The timer remains the fallback for deeper changes and for directories
  # that do not exist yet (e.g. ~/Applications on a fresh account).
  WATCH_PATHS=()
  if [ ${#DEFAULT_ROOTS[@]} -gt 0 ]; then
    for r in "${DEFAULT_ROOTS[@]}"; do
      if [ -e "$r" ] && ! is_install_path "$r"; then
        WATCH_PATHS+=("$r")
      fi
      parent="$(dirname "$r")"
      if [ -d "$parent" ] && ! is_install_path "$parent"; then
        WATCH_PATHS+=("$parent")
      fi
    done
  fi
  if [ ${#CLI_DIRS[@]} -gt 0 ]; then
    for d in "${CLI_DIRS[@]}"; do
      if [ -d "$d" ] && ! is_install_path "$d"; then
        WATCH_PATHS+=("$d")
      fi
    done
  fi

  WATCH_XML=""
  if [ ${#WATCH_PATHS[@]} -gt 0 ]; then
    seen=$'\n'
    for p in "${WATCH_PATHS[@]}"; do
      case "$seen" in
        *$'\n'"$p"$'\n'*) continue ;;
      esac
      seen="$seen$p"$'\n'
      WATCH_XML="$WATCH_XML        <string>$(xml_escape "$p")</string>
"
    done
  fi

  # Deliberately no StandardOutPath/StandardErrorPath here: ag-patch-run.sh
  # already tees its own output (and the patcher's) into ag-patch.log. Letting
  # launchd also redirect both streams to that same file would open it twice
  # and interleave/duplicate lines. One writer, one log.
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
        <string>$(xml_escape "$BIN_DIR/ag-patch-run.sh")</string>
    </array>
    <key>WatchPaths</key>
    <array>
$WATCH_XML    </array>
    <key>StartInterval</key>
    <integer>1800</integer>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
PLIST

  GUI_DOMAIN="gui/$(id -u)"
  launchctl bootout "$GUI_DOMAIN/com.agpatch.patch" >/dev/null 2>&1 || true
  launchctl unload "$PLIST_PATH" >/dev/null 2>&1 || true
  # mktemp in the user's temp dir: predictable names in world-writable /tmp
  # can be pre-created by another local user or clobbered between retries.
  LAUNCH_ERR="$(mktemp "${TMPDIR:-/tmp}/ag-launchctl-err.XXXXXX")"
  # bootstrap is the modern subcommand (10.11+) and what current macOS
  # expects; load -w is legacy and kept only as a fallback for the rare
  # session where bootstrap is refused.
  if launchctl bootstrap "$GUI_DOMAIN" "$PLIST_PATH" 2>"$LAUNCH_ERR" \
     || launchctl load -w "$PLIST_PATH" 2>>"$LAUNCH_ERR"; then
    echo
    echo "Installed and loaded launchd agent: com.agpatch.patch"
    echo "It re-patches on login, every 30 minutes, and whenever"
    echo "ag's install locations change (e.g. after an update)."
    echo "Logs: $INSTALL_DIR/ag-patch.log"
    echo "Check status:  launchctl print $GUI_DOMAIN/com.agpatch.patch"
  else
    echo
    echo "The one-time patch above still applied, but launchd refused to"
    echo "load the background agent:"
    sed 's/^/  /' "$LAUNCH_ERR"
    echo "This can happen if ag itself needs App Management"
    echo "permission granted to your terminal first (System Settings ->"
    echo "Privacy & Security -> App Management). You can retry by hand"
    echo "later with:"
    echo "  launchctl bootstrap \"$GUI_DOMAIN\" \"$PLIST_PATH\""
  fi
  rm -f "$LAUNCH_ERR"

else
  UNIT_DIR="$HOME/.config/systemd/user"
  mkdir -p "$UNIT_DIR"

  cat > "$UNIT_DIR/ag-patch.service" <<'SERVICE_EOF'
[Unit]
Description=Re-apply the ag ineligible-field patch

[Service]
Type=oneshot
ExecStart="%h/.local/bin/ag-patch-run.sh"
SERVICE_EOF

  # PathChanged lines are generated from the resolved roots, not hardcoded,
  # so a custom AG_DIRS install is watched too. Paths under $HOME use the %h
  # specifier (matching the static service unit and keeping the default
  # output identical to the standalone ag-patch.path); a literal % in any
  # other path is doubled so systemd does not read it as a specifier.
  systemd_path() {
    case "$1" in
      "$HOME") printf '%%h' ;;
      "$HOME"/*)
        local rest="${1#"$HOME"/}"
        printf '%%h/%s' "${rest//%/%%}" ;;
      *) printf '%s' "${1//%/%%}" ;;
    esac
  }
  SYSTEMD_PATH_LINES=""
  if [ ${#ROOTS[@]} -gt 0 ]; then
    for r in "${ROOTS[@]}"; do
      if is_install_path "$r"; then
        continue
      fi
      SYSTEMD_PATH_LINES="${SYSTEMD_PATH_LINES}PathChanged=$(systemd_path "$r")
"
    done
  fi

  cat > "$UNIT_DIR/ag-patch.path" <<PATH_EOF
[Unit]
Description=Watch ag's install directory for updates

[Path]
${SYSTEMD_PATH_LINES}Unit=ag-patch.service

[Install]
WantedBy=default.target
PATH_EOF

  cat > "$UNIT_DIR/ag-patch.timer" <<'TIMER_EOF'
[Unit]
Description=Periodic fallback re-patch for ag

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

  SYSTEMCTL_ERR="$(mktemp "${TMPDIR:-/tmp}/ag-systemctl-err.XXXXXX")"
  if systemctl --user daemon-reload 2>"$SYSTEMCTL_ERR" \
     && systemctl --user enable --now ag-patch.path ag-patch.timer 2>>"$SYSTEMCTL_ERR"; then
    echo
    echo "Installed and enabled systemd user units: ag-patch.path, ag-patch.timer"
    echo "They re-patch whenever ag's install directory changes"
    echo "(e.g. after an update), plus every 30 minutes as a safety net."
    echo "Check status:  systemctl --user status ag-patch.path ag-patch.timer"
    echo "Logs:          journalctl --user -u ag-patch.service"
  else
    echo
    echo "The one-time patch above still applied, but your systemd user"
    echo "session isn't reachable right now, so the background service"
    echo "could not be enabled:"
    sed 's/^/  /' "$SYSTEMCTL_ERR"
    echo "This is common in WSL (without systemd enabled), minimal"
    echo "containers, or some SSH sessions. If this is a normal desktop"
    echo "login, try: loginctl enable-linger \$USER, then re-run this"
    echo "installer. You can also just re-run $BIN_DIR/ag-patch-run.sh"
    echo "by hand after updates instead."
  fi
  rm -f "$SYSTEMCTL_ERR"
fi

echo
echo "Done."
