#!/usr/bin/env python3
"""Isolate and reclaim per-job scratch on the two Linux mobile runners."""

import argparse
import errno
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
from contextlib import contextmanager

# The installed D383 hook invokes this script in isolated Python mode.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_disk import GIB, MIN_FREE, MIN_INODES, disk_shortages
from clean_tmp import PROC, mounts

JOB_NAME = re.compile(r"job-[a-z0-9_]{8}")
LEASE = ".worker"
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
GONE = (FileNotFoundError, ProcessLookupError)
TEMP_KEYS = ("TMPDIR", "TEMP", "TMP", "SQLITE_TMPDIR")
OPTION_KEYS = ("JAVA_TOOL_OPTIONS", "GRADLE_OPTS")
ORIGINAL_ENV = "SR_CI_ORIGINAL_TEMP_ENV"


def process(pid):
    # comm may contain spaces or closing parentheses. The last ')' ends it.
    fields = (PROC / str(pid) / "stat").read_text().rsplit(")", 1)[1].split()
    return fields[0], int(fields[1]), int(fields[3]), int(fields[19])


def worker_lease():
    pid = os.getppid()
    while pid > 1:
        proc = PROC / str(pid)
        _, parent, session, start = process(pid)
        if proc.stat().st_uid == os.getuid() and (proc / "comm").read_text().strip() == "Runner.Worker":
            return [boot_id(), pid, session, start]
        pid = parent
    raise ValueError("expected a Runner.Worker ancestor owned by the mobile runner")


def boot_id():
    return (PROC / "sys/kernel/random/boot_id").read_text().strip()


def active(lease, boot):
    job_boot, pid, _, job_start = lease
    if job_boot != boot:
        return False
    try:
        state, _, _, start = process(pid)
        return state not in ("Z", "X") and start == job_start
    except GONE:
        return False


@contextmanager
def locked_root():
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    if runner_temp != runner_temp.resolve(strict=True) or not runner_temp.is_dir():
        raise ValueError("RUNNER_TEMP must be a canonical runner directory")
    # GitHub empties RUNNER_TEMP itself at job boundaries, without this tool's
    # process checks. The mobile runner has its own work directory on each host.
    root = runner_temp.parent / "sr-ci-scratch"
    root.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(root, DIR_FLAGS)
    try:
        info = os.fstat(fd)
        if (info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700
                or info.st_dev != root.parent.stat().st_dev or str(root) in mounts()):
            raise ValueError("invalid owner, permissions or filesystem for mobile scratch root")
        fcntl.flock(fd, fcntl.LOCK_EX)
        if not os.path.samestat(info, root.lstat()):
            raise ValueError("mobile scratch root changed while locking")
        yield root, fd
    finally:
        os.close(fd)


def read_lease(root_fd, name, info):
    job_fd = os.open(name, DIR_FLAGS, dir_fd=root_fd)
    try:
        if not os.path.samestat(info, os.fstat(job_fd)):
            return None
        try:
            fd = os.open(LEASE, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=job_fd)
        except OSError as error:
            if error.errno in (errno.ENOENT, errno.ELOOP):
                return None
            raise
        with os.fdopen(fd, "rb") as stream:
            marker = os.fstat(stream.fileno())
            if not (stat.S_ISREG(marker.st_mode) and marker.st_uid == os.getuid()
                    and marker.st_nlink == 1 and 0 < marker.st_size <= 256):
                return None
            try:
                lease = json.loads(stream.read(257))
            except ValueError:
                return None
        if (isinstance(lease, list) and len(lease) == 4 and isinstance(lease[0], str)
                and all(type(value) is int and value > 0 for value in lease[1:])):
            return lease
        return None
    finally:
        os.close(job_fd)


def references(root, names, sessions):
    """Find live path references, including inherited job environment and mmap."""
    prefix = os.fsencode(str(root)) + b"/"
    # A literal slash or token boundary must follow the candidate basename.
    pattern = re.compile(re.escape(prefix) + rb"(job-[a-z0-9_]{8})(?=[/\x00\s'\"]|$)")
    held = set()

    def record(data):
        held.update(os.fsdecode(match) for match in pattern.findall(data))

    def inspect_inaccessible(proc):
        # Linux hides references from protected services. Fail closed for
        # the relevant worker's session and check visible refs host-wide.
        try:
            return process(int(proc.name))[2] in sessions
        except GONE:
            return False

    for proc in PROC.iterdir():
        if not proc.name.isdigit() or int(proc.name) == os.getpid():
            continue
        try:
            record((proc / "cmdline").read_bytes())
            for attr in ("cwd", "root", "exe", "fd", "maps", "environ"):
                try:
                    path = proc / attr
                    if attr in ("maps", "environ"):
                        record(path.read_bytes())
                    elif attr == "fd":
                        for entry in path.iterdir():
                            try:
                                record(os.fsencode(os.readlink(entry)))
                            except GONE:
                                continue
                    else:
                        record(os.fsencode(os.readlink(path)))
                except GONE:
                    continue
                except PermissionError:
                    if inspect_inaccessible(proc):
                        return names
        except GONE:
            continue
        except PermissionError:
            if inspect_inaccessible(proc):
                return names
    record((PROC / "net/unix").read_bytes())
    return held & names


def allocated_bytes(path, device, mountpoints):
    info = path.lstat()
    if info.st_dev != device or str(path) in mountpoints:
        raise ValueError("nested filesystem or mount")
    size = info.st_blocks * 512
    if stat.S_ISDIR(info.st_mode):
        if info.st_uid != os.getuid() or info.st_mode & 0o700 != 0o700:
            raise ValueError("directory is not writable by the runner")
        for child in path.iterdir():
            size += allocated_bytes(child, device, mountpoints)
    return size


def sweep(root, fd, *, current=None, own_lease=None):
    """Remove abandoned directories, or only the current job at its post step."""
    candidates = {}
    device = os.fstat(fd).st_dev
    mountpoints = mounts()
    boot = boot_id()
    failures = 0
    for name in ([current] if current else os.listdir(fd)):
        if not JOB_NAME.fullmatch(name):
            continue
        path = root / name
        try:
            info = path.lstat()
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
                    or stat.S_IMODE(info.st_mode) != 0o700 or info.st_dev != device
                    or str(path) in mountpoints):
                continue
            lease = read_lease(fd, name, info)
            if lease is None or (lease != own_lease if current else active(lease, boot)):
                continue
            candidates[name] = (info, lease)
        except GONE:
            continue
        except OSError as error:
            print(f"::warning::SafetyReport scratch could not inspect {name}: {error}", flush=True)
            failures += 1

    names = set(candidates)
    sessions = {lease[2] for _, lease in candidates.values() if lease[0] == boot}
    held = references(root, names, sessions) if names else set()
    sizes = {}
    for name in sorted(names - held):
        try:
            sizes[name] = allocated_bytes(root / name, device, mountpoints)
        except (OSError, ValueError) as error:
            print(f"::warning::SafetyReport scratch preserved {name}: {error}", flush=True)
            failures += 1
    if sizes:
        held.update(references(root, set(sizes), sessions))
    removed = total = 0
    for name in sorted(set(sizes) - held):
        try:
            previous, lease = candidates[name]
            now = os.stat(name, dir_fd=fd, follow_symlinks=False)
            if (not os.path.samestat(now, previous) or now.st_ctime_ns != previous.st_ctime_ns
                    or (not current and active(lease, boot))):
                continue
            shutil.rmtree(name, dir_fd=fd)
            removed += 1
            total += sizes[name]
        except OSError as error:
            print(f"::warning::SafetyReport scratch could not remove {name}: {error}", flush=True)
            failures += 1
    usage = os.statvfs(root)
    print(f"SafetyReport scratch: removed_directories={removed} removed_allocated_bytes={total} "
          f"referenced_directories={len(held)} failed_directories={failures} "
          f"free_bytes={usage.f_bavail * usage.f_frsize} free_inodes={usage.f_favail}", flush=True)
    return failures


def prepare(root, lease):
    if problems := disk_shortages([root]):
        raise ValueError(f"D383 disk guard: require {MIN_FREE / GIB:g} GiB and "
                         f"{MIN_INODES:,} free inodes per volume. {'. '.join(problems)}")
    scratch = Path(tempfile.mkdtemp(prefix="job-", dir=root))
    with (scratch / LEASE).open("x") as marker:
        json.dump(lease, marker)
    # HotSpot adds JAVA_TOOL_OPTIONS before explicit JVM arguments. Test
    # fixtures may still use -Djava.io.tmpdir for a subdirectory of the job.
    if any(char in str(scratch) for char in "\r\n\""):
        raise ValueError("scratch path contains an unsupported JVM option character")
    pairs = {
        "SR_CI_SCRATCH": str(scratch),
        **dict.fromkeys(TEMP_KEYS, str(scratch)),
        "JAVA_TOOL_OPTIONS": f'{os.environ.get("JAVA_TOOL_OPTIONS", "")} "-Djava.io.tmpdir={scratch}"'.strip(),
        "GRADLE_OPTS": (os.environ.get("GRADLE_OPTS", "")
                        + " -Dorg.gradle.daemon=false"
                        + " -Dorg.gradle.project.kotlin.compiler.execution.strategy=in-process").strip(),
    }
    original = {key: os.environ.get(key, "") for key in (*TEMP_KEYS, *OPTION_KEYS)}
    # Publish the cleanup handle first. The next job can also recover it using
    # the lease if cancellation interrupts this step before env import.
    with open(os.environ["GITHUB_OUTPUT"], "a") as outputs:
        print(f"directory={scratch.name}", file=outputs)
    publish_env({**pairs, ORIGINAL_ENV: json.dumps(original)})
    print(f"SafetyReport scratch ready: {scratch}", flush=True)


def publish_env(pairs):
    if any("\n" in value or "\r" in value for value in pairs.values()):
        raise ValueError("scratch environment values must be single-line")
    with open(os.environ["GITHUB_ENV"], "a") as env:
        for key, value in pairs.items():
            print(f"{key}={value}", file=env)


def restore_env():
    # Action post hooks still run after our final YAML step.
    if saved := os.environ.get(ORIGINAL_ENV):
        original = json.loads(saved)
        publish_env({key: original[key] for key in (*TEMP_KEYS, *OPTION_KEYS)}
                    | {"SR_CI_SCRATCH": "", ORIGINAL_ENV: ""})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("phase", choices=("prepare", "finish", "sweep"))
    parser.add_argument("directory", nargs="?")
    args = parser.parse_args()
    try:
        if args.phase == "finish" and not args.directory:
            return 0  # Checkout or preparation did not publish a directory.
        if not shutil.rmtree.avoids_symlink_attacks:
            raise ValueError("safe fd-relative rmtree is unavailable")
        lease = worker_lease()
        with locked_root() as (root, fd):
            if args.phase == "finish":
                if not JOB_NAME.fullmatch(args.directory):
                    raise ValueError("invalid job scratch handle")
                restore_env()
                return int(bool(sweep(root, fd, current=args.directory, own_lease=lease)))
            failures = sweep(root, fd)
            if args.phase == "prepare":
                prepare(root, lease)
                return 0
            return int(bool(failures))
    except (KeyError, OSError, ValueError) as error:
        print(f"::error::SafetyReport workflow scratch: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
