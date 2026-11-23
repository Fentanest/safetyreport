#!/usr/bin/env python3
"""Reclaim aged SafetyReport fixtures from a Linux runner host."""

import argparse
import errno
import fcntl
import os
import pwd
import re
import shutil
import stat
import sys
import time
from pathlib import Path

MIN_AGE = 48 * 3600
LEGACY = Path("/tmp")
SCOPED = Path("/var/lib/safetyreport-ci/tmp")
LOCK = SCOPED.parent / ".cleanup.lock"
PROC = Path("/proc")

DART_DB = re.compile(r"(?:sr_report_|sr_t6_up_|auth-fence-)[A-Z]{6}")
DB_LOCK = re.compile(r"db-coordinator-[0-9]+")
ROBO_FIXTURE = re.compile(
    r"robolectric-(?:ControlRecoveryStageProcessFixture|StartupObservationProcessFixture|"
    r"ControlFaultProcessFixture|ControlRecoveryNativeHostFixture)_[A-Za-z0-9_]+"
)
ROBO_GENERIC = re.compile(r"robolectric-(?:nativeRuntime|nativeruntime|no-test-yet)[0-9]+")
VERIFY_ROOT = re.compile(r"sr-verification-[A-Za-z0-9]{8}")
FLUTTER_TOOLS = re.compile(r"flutter_tools\.[A-Z]{6}")


def candidate(path, account, scoped):
    name = path.name
    children = {p.name for p in path.iterdir()}
    if DART_DB.fullmatch(name):
        return "community.db" in children
    if DB_LOCK.fullmatch(name):
        return children == {"personal.db.file-storage-connection.lock"}
    if ROBO_FIXTURE.fullmatch(name):
        return "com.fentanest.community_attestation.test-dataDir" in children
    if FLUTTER_TOOLS.fullmatch(name):
        if scoped:
            return True
        mobile_checkout = Path(account.pw_dir) / (
            "actions-runner/safetyreport-mobile/_work/safetyreport/safetyreport"
        )
        marker = os.fsencode(str(mobile_checkout) + "/")
        for listener in path.glob("flutter_test_listener.*/listener.dart"):
            if listener.is_file():
                with listener.open("rb") as stream:
                    if marker in stream.read(65536):
                        return True
        return False
    return scoped and (ROBO_GENERIC.fullmatch(name) or VERIFY_ROOT.fullmatch(name))


def mounts():
    with open("/proc/self/mountinfo") as stream:
        return {
            re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), line.split()[4])
            for line in stream
        }


def inspect_tree(path, uid, device, before, mountpoints, *, for_removal=False):
    """Return allocated bytes, or None if the directory is outside policy."""
    def measure(node):
        if str(node) in mountpoints:
            raise ValueError("mount point")
        info = node.lstat()
        if (info.st_dev != device or info.st_uid != uid
                or max(info.st_mtime, info.st_ctime) > before):
            raise ValueError("recent file, different owner or filesystem")
        if stat.S_ISDIR(info.st_mode):
            if for_removal and info.st_mode & stat.S_IRWXU != stat.S_IRWXU:
                # Check the whole tree before rmtree can remove any of it.
                raise PermissionError(errno.EACCES, "directory owner needs read, write and search access", node)
            return info.st_blocks * 512 + sum(measure(child) for child in node.iterdir())
        if not (stat.S_ISREG(info.st_mode) and info.st_nlink == 1):
            raise ValueError("non-regular or shared file")
        return info.st_blocks * 512

    try:
        if not stat.S_ISDIR(path.lstat().st_mode):
            return None
        return measure(path)
    except (FileNotFoundError, ValueError):
        return None


def in_use(roots):
    """Check references without printing process paths or command lines."""
    def matching(path):
        for root in roots:
            for prefix in (str(root) + "/", "/tmp/"):
                if path.startswith(prefix):
                    name = path[len(prefix):].split("/", 1)[0].removesuffix(" (deleted)")
                    yield root / name

    held = set()
    workers = set()
    for proc in PROC.iterdir():
        if not proc.name.isdigit():
            continue
        try:
            if (proc / "comm").read_text().strip() == "Runner.Worker":
                workers.add(int(proc.name))
            for attr in ("cwd", "root", "exe"):
                try:
                    held.update(matching(os.readlink(proc / attr)))
                except FileNotFoundError:
                    continue
            for fd in (proc / "fd").iterdir():
                try:
                    held.update(matching(os.readlink(fd)))
                except FileNotFoundError:
                    continue
            with (proc / "maps").open() as stream:
                for line in stream:
                    fields = line.split(maxsplit=5)
                    if len(fields) == 6:
                        held.update(matching(fields[5].rstrip("\n")))
        except (FileNotFoundError, ProcessLookupError):
            continue
    with (PROC / "net/unix").open() as stream:
        next(stream)
        for line in stream:
            fields = line.split(maxsplit=7)
            if len(fields) == 8:
                held.update(matching(fields[7].rstrip("\n")))
    return workers, held


def pre_job_worker(uid):
    """Allow only the caller's worker before it runs any user steps."""
    pid = os.getppid()
    while pid > 1:
        proc = PROC / str(pid)
        if (proc / "comm").read_text().strip() == "Runner.Worker":
            if proc.stat().st_uid == uid:
                return {pid}
            break
        for line in (proc / "status").read_text().splitlines():
            if line.startswith("PPid:"):
                pid = int(line.split()[1])
                break
        else:
            break
    raise RuntimeError("pre-job cleanup requires a Runner.Worker ancestor owned by the runner account")


def remove(path, expected, account):
    # Remove only as the runner account. rmtree uses directory descriptors and
    # never follows symlinks. The parent is a configured scratch directory.
    parent_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        current = os.stat(path.name, dir_fd=parent_fd, follow_symlinks=False)
        if (current.st_ino, current.st_dev, current.st_ctime_ns) != expected:
            raise OSError(errno.ESTALE, "candidate changed before deletion", path)
        try:
            os.setegid(account.pw_gid)
            os.seteuid(account.pw_uid)
            shutil.rmtree(path.name, dir_fd=parent_fd)
        finally:
            try:
                os.seteuid(0)
                os.setegid(0)
            except OSError as error:
                raise RuntimeError("failed to restore cleanup privileges") from error
    finally:
        os.close(parent_fd)


def sweep(args, account):
    allowed_worker = pre_job_worker(account.pw_uid) if args.pre_job else set()
    bases = (LEGACY, SCOPED) if args.legacy else (SCOPED,)
    roots = [root for root in bases if root.is_dir() and not root.is_symlink()]
    if not roots:
        raise RuntimeError("no configured scratch directory exists")
    limit = time.time() - MIN_AGE
    mountpoints = mounts()
    candidates = []
    failures = 0
    for root in roots:
        usage = shutil.disk_usage(root)
        vfs = os.statvfs(root)
        percent = 100 * usage.used / (usage.used + usage.free)
        print(f"volume path={root} used={percent:.1f}% free_bytes={usage.free} "
              f"free_inodes={vfs.f_favail}", flush=True)
        for path in sorted(root.iterdir()):
            try:
                info = path.lstat()
                if (not stat.S_ISDIR(info.st_mode) or info.st_uid != account.pw_uid
                        or max(info.st_mtime, info.st_ctime) > limit):
                    continue
                if not any(pattern.fullmatch(path.name) for pattern in
                           (DART_DB, DB_LOCK, ROBO_FIXTURE, ROBO_GENERIC, VERIFY_ROOT, FLUTTER_TOOLS)):
                    continue
                size = inspect_tree(path, account.pw_uid, root.stat().st_dev, limit, mountpoints)
                if size is not None and candidate(path, account, root == SCOPED):
                    candidates.append((path, (info.st_ino, info.st_dev, info.st_ctime_ns), size))
            except FileNotFoundError:
                continue
            except OSError as error:
                failures += 1
                print(f"candidate failure phase=inspect path={path} error={str(error)!r}", flush=True)

    workers, held = in_use(roots)
    if args.apply and workers - allowed_worker:
        print(f"skip cleanup: {len(workers - allowed_worker)} Runner.Worker process(es) active", flush=True)
        return int(bool(failures))
    removable = [(p, identity, size) for p, identity, size in candidates if p not in held]
    for path, _, size in removable:
        print(f"candidate bytes={size} path={path}")
    print(f"plan directories={len(removable)} open_excluded={len(candidates)-len(removable)}", flush=True)
    removed = total = 0
    if args.apply:
        workers, held = in_use(roots)
        if workers - allowed_worker:
            print(f"skip cleanup: {len(workers - allowed_worker)} Runner.Worker process(es) started", flush=True)
            return int(bool(failures))
        for path, identity, size in removable:
            try:
                if path in held or inspect_tree(
                    path, account.pw_uid, identity[1], limit, mountpoints, for_removal=True,
                ) != size:
                    continue
                remove(path, identity, account)
            except OSError as error:
                failures += 1
                print(f"candidate failure phase=remove path={path} error={str(error)!r}", flush=True)
                continue
            removed += 1
            total += size
            print(f"removed bytes={size} path={path}", flush=True)
    print(f"result removed_directories={removed} removed_allocated_bytes={total} failed_candidates={failures}",
          flush=True)
    return int(bool(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--owner", required=True, help="runner service account")
    parser.add_argument("--apply", action="store_true", help="delete after logging the plan")
    parser.add_argument("--legacy", action="store_true", help="also inspect confirmed mobile fixtures in host /tmp")
    parser.add_argument("--pre-job", action="store_true", help="permit the calling worker before its job")
    args = parser.parse_args()
    if args.pre_job and args.legacy:
        parser.error("pre-job cleanup is limited to the mobile runner's private temp directory")
    account = pwd.getpwnam(args.owner)
    if not shutil.rmtree.avoids_symlink_attacks or os.geteuid() != 0 or not account.pw_uid:
        parser.error("requires root process inspection, a non-root runner and safe rmtree")
    os.setgroups([])
    try:
        with os.fdopen(os.open(LOCK, os.O_CREAT | os.O_WRONLY | os.O_NOFOLLOW, 0o600), "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print("skip cleanup: another sweep is active")
                return
            return sweep(args, account)
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"SafetyReport cleanup stopped: {error}\n")


if __name__ == "__main__":
    sys.exit(main())
