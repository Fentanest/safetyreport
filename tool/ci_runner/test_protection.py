import contextlib
import errno
import io
import os
from pathlib import Path
import shutil
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest.mock import patch

import check_disk
import clean_tmp


class CleanupPolicyTest(unittest.TestCase):
    def test_shared_flutter_directory_requires_mobile_listener(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            folder = home / "flutter_tools.ABCDEF"
            listener = folder / "flutter_test_listener.QWERTY" / "listener.dart"
            listener.parent.mkdir(parents=True)
            listener.write_text("file:///another-repository/test/example_test.dart")
            account = SimpleNamespace(pw_dir=tmp)
            self.assertFalse(clean_tmp.candidate(folder, account, scoped=False))
            self.assertTrue(clean_tmp.candidate(folder, account, scoped=True))
            prefix = home / "actions-runner/safetyreport-mobile/_work/safetyreport/safetyreport"
            listener.write_text(f"file://{prefix}/test/example_test.dart")
            self.assertTrue(clean_tmp.candidate(folder, account, scoped=False))

    def test_shared_robolectric_runtime_has_no_repository_provenance(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "robolectric-nativeruntime1234"
            folder.mkdir()
            self.assertFalse(clean_tmp.candidate(folder, None, scoped=False))
            self.assertTrue(clean_tmp.candidate(folder, None, scoped=True))

    def test_recent_descendant_symlink_or_mount_prevents_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "fixture"
            target.mkdir()
            file = target / "community.db"
            file.write_text("example")
            device = target.stat().st_dev
            self.assertIsNone(clean_tmp.inspect_tree(target, os.getuid(), device, time.time() - 1, set()))
            self.assertIsNone(clean_tmp.inspect_tree(target, os.getuid(), device, time.time(), {str(file)}))
            self.assertIsNotNone(clean_tmp.inspect_tree(target, os.getuid(), device, time.time(), set()))
            (target / "linked").symlink_to(file)
            self.assertIsNone(clean_tmp.inspect_tree(target, os.getuid(), device, time.time(), set()))


class SweepTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.scratch = self.root / "scratch"
        self.scratch.mkdir()
        self.account = SimpleNamespace(pw_uid=os.getuid(), pw_gid=os.getgid())
        self.in_use = self.enterContext(patch.object(clean_tmp, "in_use", return_value=(set(), set())))
        self.enterContext(patch.object(clean_tmp, "SCOPED", self.scratch))
        self.enterContext(patch.object(clean_tmp, "MIN_AGE", -60))
        # Production removal is tested separately. Keep the sweep tests runnable as the CI account.
        self.remove = self.enterContext(patch.object(
            clean_tmp, "remove", side_effect=lambda path, *_: shutil.rmtree(path),
        ))

    def fixture(self, suffix):
        path = self.scratch / f"sr_report_{suffix}"
        path.mkdir()
        (path / "community.db").write_text("example")
        return path

    def apply(self):
        args = SimpleNamespace(legacy=False, pre_job=False, apply=True)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            status = clean_tmp.sweep(args, self.account)
        return status, output.getvalue()

    def test_read_only_candidate_is_reported_each_sweep_without_blocking_the_next(self):
        blocked = self.fixture("AAAAAA")
        nested = blocked / "sub"
        nested.mkdir()
        (nested / "file").touch()
        nested.chmod(0o500)
        self.addCleanup(nested.chmod, 0o700)
        other = self.fixture("BBBBBB")
        status, log = self.apply()
        self.assertEqual(status, 1)
        self.assertTrue((blocked / "community.db").exists())
        self.assertTrue((nested / "file").exists())
        self.assertFalse(other.exists())
        self.assertIn(f"candidate failure phase=remove path={blocked}", log)
        self.assertIn("directory owner needs read, write and search access", log)
        self.assertIn("result removed_directories=1", log)
        self.assertIn("failed_candidates=1", log)
        status, log = self.apply()
        self.assertEqual(status, 1)
        self.assertIn(f"candidate failure phase=remove path={blocked}", log)
        self.assertIn("result removed_directories=0", log)
        self.assertIn("failed_candidates=1", log)

    def test_remove_oserror_is_reported_and_other_candidates_are_removed(self):
        blocked = self.fixture("AAAAAA")
        other = self.fixture("BBBBBB")

        def remove(path, *_):
            if path == blocked:
                raise PermissionError(errno.EACCES, "test refusal", path)
            shutil.rmtree(path)

        self.remove.side_effect = remove
        status, log = self.apply()
        self.assertEqual(status, 1)
        self.assertTrue(blocked.is_dir())
        self.assertFalse(other.exists())
        self.assertIn(f"candidate failure phase=remove path={blocked}", log)
        self.assertIn("test refusal", log)

    def test_candidate_inspection_oserror_does_not_stop_sweep(self):
        blocked = self.fixture("AAAAAA")
        other = self.fixture("BBBBBB")
        inspect = clean_tmp.inspect_tree

        def inspect_tree(path, *args, **kwargs):
            if path == blocked:
                raise PermissionError(errno.EACCES, "test unreadable child", path)
            return inspect(path, *args, **kwargs)

        with patch.object(clean_tmp, "inspect_tree", side_effect=inspect_tree):
            status, log = self.apply()
        self.assertEqual(status, 1)
        self.assertTrue(blocked.is_dir())
        self.assertFalse(other.exists())
        self.assertIn(f"candidate failure phase=inspect path={blocked}", log)
        self.assertIn("failed_candidates=1", log)

    def test_symlinks_hardlinks_unmarked_and_other_names_are_preserved(self):
        outside = self.root / "outside"
        outside.mkdir()
        precious = outside / "community.db"
        precious.write_text("keep")
        top_link = self.scratch / "sr_report_AAAAAA"
        top_link.symlink_to(outside, target_is_directory=True)
        inner_link = self.fixture("BBBBBB")
        (inner_link / "link").symlink_to(precious)
        hardlink = self.fixture("CCCCCC")
        os.link(precious, hardlink / "hardlink")
        unmarked = self.scratch / "sr_report_DDDDDD"
        unmarked.mkdir()
        unrelated = self.scratch / "ft-combined-EEEEE"
        unrelated.mkdir()
        valid = self.fixture("FFFFFF")
        status, _ = self.apply()
        self.assertEqual(status, 0)
        self.assertFalse(valid.exists())
        self.assertTrue(top_link.is_symlink())
        self.assertTrue((inner_link / "link").is_symlink())
        self.assertTrue((hardlink / "hardlink").is_file())
        self.assertTrue(unmarked.is_dir())
        self.assertTrue(unrelated.is_dir())
        self.assertEqual(precious.read_text(), "keep")

    def test_held_candidate_is_rechecked_before_removal(self):
        held = self.fixture("AAAAAA")
        other = self.fixture("BBBBBB")
        self.in_use.side_effect = [(set(), set()), (set(), {held})]
        status, _ = self.apply()
        self.assertEqual(status, 0)
        self.assertTrue(held.exists())
        self.assertFalse(other.exists())

    def test_worker_active_or_started_during_planning_skips_removal(self):
        target = self.fixture("AAAAAA")
        for snapshots in ([({42}, set())], [(set(), set()), ({42}, set())]):
            with self.subTest(snapshots=snapshots):
                self.in_use.side_effect = snapshots
                status, log = self.apply()
                self.assertEqual(status, 0)
                self.assertIn("skip cleanup:", log)
                self.assertTrue(target.is_dir())
                self.remove.assert_not_called()


class ProcessSafetyTest(unittest.TestCase):
    def test_proc_detects_worker_cwd_fd_maps_and_socket(self):
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp) / "proc"
            pid = proc / "42"
            (pid / "fd").mkdir(parents=True)
            root = Path("/var/lib/safetyreport-ci/tmp")
            (pid / "comm").write_text("Runner.Worker\n")
            (pid / "cwd").symlink_to(root / "cwd" / "subdir")
            (pid / "fd/4").symlink_to("/tmp/held-fd/community.db (deleted)")
            (pid / "maps").write_text(f"1000-2000 r--p 0000 00:00 1 {root}/held-map/library.so\n")
            (proc / "net").mkdir()
            (proc / "net/unix").write_text(
                f"Num RefCount Protocol Flags Type St Inode Path\n"
                f"0000 1 0 0 1 1 99 {root}/held-socket/socket\n",
            )
            with patch.object(clean_tmp, "PROC", proc):
                workers, held = clean_tmp.in_use([root])
            self.assertEqual(workers, {42})
            self.assertEqual(held, {root / name for name in ("cwd", "held-fd", "held-map", "held-socket")})

    def test_remove_rejects_replaced_candidate_before_changing_privileges(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            path = root / "candidate"
            path.mkdir()
            info = path.stat()
            expected = (info.st_ino, info.st_dev, info.st_ctime_ns)
            path.rename(root / "original")
            path.mkdir()
            marker = path / "keep"
            marker.touch()
            with patch.object(clean_tmp.os, "seteuid") as seteuid:
                with self.assertRaisesRegex(OSError, "candidate changed before deletion") as raised:
                    clean_tmp.remove(path, expected, None)
            self.assertEqual(raised.exception.errno, errno.ESTALE)
            seteuid.assert_not_called()
            self.assertTrue(marker.is_file())


class DiskGateTest(unittest.TestCase):
    def test_reserved_blocks_do_not_count_and_mount_is_checked_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            child = root / "different-path-same-volume"
            child.mkdir()
            stats = SimpleNamespace(f_bavail=23, f_bfree=30, f_frsize=check_disk.GIB,
                                    f_files=1_000_000, f_favail=300_000)
            with patch("check_disk.os.statvfs", return_value=stats) as statvfs:
                with contextlib.redirect_stdout(io.StringIO()):
                    problems = check_disk.disk_shortages([root, child])
            statvfs.assert_called_once_with(root)
            self.assertEqual(len(problems), 1)
            self.assertIn("23.00 GiB", problems[0])

    def test_inode_exhaustion_blocks_with_enough_bytes(self):
        stats = SimpleNamespace(f_bavail=50, f_frsize=check_disk.GIB,
                                f_files=1_000_000, f_favail=42)
        with patch("check_disk.os.statvfs", return_value=stats):
            with contextlib.redirect_stdout(io.StringIO()):
                problems = check_disk.disk_shortages([Path("/")])
        self.assertEqual(len(problems), 1)
        self.assertIn("42 free inodes", problems[0])


if __name__ == "__main__":
    unittest.main()
