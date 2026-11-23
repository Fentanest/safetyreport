import contextlib
import io
import os
from pathlib import Path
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
