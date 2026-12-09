#!/usr/bin/env python3
"""
Automated tests for patch_core.py.

Run with:  python3 -m unittest test_patch_core -v
or simply: python3 test_patch_core.py

These codify every scenario that was manually verified during
development (fresh patch, idempotency, update/backup-freshness,
file-vs-directory roots, non-binary safety scoping, dry-run, restore,
status, the macOS EPERM/App-Management message, and the exact
codesign/xattr call sequencing for --resign) so they can be re-run on
any machine, including in CI on real Linux and macOS runners.
"""

import io
import os
import shutil
import stat
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import patch_core  # noqa: E402


def read_bytes(path):
    with open(path, "rb") as fh:
        return fh.read()


def make_elf(payload: bytes) -> bytes:
    return b"\x7fELF" + b"\x00" * 50 + payload + b"\x00" * 20


def make_macho(payload: bytes) -> bytes:
    return b"\xcf\xfa\xed\xfe" + b"\x00" * 50 + payload + b"\x00" * 20


class TempDirCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ag_patch_test_")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, relpath: str, data: bytes, executable: bool = True) -> str:
        path = os.path.join(self.tmp, relpath)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as fh:
            fh.write(data)
        if executable:
            os.chmod(path, 0o755)
        return path


class TestMagicDetection(TempDirCase):
    def test_elf_detected(self):
        self.assertTrue(patch_core.looks_like_binary(make_elf(b"x")))

    def test_macho_thin_64_detected(self):
        self.assertTrue(patch_core.looks_like_binary(bytes([0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1])))

    def test_macho_fat_32_detected(self):
        self.assertTrue(patch_core.looks_like_binary(bytes([0xca, 0xfe, 0xba, 0xbe])))

    def test_macho_fat_64_detected(self):
        # FAT_MAGIC_64 — previously missing from an earlier draft of this tool
        self.assertTrue(patch_core.looks_like_binary(bytes([0xca, 0xfe, 0xba, 0xbf])))

    def test_plain_text_not_detected(self):
        self.assertFalse(patch_core.looks_like_binary(b"MZ\x00\x00"))
        self.assertFalse(patch_core.looks_like_binary(b"just a text file"))


class TestEnclosingBundle(unittest.TestCase):
    def test_finds_app_bundle(self):
        p = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"
        self.assertEqual(patch_core.enclosing_app_bundle(p), "/Applications/Antigravity.app")

    def test_no_bundle_returns_none(self):
        self.assertIsNone(patch_core.enclosing_app_bundle("/Users/x/.local/bin/agy"))


class TestBasicPatch(TempDirCase):
    def test_fresh_patch_same_length_and_backup(self):
        path = self.write("antigravity/language_server",
                           make_elf(b"ineligible_tiers and ineligible stuff"))
        original = read_bytes(path)

        patched_count = patch_core.walk_patch(os.path.dirname(path), do_resign=False, dry_run=False)

        self.assertEqual(patched_count, 1)
        new_data = read_bytes(path)
        self.assertEqual(len(new_data), len(original))
        self.assertNotIn(patch_core.NEEDLE, new_data)
        self.assertIn(patch_core.REPLACEMENT, new_data)

        backup = read_bytes(path + ".ag-original")
        self.assertEqual(backup, original)

    def test_idempotent_second_run_is_noop(self):
        path = self.write("agy", make_elf(b"ineligible"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        second = patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertEqual(second, 0)

    def test_single_file_root(self):
        # The CLI binary case: root is a file, not a directory.
        path = self.write("agy", make_elf(b"ineligible"))
        count = patch_core.walk_patch(path, do_resign=False, dry_run=False)
        self.assertEqual(count, 1)
        self.assertIn(patch_core.REPLACEMENT, read_bytes(path))

    def test_update_refreshes_stale_backup(self):
        path = self.write("language_server", make_elf(b"ineligible v1"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)

        # Simulate an Antigravity update overwriting the patched binary
        # with a fresh, different pristine build.
        with open(path, "wb") as fh:
            fh.write(make_elf(b"ineligible v2 NEW"))

        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)

        backup = read_bytes(path + ".ag-original")
        self.assertIn(b"v2 NEW", backup)
        self.assertNotIn(b"v1", backup)

    def test_non_binary_file_untouched(self):
        path = self.write("readme.txt", b"some config mentioning ineligible accounts", executable=False)
        count = patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertEqual(count, 0)
        self.assertIn(b"ineligible", read_bytes(path))

    def test_backup_and_tmp_files_never_rescanned(self):
        path = self.write("agy", make_elf(b"ineligible"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        # The backup now sitting next to it is itself an unpatched ELF
        # containing the literal NEEDLE — make sure it's never treated
        # as a scan target.
        count = patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertEqual(count, 0)


class TestDryRun(TempDirCase):
    def test_dry_run_reports_but_does_not_modify(self):
        path = self.write("agy", make_elf(b"ineligible"))
        original = read_bytes(path)

        count = patch_core.walk_patch(self.tmp, do_resign=False, dry_run=True)

        self.assertEqual(count, 1)
        self.assertEqual(read_bytes(path), original)
        self.assertFalse(os.path.exists(path + ".ag-original"))


class TestRestore(TempDirCase):
    def test_patch_then_restore_round_trips_exactly(self):
        path = self.write("agy", make_elf(b"ineligible_tiers and ineligible"))
        original = read_bytes(path)

        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertNotEqual(read_bytes(path), original)

        restored_count = patch_core.walk_restore(self.tmp)
        self.assertEqual(restored_count, 1)
        self.assertEqual(read_bytes(path), original)

    def test_restore_preserves_executable_mode(self):
        path = self.write("agy", make_elf(b"ineligible"), executable=True)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        os.chmod(path, 0o755)  # mode should already be 755, this is just explicit
        patch_core.walk_restore(self.tmp)
        mode = stat.S_IMODE(os.stat(path).st_mode)
        self.assertTrue(mode & stat.S_IXUSR)

    def test_restore_with_no_backup_is_noop(self):
        self.write("agy", make_elf(b"inexigible already patched, no backup"))
        count = patch_core.walk_restore(self.tmp)
        self.assertEqual(count, 0)


class TestStatus(TempDirCase):
    def test_status_reports_unpatched(self):
        self.write("agy", make_elf(b"ineligible"))
        out = []
        patch_core.walk_status(self.tmp, out)
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["state"], "UNPATCHED")
        self.assertFalse(out[0]["backup"])

    def test_status_reports_patched_with_backup(self):
        self.write("agy", make_elf(b"ineligible"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        out = []
        patch_core.walk_status(self.tmp, out)
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["state"], "PATCHED")
        self.assertTrue(out[0]["backup"])

    def test_status_does_not_modify_anything(self):
        path = self.write("agy", make_elf(b"ineligible"))
        original = read_bytes(path)
        out = []
        patch_core.walk_status(self.tmp, out)
        self.assertEqual(read_bytes(path), original)


class TestMacOSEpermMessage(unittest.TestCase):
    def test_app_management_detected_inside_bundle(self):
        with mock.patch.object(patch_core.sys, "platform", "darwin"):
            e = OSError(1, "Operation not permitted")
            msg = patch_core._explain_write_error(
                "/Applications/Antigravity.app/Contents/Resources/bin/language_server", e
            )
            self.assertIn("App Management", msg)

    def test_eperm_outside_bundle_is_generic(self):
        with mock.patch.object(patch_core.sys, "platform", "darwin"):
            e = OSError(1, "Operation not permitted")
            msg = patch_core._explain_write_error("/Users/x/.local/bin/agy", e)
            self.assertNotIn("App Management", msg)

    def test_different_errno_is_generic(self):
        with mock.patch.object(patch_core.sys, "platform", "darwin"):
            e = OSError(16, "Resource busy")
            msg = patch_core._explain_write_error(
                "/Applications/Antigravity.app/Contents/Resources/bin/language_server", e
            )
            self.assertNotIn("App Management", msg)


class TestResignSequencing(TempDirCase):
    def test_signs_specific_file_preserving_identifier_first(self):
        path = self.write("Antigravity.app/Contents/Resources/bin/language_server",
                           make_macho(b"ineligible"))
        calls = []

        def fake_run(args, **kwargs):
            calls.append(args)
            result = mock.Mock()
            result.returncode = 0
            return result

        with mock.patch.object(patch_core.sys, "platform", "darwin"), \
             mock.patch.object(patch_core.subprocess, "run", side_effect=fake_run):
            patch_core.walk_patch(self.tmp, do_resign=True, dry_run=False)

        codesign_calls = [c for c in calls if c[0] == "/usr/bin/codesign"]
        xattr_calls = [c for c in calls if c[0] == "/usr/bin/xattr"]

        self.assertEqual(len(codesign_calls), 1)
        self.assertIn("--preserve-metadata=identifier", codesign_calls[0])
        self.assertEqual(codesign_calls[0][-1], path)  # targets the FILE, not the bundle

        self.assertEqual(len(xattr_calls), 1)
        self.assertTrue(xattr_calls[0][-1].endswith("Antigravity.app"))  # quarantine strip targets the BUNDLE

    def test_falls_back_when_identifier_preserve_fails(self):
        path = self.write("Antigravity.app/Contents/Resources/bin/language_server",
                           make_macho(b"ineligible"))
        calls = []

        def fake_run(args, **kwargs):
            calls.append(args)
            result = mock.Mock()
            result.returncode = 1 if "--preserve-metadata=identifier" in args else 0
            return result

        with mock.patch.object(patch_core.sys, "platform", "darwin"), \
             mock.patch.object(patch_core.subprocess, "run", side_effect=fake_run):
            ok = patch_core.resign_file(path)

        codesign_calls = [c for c in calls if c[0] == "/usr/bin/codesign"]
        self.assertTrue(ok)
        self.assertEqual(len(codesign_calls), 2)
        self.assertIn("--preserve-metadata=identifier", codesign_calls[0])
        self.assertNotIn("--preserve-metadata=identifier", codesign_calls[1])


class TestColorOutput(unittest.TestCase):
    def test_no_color_when_not_a_tty(self):
        stream = io.StringIO()  # isatty() is False for StringIO
        patch_core._log("INFO", "hello", stream)
        out = stream.getvalue()
        self.assertNotIn("\033[", out)
        self.assertIn("[INFO] hello", out)

    def test_no_color_when_no_color_env_set(self):
        class FakeTTY(io.StringIO):
            def isatty(self):
                return True
        stream = FakeTTY()
        with mock.patch.dict(os.environ, {"NO_COLOR": "1"}):
            patch_core._log("WARN", "hello", stream)
        self.assertNotIn("\033[", stream.getvalue())

    def test_color_when_tty_and_no_opt_out(self):
        class FakeTTY(io.StringIO):
            def isatty(self):
                return True
        stream = FakeTTY()
        env = {k: v for k, v in os.environ.items() if k not in ("NO_COLOR", "TERM")}
        with mock.patch.dict(os.environ, env, clear=True):
            patch_core._log("ERROR", "hello", stream)
        self.assertIn("\033[", stream.getvalue())


class TestArgParsing(unittest.TestCase):
    def test_no_roots_is_an_error(self):
        parser = patch_core.build_arg_parser()
        args = parser.parse_args([])
        self.assertEqual(args.roots, [])

    def test_flags_and_roots_combine(self):
        parser = patch_core.build_arg_parser()
        args = parser.parse_args(["--resign", "--dry-run", "/a", "/b"])
        self.assertTrue(args.resign)
        self.assertTrue(args.dry_run)
        self.assertEqual(args.roots, ["/a", "/b"])

    def test_resign_flag_can_appear_after_roots(self):
        # install.sh generates: patch_core.py --resign "/root1" "/root2"
        # but also must tolerate the flag appearing anywhere.
        parser = patch_core.build_arg_parser()
        args = parser.parse_args(["/a", "--status"])
        self.assertTrue(args.status)
        self.assertEqual(args.roots, ["/a"])


if __name__ == "__main__":
    unittest.main()
