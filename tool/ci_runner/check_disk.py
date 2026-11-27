#!/usr/bin/env python3
"""Fail the job before checkout if its mobile runner lacks disk headroom."""

import os
import pwd
import subprocess
import sys
from pathlib import Path

GIB = 1024**3
ROOT = Path("/var/lib/safetyreport-ci")
MIN_FREE = 24 * GIB
MIN_INODES = 200_000
CACHE_LIMITS = {ROOT / "gradle": 16 * GIB, ROOT / "pub": 2 * GIB}
CLEANER = "/usr/local/libexec/safetyreport-ci/clean_tmp.py"


def disk_shortages(paths):
    problems = []
    devices = set()
    for path in paths:
        device = path.stat().st_dev
        if device in devices:
            continue
        devices.add(device)
        fs = os.statvfs(path)
        free = fs.f_bavail * fs.f_frsize
        print(f"SafetyReport disk check: {path} free={free / GIB:.2f} GiB inodes={fs.f_favail}", flush=True)
        if free < MIN_FREE or (fs.f_files and fs.f_favail < MIN_INODES):
            problems.append(f"{path}: {free / GIB:.2f} GiB and {fs.f_favail} free inodes")
    return problems


def cache_shortages():
    problems = []
    for path, limit in CACHE_LIMITS.items():
        output = subprocess.check_output(
            ["/usr/bin/du", "-sx", "-B1", "--", path], timeout=30, text=True,
        )
        size = int(output.split()[0])
        print(f"SafetyReport cache check: {path} size={size / GIB:.2f} GiB limit={limit / GIB:g} GiB", flush=True)
        if size > limit:
            problems.append(f"{path} is over its {limit / GIB:g} GiB limit")
    return problems


def preflight():
    temp = Path(os.environ["RUNNER_TEMP"])
    if not Path("/tmp").samefile(ROOT / "tmp"):
        raise ValueError("the mobile runner must bind its private temp directory at /tmp")
    for var, path in (("GRADLE_USER_HOME", ROOT / "gradle"), ("PUB_CACHE", ROOT / "pub")):
        if not os.environ.get(var) or Path(os.environ[var]) != path:
            raise ValueError(f"{var} must point to {path}")

    home = Path.home()
    workspace = Path(os.environ["GITHUB_WORKSPACE"])
    paths = [
        temp, workspace if workspace.exists() else workspace.parent,
        ROOT / "tmp", *CACHE_LIMITS,
        Path(os.environ.get("ANDROID_HOME") or home / "Android/Sdk"),
    ]
    flutter_sdk = home / "development/flutter-3.47.5/bin/cache"
    if flutter_sdk.exists():
        paths.append(flutter_sdk)
    # GitHub initializes RUNNER_TEMP before the start hook. Its sibling is
    # the default tool cache, which setup-java and other actions can grow.
    tool_cache = Path(os.environ.get("RUNNER_TOOL_CACHE") or temp.parent / "_tool")
    if tool_cache.exists():
        paths.append(tool_cache)
    if problems := disk_shortages(paths):
        print("SafetyReport disk check: attempting aged mobile scratch cleanup", flush=True)
        user = pwd.getpwuid(os.getuid()).pw_name
        # The runner hook can block before checkout. Use the installed copy
        # to recover abandoned workflow scratch before the second disk check.
        workflow_scratch = Path(__file__).with_name("workflow_scratch.py")
        if workflow_scratch.is_file():
            try:
                result = subprocess.run(
                    [sys.executable, "-I", str(workflow_scratch), "sweep"], timeout=120,
                )
                if result.returncode:
                    print(f"SafetyReport workflow scratch cleanup exited {result.returncode}", flush=True)
            except subprocess.TimeoutExpired:
                print("SafetyReport workflow scratch cleanup exceeded 120 seconds", flush=True)
        try:
            result = subprocess.run(
                ["/usr/bin/sudo", "-n", "/usr/bin/python3", "-I", CLEANER,
                 "--owner", user, "--apply", "--pre-job"], timeout=120,
            )
            if result.returncode:
                print(f"SafetyReport scratch cleanup exited {result.returncode}", flush=True)
        except subprocess.TimeoutExpired:
            print("SafetyReport scratch cleanup exceeded 120 seconds", flush=True)
        problems = disk_shortages(paths)
    return problems + cache_shortages()


def main():
    try:
        problems = preflight()
    except (OSError, KeyError, ValueError, subprocess.SubprocessError) as error:
        print(f"::error::SafetyReport runner preflight could not verify disk safety: {error}", file=sys.stderr)
        return 1
    if problems:
        print(f"::error::SafetyReport runner disk guard blocked this job. Required per volume: "
              f"{MIN_FREE / GIB:g} GiB free and {MIN_INODES:,} inodes. "
              f"{'. '.join(problems)}. See tool/ci_runner/README.md.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
