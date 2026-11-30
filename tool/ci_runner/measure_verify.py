#!/usr/bin/env python3
"""Measure host CPU utilization and minimum available memory and disk space."""

import os
from pathlib import Path
import signal
import subprocess
import sys
import time


def cpu_ticks():
    # /proc/stat counts guest time in user/nice already. Treat iowait and
    # steal as unavailable time, not CPU time used by the host's work.
    with Path("/proc/stat").open() as stat:
        user, nice, system, idle, iowait, irq, softirq, steal = map(int, stat.readline().split()[1:9])
    busy = user + nice + system + irq + softirq
    return busy, busy + idle + iowait + steal


def cpu_percent(start, end):
    busy = end[0] - start[0]
    total = end[1] - start[1]
    return 100 * busy / total if total > 0 else 0


def main(argv):
    if not argv:
        raise SystemExit("usage: measure_verify.py <command> [args...]")
    candidates = [Path.cwd(), Path(os.environ["RUNNER_TEMP"]), Path("/tmp")]
    volumes = {path.stat().st_dev: path for path in candidates}
    lowest_disk = {}
    lowest_memory = None
    samples = 0
    started_at = window_at = time.monotonic()
    cpu_start = cpu_window = cpu_previous = cpu_ticks()
    cpu_peak = 0.0

    def sample():
        nonlocal lowest_memory, samples, window_at, cpu_window, cpu_previous, cpu_peak
        now = time.monotonic()
        cpu_now = cpu_ticks()
        cpu_peak = max(cpu_peak, cpu_percent(cpu_previous, cpu_now))
        cpu_previous = cpu_now
        if now - window_at >= 60:
            print(f"verify CPU: elapsed={now - started_at:.0f}s "
                  f"busy_60s={cpu_percent(cpu_window, cpu_now):.1f}%", flush=True)
            cpu_window, window_at = cpu_now, now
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
            print(f"verify CPU: cores={os.cpu_count()} busy_avg={cpu_percent(cpu_start, cpu_previous):.1f}% "
                  f"busy_peak_sample={cpu_peak:.1f}%")
            for path, available in lowest_disk.items():
                print(f"verify resources: path={path} min_disk_available_bytes={available}")
    return code if code >= 0 else 128 - code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
