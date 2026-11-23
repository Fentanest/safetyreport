#!/usr/bin/env python3
"""Measure the lane command's minimum available host memory and disk space."""

import os
from pathlib import Path
import signal
import subprocess
import sys


def main(argv):
    if not argv:
        raise SystemExit("usage: measure_verify.py <command> [args...]")
    candidates = [Path.cwd(), Path(os.environ["RUNNER_TEMP"]), Path("/tmp")]
    volumes = {path.stat().st_dev: path for path in candidates}
    lowest_disk = {}
    lowest_memory = None
    samples = 0

    def sample():
        nonlocal lowest_memory, samples
        for line in Path("/proc/meminfo").read_text().splitlines():
            if line.startswith("MemAvailable:"):
                available = int(line.split()[1]) * 1024
                lowest_memory = available if lowest_memory is None else min(lowest_memory, available)
                break
        else:
            raise RuntimeError("MemAvailable missing from /proc/meminfo")
        for path in volumes.values():
            info = os.statvfs(path)
            available = info.f_bavail * info.f_frsize
            lowest_disk[path] = min(lowest_disk.get(path, available), available)
        samples += 1

    sample()
    with subprocess.Popen(argv) as child:
        def forward(number, _frame):
            child.send_signal(number)

        for number in (signal.SIGINT, signal.SIGTERM):
            signal.signal(number, forward)
        try:
            while True:
                try:
                    code = child.wait(timeout=5)
                    break
                except subprocess.TimeoutExpired:
                    sample()
        finally:
            sample()
            print(f"verify resources: samples={samples} min_mem_available_bytes={lowest_memory}")
            for path, available in lowest_disk.items():
                print(f"verify resources: path={path} min_disk_available_bytes={available}")
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
