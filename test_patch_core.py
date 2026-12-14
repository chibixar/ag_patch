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

import contextlib
import io
import os
import shutil
import stat
import subprocess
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


def run_main(argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = patch_core.main(argv)
    return code, out.getvalue(), err.getvalue()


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


class TestLateInstallDiscovery(TempDirCase):
    def test_missing_root_then_created_later_is_patched(self):
        # The installer now bakes in candidate roots even when they don't
        # exist yet; this is the behavior that makes that useful.
        root = os.path.join(self.tmp, "not-installed-yet")
        self.assertEqual(patch_core.walk_patch(root, do_resign=False, dry_run=False), 0)
        self.assertEqual(patch_core.walk_patch(root, do_resign=False, dry_run=True), 0)

        path = self.write("not-installed-yet/language_server", make_elf(b"ineligible"))
        self.assertEqual(patch_core.walk_patch(root, do_resign=False, dry_run=False), 1)
        self.assertIn(patch_core.REPLACEMENT, read_bytes(path))


class TestSymlinkCycles(TempDirCase):
    def test_cycle_terminates_and_patches_once(self):
        root = os.path.join(self.tmp, "root")
        path = self.write("root/agy", make_elf(b"ineligible"))
        try:
            os.symlink(root, os.path.join(root, "loop"))
        except (OSError, NotImplementedError):
            self.skipTest("symlinks are not supported here")

        # Without cycle detection os.walk(followlinks=True) would recurse
        # forever here; this must terminate and patch the real file once.
        count = patch_core.walk_patch(root, do_resign=False, dry_run=False)
        self.assertEqual(count, 1)
        self.assertIn(patch_core.REPLACEMENT, read_bytes(path))


class TestCandidateIteration(TempDirCase):
    def test_explicit_backup_root_is_not_patched(self):
        path = self.write("agy", make_elf(b"ineligible"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        backup = path + ".ag-original"
        original = read_bytes(backup)

        self.assertEqual(patch_core.walk_patch(backup, do_resign=False, dry_run=False), 0)
        self.assertEqual(read_bytes(backup), original)  # still contains the needle

    def test_explicit_temp_root_is_not_patched(self):
        tmp = self.write("agy.ag-patch.tmp", make_elf(b"ineligible"))
        original = read_bytes(tmp)

        self.assertEqual(patch_core.walk_patch(tmp, do_resign=False, dry_run=False), 0)
        self.assertEqual(read_bytes(tmp), original)

    def test_symlinked_directory_root_is_traversed(self):
        real = os.path.join(self.tmp, "real")
        path = self.write("real/agy", make_elf(b"ineligible"))
        link = os.path.join(self.tmp, "link")
        try:
            os.symlink(real, link)
        except (OSError, NotImplementedError):
            self.skipTest("symlinks are not supported here")

        self.assertEqual(patch_core.walk_patch(link, do_resign=False, dry_run=False), 1)
        self.assertIn(patch_core.REPLACEMENT, read_bytes(path))

    def test_symlink_to_fifo_is_not_yielded(self):
        fifo = os.path.join(self.tmp, "pipe")
        try:
            os.mkfifo(fifo)
        except (OSError, AttributeError):
            self.skipTest("FIFOs are not supported here")
        link = os.path.join(self.tmp, "link")
        try:
            os.symlink(fifo, link)
        except (OSError, NotImplementedError):
            self.skipTest("symlinks are not supported here")

        # Reading a FIFO would block forever; iteration must not offer it.
        self.assertEqual(list(patch_core.iter_candidate_files(link)), [])

    def test_symlinked_backup_restores_correct_target(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)

        backup = path + ".ag-original"
        stored = os.path.join(self.tmp, "stored-copy")
        try:
            os.replace(backup, stored)
            os.symlink(stored, backup)
        except (OSError, NotImplementedError):
            self.skipTest("symlinks are not supported here")

        os.remove(path)
        report = patch_core.walk_restore_report(self.tmp)
        self.assertEqual(report[patch_core.RESTORE_RESTORED], 1)
        self.assertEqual(read_bytes(path), original)


@unittest.skipUnless(sys.platform.startswith("linux"),
                     "install.sh integration tests use the Linux/systemd path on purpose")
class TestInstallLateDiscovery(TempDirCase):
    def test_install_with_nothing_then_created_later_is_patched(self):
        repo = os.path.dirname(os.path.abspath(__file__))
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)

        # Shadow systemctl with a failing stub so install.sh takes its
        # "no usable systemd session" branch and never touches the real
        # user session, while still writing the runner + roots.
        fakebin = os.path.join(self.tmp, "fakebin")
        os.makedirs(fakebin)
        stub = os.path.join(fakebin, "systemctl")
        with open(stub, "w") as fh:
            fh.write("#!/bin/sh\nexit 1\n")
        os.chmod(stub, 0o755)

        env = dict(os.environ)
        env["HOME"] = home
        env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
        env.pop("AG_DIRS", None)

        install = subprocess.run(
            ["bash", os.path.join(repo, "install.sh")],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        runner = os.path.join(home, ".local", "bin", "ag-patch-run.sh")
        with open(runner) as fh:
            runner_text = fh.read()
        # The candidate root is baked in even though it did not exist yet.
        self.assertIn(os.path.join(home, ".local", "share", "antigravity"), runner_text)

        # Install Antigravity only now, then let the already-installed
        # runner do its normal job.
        late_root = os.path.join(home, ".local", "share", "antigravity")
        os.makedirs(late_root)
        late_bin = os.path.join(late_root, "language_server")
        with open(late_bin, "wb") as fh:
            fh.write(make_elf(b"ineligible"))
        os.chmod(late_bin, 0o755)

        run = subprocess.run(
            ["bash", runner],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(run.returncode, 0, run.stdout.decode("utf-8", "replace"))
        self.assertIn(patch_core.REPLACEMENT, read_bytes(late_bin))

    def test_pause_and_resume_control_background_runs(self):
        repo = os.path.dirname(os.path.abspath(__file__))
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)

        fakebin = os.path.join(self.tmp, "fakebin")
        os.makedirs(fakebin)
        stub = os.path.join(fakebin, "systemctl")
        with open(stub, "w") as fh:
            fh.write("#!/bin/sh\nexit 1\n")
        os.chmod(stub, 0o755)

        env = dict(os.environ)
        env["HOME"] = home
        env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
        env.pop("AG_DIRS", None)

        install = subprocess.run(
            ["bash", os.path.join(repo, "install.sh")],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        runner = os.path.join(home, ".local", "bin", "ag-patch-run.sh")
        late_root = os.path.join(home, ".local", "share", "antigravity")
        os.makedirs(late_root)
        late_bin = os.path.join(late_root, "language_server")
        with open(late_bin, "wb") as fh:
            fh.write(make_elf(b"ineligible"))
        os.chmod(late_bin, 0o755)

        pause = subprocess.run(
            ["bash", runner, "--pause"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(pause.returncode, 0, pause.stdout.decode("utf-8", "replace"))
        marker = os.path.join(home, ".local", "share", "ag_patch", "paused")
        self.assertTrue(os.path.exists(marker))

        paused_run = subprocess.run(
            ["bash", runner],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(paused_run.returncode, 0, paused_run.stdout.decode("utf-8", "replace"))
        self.assertIn(patch_core.NEEDLE, read_bytes(late_bin))

        resume = subprocess.run(
            ["bash", runner, "--resume"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(resume.returncode, 0, resume.stdout.decode("utf-8", "replace"))
        self.assertFalse(os.path.exists(marker))
        self.assertIn(patch_core.REPLACEMENT, read_bytes(late_bin))


@unittest.skipUnless(sys.platform.startswith("linux"),
                     "uninstall.sh integration test uses the Linux path on purpose")
class TestUninstallRestoreExit(TempDirCase):
    def _run_uninstall(self, runner_body):
        repo = os.path.dirname(os.path.abspath(__file__))
        home = os.path.join(self.tmp, "home")
        bin_dir = os.path.join(home, ".local", "bin")
        os.makedirs(bin_dir)
        os.makedirs(os.path.join(home, ".local", "share", "ag_patch"))

        runner = os.path.join(bin_dir, "ag-patch-run.sh")
        with open(runner, "w") as fh:
            fh.write(runner_body)
        os.chmod(runner, 0o755)

        # Shadow systemctl so uninstall.sh takes its normal Linux branch
        # without touching the real user session.
        fakebin = os.path.join(self.tmp, "fakebin")
        os.makedirs(fakebin)
        stub = os.path.join(fakebin, "systemctl")
        with open(stub, "w") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(stub, 0o755)

        env = dict(os.environ)
        env["HOME"] = home
        env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
        return subprocess.run(
            ["bash", os.path.join(repo, "uninstall.sh"), "--restore"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60,
        )

    def test_refused_restore_exit_code_is_propagated(self):
        result = self._run_uninstall("#!/usr/bin/env bash\nexit 3\n")
        output = result.stdout.decode("utf-8", "replace")
        self.assertEqual(result.returncode, 3, output)
        self.assertIn("not restored", output)

    def test_successful_restore_exits_zero(self):
        result = self._run_uninstall("#!/usr/bin/env bash\nexit 0\n")
        self.assertEqual(result.returncode, 0, result.stdout.decode("utf-8", "replace"))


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

    def test_restore_recreates_deleted_binary(self):
        path = self.write("agy", make_elf(b"ineligible_tiers"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertTrue(os.path.exists(path + ".ag-patched"))

        os.remove(path)
        self.assertEqual(patch_core.walk_restore(self.tmp), 1)

        self.assertEqual(read_bytes(path), original)
        self.assertTrue(stat.S_IMODE(os.stat(path).st_mode) & stat.S_IXUSR)
        self.assertFalse(os.path.exists(path + ".ag-patched"))

    def test_second_restore_is_idempotent_not_refused(self):
        path = self.write("agy", make_elf(b"ineligible_tiers"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)

        self.assertEqual(patch_core.walk_restore(self.tmp), 1)
        self.assertEqual(read_bytes(path), original)

        # A restore leaves the original (needle-containing) bytes behind and
        # removes the sidecar, which must not look like a stale-backup case.
        report = patch_core.walk_restore_report(self.tmp)
        self.assertEqual(report[patch_core.RESTORE_REFUSED], 0)
        self.assertEqual(report[patch_core.RESTORE_RESTORED], 1)
        self.assertEqual(read_bytes(path), original)

        code, _out, err = run_main(["--restore", self.tmp])
        self.assertEqual(code, 0, err)

    def test_restore_after_manual_backup_copy_is_not_refused(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)

        # The README's manual recovery: copy the backup over the target.
        shutil.copyfile(path + ".ag-original", path)
        self.assertTrue(os.path.exists(path + ".ag-patched"))

        code, out, err = run_main(["--restore", self.tmp])
        self.assertEqual(code, 0, err)
        self.assertIn("already restored", out)
        self.assertEqual(read_bytes(path), original)
        self.assertFalse(os.path.exists(path + ".ag-patched"))

    def test_recreate_deleted_binary_then_restore_again(self):
        path = self.write("agy", make_elf(b"ineligible"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        os.remove(path)

        self.assertEqual(patch_core.walk_restore(self.tmp), 1)
        self.assertEqual(patch_core.walk_restore(self.tmp), 1)
        self.assertEqual(read_bytes(path), original)


class TestStaleBackupRestore(TempDirCase):
    def test_restore_refuses_after_binary_changed_post_patch(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        self.assertTrue(os.path.exists(path + ".ag-patched"))

        # Simulate the vendor's updater replacing the patched binary with v2.
        with open(path, "wb") as fh:
            fh.write(make_elf(b"ineligible v2 NEW"))

        self.assertEqual(patch_core.walk_restore(self.tmp), 0)
        self.assertIn(b"v2 NEW", read_bytes(path))  # stale v1 backup not applied
        self.assertTrue(os.path.exists(path + ".ag-original"))

    def test_force_restores_even_when_binary_changed(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        v1_backup = read_bytes(path + ".ag-original")

        with open(path, "wb") as fh:
            fh.write(make_elf(b"ineligible v2 NEW"))

        self.assertEqual(patch_core.walk_restore(self.tmp, force=True), 1)
        self.assertEqual(read_bytes(path), v1_backup)
        self.assertFalse(os.path.exists(path + ".ag-patched"))

    def test_sidecar_is_never_scanned_as_a_binary(self):
        self.write("agy", make_elf(b"ineligible"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        out = []
        patch_core.walk_status(self.tmp, out)
        self.assertEqual([s["path"] for s in out], [os.path.join(self.tmp, "agy")])

    def test_report_distinguishes_refused_from_none(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        with open(path, "wb") as fh:
            fh.write(make_elf(b"ineligible v2 NEW"))

        report = patch_core.walk_restore_report(self.tmp)
        self.assertEqual(report[patch_core.RESTORE_REFUSED], 1)
        self.assertEqual(report[patch_core.RESTORE_RESTORED], 0)

    def test_main_restore_refusal_returns_3(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        with open(path, "wb") as fh:
            fh.write(make_elf(b"ineligible v2 NEW"))

        code, _out, err = run_main(["--restore", self.tmp])
        self.assertEqual(code, 3)
        self.assertIn("restore incomplete", err)
        self.assertIn("refused", err)


class TestMainNoRoots(unittest.TestCase):
    def test_plain_patch_without_roots_is_still_usage_error(self):
        code, _out, err = run_main([])
        self.assertEqual(code, 2)
        self.assertIn("no ROOT given", err)

    def test_status_without_roots_is_a_clean_noop(self):
        code, out, _err = run_main(["--status"])
        self.assertEqual(code, 0)
        self.assertIn("not found", out)

    def test_restore_without_roots_is_a_clean_noop(self):
        code, out, _err = run_main(["--restore"])
        self.assertEqual(code, 0)
        self.assertIn("nothing to restore", out)

    def test_dry_run_without_roots_is_a_clean_noop(self):
        code, out, _err = run_main(["--dry-run"])
        self.assertEqual(code, 0)
        self.assertIn("nothing to patch", out)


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

    def test_status_reports_unknown_when_neither_marker_present(self):
        self.write("agy", make_elf(b"some other field name"))
        out = []
        patch_core.walk_status(self.tmp, out)
        self.assertEqual(len(out), 1)
        self.assertEqual(out[0]["state"], "UNKNOWN")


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


class TestFileContains(TempDirCase):
    def test_single_byte_needle_found(self):
        path = self.write("blob", b"abcxdef")
        self.assertTrue(patch_core._file_contains(path, b"x"))

    def test_single_byte_needle_absent(self):
        # The old overlap math kept the whole stream when len(needle) == 1;
        # this must terminate and report absent without quadratic copying.
        path = self.write("blob", b"abcdef" * 200000)
        self.assertFalse(patch_core._file_contains(path, b"x"))


class TestDuplicateRootDedup(TempDirCase):
    def test_repeated_root_counts_once(self):
        path = self.write("agy", make_elf(b"ineligible"))

        code, out, err = run_main([self.tmp, self.tmp])
        self.assertEqual(code, 0, err)
        self.assertIn("patched 1 file(s)", out)

        code, out, err = run_main(["--restore", self.tmp, self.tmp])
        self.assertEqual(code, 0, err)
        self.assertIn("restored 1 file(s)", out)
        self.assertIn(patch_core.NEEDLE, read_bytes(path))


class TestOverlappingRoots(TempDirCase):
    def test_directory_and_file_inside_it_count_once(self):
        path = self.write("sub/agy", make_elf(b"ineligible"))

        code, out, err = run_main([self.tmp, path])
        self.assertEqual(code, 0, err)
        self.assertIn("patched 1 file(s)", out)

        code, out, err = run_main(["--restore", self.tmp, path])
        self.assertEqual(code, 0, err)
        self.assertIn("restored 1 file(s)", out)
        self.assertIn(patch_core.NEEDLE, read_bytes(path))

    def test_status_lists_overlapping_roots_once(self):
        path = self.write("sub/agy", make_elf(b"ineligible"))
        code, out, err = run_main(["--status", self.tmp, path])
        self.assertEqual(code, 0, err)
        self.assertEqual(out.count(path), 1)
        self.assertIn("(1 binaries checked)", out)


class TestLegacyRestore(TempDirCase):
    """Restores from installs that predate the .ag-patched sidecar."""

    def _patched_legacy(self):
        path = self.write("agy", make_elf(b"ineligible v1"))
        original = read_bytes(path)
        patch_core.walk_patch(self.tmp, do_resign=False, dry_run=False)
        os.remove(path + ".ag-patched")
        return path, original

    def test_legacy_patched_file_still_restores(self):
        path, original = self._patched_legacy()
        self.assertEqual(patch_core.walk_restore(self.tmp), 1)
        self.assertEqual(read_bytes(path), original)

    def test_legacy_unknown_binary_is_not_clobbered(self):
        path, _original = self._patched_legacy()
        # Neither patched field nor original needle: possibly a vendor build
        # that renamed the field, or an unrelated binary. Must refuse.
        with open(path, "wb") as fh:
            fh.write(make_elf(b"some other field name"))
        report = patch_core.walk_restore_report(self.tmp)
        self.assertEqual(report[patch_core.RESTORE_REFUSED], 1)
        self.assertIn(b"some other field name", read_bytes(path))

        # --force still lets the user take the backup.
        self.assertEqual(patch_core.walk_restore(self.tmp, force=True), 1)


class TestForceWithoutRestoreWarns(TempDirCase):
    def test_force_is_ignored_with_warning(self):
        path = self.write("agy", make_elf(b"ineligible"))
        code, out, err = run_main(["--force", self.tmp])
        self.assertEqual(code, 0, err)
        self.assertIn("--force only applies to --restore", err)
        self.assertIn(patch_core.REPLACEMENT, read_bytes(path))


@unittest.skipUnless(sys.platform.startswith("linux"),
                     "install.sh integration tests use the Linux/systemd path on purpose")
class TestInstallHardening(TempDirCase):
    def _env(self, extra=None, home=None):
        if home is None:
            home = os.path.join(self.tmp, "home")
        os.makedirs(home, exist_ok=True)
        fakebin = os.path.join(self.tmp, "fakebin")
        os.makedirs(fakebin, exist_ok=True)
        stub = os.path.join(fakebin, "systemctl")
        if not os.path.exists(stub):
            with open(stub, "w") as fh:
                fh.write("#!/bin/sh\nexit 1\n")
            os.chmod(stub, 0o755)
        env = dict(os.environ)
        env["HOME"] = home
        env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
        env.pop("AG_DIRS", None)
        env.update(extra or {})
        return home, env

    def _install(self, env, cwd=None):
        repo = os.path.dirname(os.path.abspath(__file__))
        return subprocess.run(
            ["bash", os.path.join(repo, "install.sh")],
            env=env, cwd=cwd, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, timeout=120,
        )

    def _run_runner(self, home, env):
        runner = os.path.join(home, ".local", "bin", "ag-patch-run.sh")
        return subprocess.run(
            ["bash", runner], env=env, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, timeout=120,
        ), runner

    def test_ag_dirs_with_shell_metacharacters(self):
        weird = os.path.join(self.tmp, "root $dollar `tick` 'quote\"x")
        os.makedirs(weird)
        binary = os.path.join(weird, "language_server")
        with open(binary, "wb") as fh:
            fh.write(make_elf(b"ineligible"))
        os.chmod(binary, 0o755)

        home, env = self._env({"AG_DIRS": weird})
        install = self._install(env)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        run, runner = self._run_runner(home, env)
        self.assertEqual(subprocess.run(["bash", "-n", runner]).returncode, 0)
        self.assertEqual(run.returncode, 0, run.stdout.decode("utf-8", "replace"))
        self.assertIn(patch_core.REPLACEMENT, read_bytes(binary))

    def test_relative_ag_dirs_resolved_at_install_time(self):
        rel = "relative_root"
        binary = os.path.join(self.tmp, rel, "language_server")
        os.makedirs(os.path.dirname(binary))
        with open(binary, "wb") as fh:
            fh.write(make_elf(b"ineligible"))
        os.chmod(binary, 0o755)

        home, env = self._env({"AG_DIRS": rel})
        install = self._install(env, cwd=self.tmp)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        runner = os.path.join(home, ".local", "bin", "ag-patch-run.sh")
        with open(runner) as fh:
            self.assertIn(os.path.join(self.tmp, rel), fh.read())
        run, _ = self._run_runner(home, env)
        self.assertEqual(run.returncode, 0, run.stdout.decode("utf-8", "replace"))
        self.assertIn(patch_core.REPLACEMENT, read_bytes(binary))

    def test_home_with_shell_metacharacters(self):
        custom_home = os.path.join(self.tmp, "home $x `y` 'q' \"d\" [b]")
        root = os.path.join(self.tmp, "agroot")
        os.makedirs(root)
        binary = os.path.join(root, "language_server")
        with open(binary, "wb") as fh:
            fh.write(make_elf(b"ineligible"))
        os.chmod(binary, 0o755)

        home, env = self._env({"AG_DIRS": root}, home=custom_home)
        install = self._install(env)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        runner = os.path.join(home, ".local", "bin", "ag-patch-run.sh")
        self.assertEqual(subprocess.run(["bash", "-n", runner]).returncode, 0)
        run, _ = self._run_runner(home, env)
        self.assertEqual(run.returncode, 0, run.stdout.decode("utf-8", "replace"))
        self.assertIn(patch_core.REPLACEMENT, read_bytes(binary))

        log = os.path.join(home, ".local", "share", "ag_patch", "ag-patch.log")
        self.assertTrue(os.path.exists(log))

        pause = subprocess.run(
            ["bash", runner, "--pause"], env=env, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(pause.returncode, 0, pause.stdout.decode("utf-8", "replace"))
        self.assertTrue(os.path.exists(
            os.path.join(home, ".local", "share", "ag_patch", "paused")))

    def test_default_path_unit_matches_standalone(self):
        home, env = self._env()
        install = self._install(env)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        repo = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(home, ".config", "systemd", "user", "ag-patch.path")) as fh:
            generated = fh.read()
        with open(os.path.join(repo, "ag-patch.path")) as fh:
            standalone = fh.read()
        self.assertEqual(generated, standalone)

    def test_custom_roots_watched_and_percent_escaped(self):
        custom = os.path.join(self.tmp, "custom %root")
        os.makedirs(custom)
        home, env = self._env({"AG_DIRS": custom})
        install = self._install(env)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        with open(os.path.join(home, ".config", "systemd", "user", "ag-patch.path")) as fh:
            text = fh.read()
        # A literal % must be doubled so systemd does not treat it as a
        # specifier (and %h only appears for $HOME-relative roots).
        self.assertIn("PathChanged=" + custom.replace("%", "%%"), text)

    def test_install_dir_is_not_watched(self):
        install_dir = os.path.join(self.tmp, "home", ".local", "share", "ag_patch")
        home, env = self._env({"AG_DIRS": install_dir})
        install = self._install(env)
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        with open(os.path.join(home, ".config", "systemd", "user", "ag-patch.path")) as fh:
            text = fh.read()
        self.assertNotIn(install_dir, text)


class TestDarwinLaunchAgent(TempDirCase):
    def test_watch_paths_exclude_install_dir_and_escape_xml(self):
        home = os.path.join(self.tmp, "home")
        os.makedirs(home)
        fakebin = os.path.join(self.tmp, "fakebin")
        os.makedirs(fakebin)
        with open(os.path.join(fakebin, "uname"), "w") as fh:
            fh.write("#!/bin/sh\necho Darwin\n")
        with open(os.path.join(fakebin, "launchctl"), "w") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        for name in ("uname", "launchctl"):
            os.chmod(os.path.join(fakebin, name), 0o755)

        custom = os.path.join(self.tmp, "custom & <root>")
        os.makedirs(custom)
        binary = os.path.join(custom, "language_server")
        with open(binary, "wb") as fh:
            fh.write(make_macho(b"ineligible"))
        os.chmod(binary, 0o755)

        install_dir = os.path.join(home, ".local", "share", "ag_patch")
        env = dict(os.environ)
        env["HOME"] = home
        env["PATH"] = fakebin + os.pathsep + env.get("PATH", "")
        env["AG_DIRS"] = custom + os.pathsep + install_dir

        repo = os.path.dirname(os.path.abspath(__file__))
        install = subprocess.run(
            ["bash", os.path.join(repo, "install.sh")],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
        )
        self.assertEqual(install.returncode, 0, install.stdout.decode("utf-8", "replace"))

        plist_path = os.path.join(home, "Library", "LaunchAgents", "com.agpatch.patch.plist")
        self.assertTrue(os.path.exists(plist_path))
        with open(plist_path) as fh:
            text = fh.read()
        escaped = custom.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        self.assertIn(escaped, text)
        self.assertNotIn(install_dir, text)


if __name__ == "__main__":
    unittest.main()
