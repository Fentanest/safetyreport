import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import check_disk
import workflow_scratch as scratch


class WorkflowScratchTest(unittest.TestCase):
    def setUp(self):
        raw = self.enterContext(tempfile.TemporaryDirectory(prefix="sr-workflow-test-"))
        self.base = Path(raw)
        self.runner_temp = self.base / "_temp"
        self.runner_temp.mkdir()
        self.env = self.base / "env"
        self.output = self.base / "output"
        self.enterContext(patch.dict(os.environ, {
            "RUNNER_TEMP": str(self.runner_temp), "GITHUB_ENV": str(self.env),
            "GITHUB_OUTPUT": str(self.output), "TMPDIR": "/previous-temp",
            "JAVA_TOOL_OPTIONS": "-Dprevious=true", "GRADLE_OPTS": "-Dprobe=true",
        }))
        self.log = self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.lease = [scratch.boot_id(), os.getpid(), os.getsid(0), scratch.process(os.getpid())[3]]
        self.stale = ["old-boot", *self.lease[1:]]

    def job(self, root, lease=None):
        job = Path(tempfile.mkdtemp(prefix="job-", dir=root))
        (job / "data").write_text("fixture")
        if lease is not None:
            (job / scratch.LEASE).write_text(json.dumps(lease))
        return job

    def test_sweep_reclaims_only_marked_inactive_jobs_in_this_runner(self):
        with scratch.locked_root() as (root, fd):
            abandoned = self.job(root, self.stale)
            live = self.job(root, self.lease)
            previous_pid_use = self.job(root, [*self.lease[:3], self.lease[3] + 1])
            unmarked = self.job(root)
            outside = self.job(self.base, self.stale)
            alias = root / "job-symlink0"
            alias.symlink_to(outside, target_is_directory=True)
            (abandoned / "external").symlink_to(outside, target_is_directory=True)
            linked_marker = self.job(root)
            (linked_marker / scratch.LEASE).symlink_to(outside / scratch.LEASE)
            mounted = self.job(root, self.stale)
            (mounted / "bound").mkdir()
            with patch.object(scratch, "mounts", return_value={str(mounted / "bound")}):
                self.assertEqual(scratch.sweep(root, fd), 1)
            self.assertFalse(abandoned.exists())
            self.assertFalse(previous_pid_use.exists())
            for preserved in (live, unmarked, outside, alias, linked_marker, mounted):
                self.assertTrue((preserved / "data").exists(), preserved)

    def test_scratch_root_must_not_be_a_symlink(self):
        (self.base / "sr-ci-scratch").symlink_to(self.runner_temp, target_is_directory=True)
        with self.assertRaises(OSError), scratch.locked_root():
            self.fail("opened a scratch root symlink")

    def test_actual_proc_fd_cwd_maps_exe_and_environment_protect_jobs(self):
        sleeper = """
import ctypes, os, sys
root, fd, mapped = [sys.stdin.readline().strip() for _ in range(3)]
os.chdir(root)
held = os.open(fd, os.O_RDONLY)
libc = ctypes.CDLL(None, use_errno=True)
libc.mmap.restype = ctypes.c_void_p
mapfd = os.open(mapped, os.O_RDONLY)
assert libc.mmap(None, 7, 1, 2, mapfd, 0) != ctypes.c_void_p(-1).value
os.close(mapfd)
print('ready', flush=True)
sys.stdin.readline()
"""
        with scratch.locked_root() as (root, fd):
            cwd, opened, mapped, exe, env = (self.job(root, self.stale) for _ in range(5))
            binary = exe / "sleep"
            shutil.copy2(shutil.which("sleep"), binary)
            with subprocess.Popen(
                [sys.executable, "-c", sleeper], stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, text=True, env=dict(os.environ, TMPDIR=str(env)),
            ) as child, subprocess.Popen(["sleep", "30"], executable=binary) as executable:
                try:
                    child.stdin.write(f"{cwd}\n{opened / 'data'}\n{mapped / 'data'}\n")
                    child.stdin.flush()
                    self.assertEqual(child.stdout.readline().strip(), "ready")
                    self.assertEqual(scratch.sweep(root, fd), 0)
                    for job in (cwd, opened, mapped, exe, env):
                        self.assertTrue(job.exists(), job)
                finally:
                    executable.terminate()
                    child.terminate()
            self.assertEqual(scratch.sweep(root, fd), 0)
            self.assertEqual(list(root.iterdir()), [])
            self.assertIn("removed_directories=5", self.log.getvalue())

    def test_d383_guard_still_blocks_after_sweeping(self):
        with scratch.locked_root() as (root, _):
            abandoned = self.job(root, self.stale)
        with patch.object(scratch, "worker_lease", return_value=self.lease), \
                patch.object(scratch, "disk_shortages", return_value=["low volume"]), \
                patch.object(sys, "argv", ["workflow_scratch.py", "prepare"]), \
                contextlib.redirect_stderr(io.StringIO()) as log:
            self.assertEqual(scratch.main(), 1)
        self.assertFalse(abandoned.exists())
        self.assertFalse(self.env.exists())
        self.assertIn(f"D383 disk guard: require 24 GiB and {check_disk.MIN_INODES:,}", log.getvalue())

    def test_prepare_export_finish_and_restore_the_previous_environment(self):
        def values(path):
            return dict(line.split("=", 1) for line in path.read_text().splitlines())

        with scratch.locked_root() as (root, _), patch.object(scratch, "disk_shortages", return_value=[]):
            scratch.prepare(root, self.lease)
            prepared = values(self.env)
            job = root / values(self.output)["directory"]
            other = self.job(root, self.stale)
        self.assertEqual(prepared["SR_CI_SCRATCH"], str(job))
        for key in scratch.TEMP_KEYS:
            self.assertEqual(prepared[key], str(job))
        self.assertIn(f"-Djava.io.tmpdir={job}", prepared["JAVA_TOOL_OPTIONS"])
        self.assertIn("-Dprevious=true", prepared["JAVA_TOOL_OPTIONS"])
        self.assertIn("-Dorg.gradle.daemon=false", prepared["GRADLE_OPTS"])
        self.assertIn("kotlin.compiler.execution.strategy=in-process", prepared["GRADLE_OPTS"])
        with patch.dict(os.environ, prepared), patch.object(scratch, "worker_lease", return_value=self.lease), \
                patch.object(sys, "argv", ["workflow_scratch.py", "finish", job.name]):
            self.assertEqual(scratch.main(), 0)
        self.assertEqual(values(self.env)["TMPDIR"], "/previous-temp")
        self.assertEqual(values(self.env)["JAVA_TOOL_OPTIONS"], "-Dprevious=true")
        self.assertTrue(other.exists())
        self.assertFalse(job.exists())

    def test_finish_refuses_path_traversal_and_foreign_lease(self):
        with scratch.locked_root() as (root, fd):
            other = self.job(root, self.stale)
            self.assertEqual(scratch.sweep(root, fd, current=other.name, own_lease=self.lease), 0)
        with patch.object(scratch, "worker_lease", return_value=self.lease), \
                patch.object(sys, "argv", ["workflow_scratch.py", "finish", f"../{other.name}"]), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(scratch.main(), 1)
        self.assertTrue(other.exists())

    def test_post_leaves_a_new_reference_seen_after_measurement(self):
        with scratch.locked_root() as (root, fd):
            job = self.job(root, self.lease)
            with patch.object(scratch, "references", side_effect=[set(), {job.name}]):
                self.assertEqual(scratch.sweep(root, fd, current=job.name, own_lease=self.lease), 0)
            self.assertTrue(job.exists())

    def test_killed_runner_worker_leaves_a_job_the_next_worker_can_reclaim(self):
        worker = """
import ctypes, os
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, sys.argv[1])
import workflow_scratch as scratch

assert ctypes.CDLL(None).prctl(15, b'Runner.Worker', 0, 0, 0) == 0
# The simulated step still discovers its real worker ancestor and start time.
if os.fork() == 0:
    sys.argv = ['workflow_scratch.py', 'prepare']
    with patch.object(scratch, 'disk_shortages', return_value=[]):
        raise SystemExit(scratch.main())
_, status = os.wait()
assert status == 0
print('ready', flush=True)
sys.stdin.readline()
"""
        with subprocess.Popen(
            [sys.executable, "-c", worker, str(Path(scratch.__file__).parent)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        ) as child:
            try:
                for line in child.stdout:
                    if line.strip() == "ready":
                        break
                else:
                    self.fail("simulated worker did not prepare scratch")
                job = self.base / "sr-ci-scratch" / self.output.read_text().strip().split("=", 1)[1]
                (job / "leftover").write_text("scratch data")
                with scratch.locked_root() as (root, fd):
                    scratch.sweep(root, fd)
                    self.assertTrue(job.exists())
            finally:
                child.kill()
            self.assertEqual(child.wait(), -signal.SIGKILL)
        with scratch.locked_root() as (root, fd):
            scratch.sweep(root, fd)
            self.assertFalse(job.exists())

    def test_installed_start_hook_sweeps_workflow_scratch_before_rechecking(self):
        gradle = check_disk.ROOT / "gradle"
        pub = check_disk.ROOT / "pub"
        with patch.dict(os.environ, {"GITHUB_WORKSPACE": str(self.base),
                                     "GRADLE_USER_HOME": str(gradle), "PUB_CACHE": str(pub)}), \
                patch.object(Path, "samefile", return_value=True), \
                patch.object(check_disk, "disk_shortages", side_effect=[["low"], []]) as guard, \
                patch.object(check_disk, "cache_shortages", return_value=[]), \
                patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertEqual(check_disk.preflight(), [])
        self.assertEqual(guard.call_count, 2)
        self.assertEqual(run.call_args_list[0].args[0],
                         [sys.executable, "-I", scratch.__file__, "sweep"])
        self.assertEqual(run.call_args_list[1].args[0][-2:], ["--apply", "--pre-job"])


if __name__ == "__main__":
    unittest.main()
