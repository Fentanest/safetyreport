#!/usr/bin/env python3
"""Collect what a failed `flutter test` step leaves behind (issue 168).

On 2026-12-08 the core lane of verify run 48091827462 reported every test as passed and
then one flutter_tester died with SIGBUS (-7) while the suite was being finalized. The
cause is still unconfirmed: the kernel kept no record, no core was written, and the
process's mappings and the host's disk/shm state were not saved. The next occurrence must
leave enough to tell a truncated mmap (the usual SIGBUS source) from an I/O, shm or memory
problem.

This collector saves, best effort:
- the failing JSON reporter file,
- `dmesg -T` (or the permission error),
- `df -h`, `df -i`, `/proc/meminfo`, `ls -la /dev/shm` (+ its df),
- `ps -eo pid,ppid,stat,rss,etime,cmd` filtered to flutter_tester/dart/Gradle,
- the shell's `ulimit -a`,
- a README with the label, exit code, time and working directory.

It never changes the step's verdict: every collection error is printed and ignored, and it
always exits 0. Environment variables are never dumped (they may hold secrets).

Collection is opt-in: `tool/verify_steps.sh` calls it only when `VERIFY_EVIDENCE_DIR` is
set (the verify workflow points it at `runner.temp`). A direct local run writes nothing.
"""
import argparse
import datetime
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

PROCESS_FILTER = re.compile(
    r"flutter_tester|flutter_tools|frontend_server|dartvm|dartaotruntime|"
    r"GradleDaemon|KotlinCompileDaemon",
)
COMMAND_TIMEOUT_SECONDS = 60


def _append(path: Path, text: str) -> None:
    with path.open("a", encoding="utf-8", errors="replace") as stream:
        stream.write(text)
        if not text.endswith("\n"):
            stream.write("\n")


def _run(command, path: Path, *, stdin=None, append: bool = False) -> None:
    """Run one diagnostic command into `path`; a missing command is data, not an error."""
    try:
        result = subprocess.run(
            command,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=stdin,
            timeout=COMMAND_TIMEOUT_SECONDS,
        )
    except FileNotFoundError:
        _append(path, f"(command not found: {command[0]})")
        return
    except PermissionError:
        _append(path, f"(permission denied: {command[0]})")
        return
    except subprocess.TimeoutExpired:
        _append(path, f"(timed out after {COMMAND_TIMEOUT_SECONDS}s: {' '.join(command)})")
        return
    except OSError as error:
        _append(path, f"(could not run {' '.join(command)}: {error})")
        return
    with path.open("ab" if append else "wb") as stream:
        stream.write(result.stdout or b"")
    if result.returncode != 0:
        _append(path, f"(exit code {result.returncode})")


def _copy_json(source: Path, target: Path) -> str:
    if not source.is_file():
        target = target.with_name("result.json")
        _append(target, f"(no JSON result at {source}: the run did not start or was cut off)")
        return target.name
    try:
        shutil.copy2(source, target)
        return target.name
    except OSError as error:
        _append(target.with_suffix(".txt"), f"(could not copy {source}: {error})")
        return target.name + ".txt"


def _slug(label: str) -> str:
    slug = re.sub(r"[^A-Za-z0-9_.-]+", "-", label).strip("-.")
    return (slug[:40] or "flutter-test").lower()


def collect(result_json: Path, label: str, exit_code: str, root: Path) -> Path:
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    target = root / (os.environ.get("VERIFY_LANE") or "single") / f"{stamp}-{_slug(label)}"
    target.mkdir(parents=True, exist_ok=True)

    copied = _copy_json(result_json, target / result_json.name)
    readme = target / "README.txt"
    readme.write_text(
        "flutter test failure evidence (issue 168).\n"
        "The core lane once passed every test and then one flutter_tester died with\n"
        "SIGBUS (-7) during suite finalization; the cause is still unconfirmed. These\n"
        "files are what the next occurrence needs: the JSON verdict, the kernel tail,\n"
        "disk/shm/memory, the test processes and the shell limits.\n"
        f"label: {label}\n"
        f"exit code: {exit_code}\n"
        f"collected (UTC): {datetime.datetime.now(datetime.timezone.utc).isoformat()}\n"
        f"working directory: {Path.cwd()}\n"
        f"json: {copied}\n",
        encoding="utf-8",
    )

    _run(["dmesg", "-T"], target / "dmesg.txt")
    _run(["df", "-h"], target / "df-h.txt")
    _run(["df", "-i"], target / "df-i.txt")
    try:
        shutil.copy2("/proc/meminfo", target / "meminfo.txt")
    except OSError as error:
        _append(target / "meminfo.txt", f"(could not read /proc/meminfo: {error})")
    _run(["ls", "-la", "/dev/shm"], target / "dev-shm.txt")
    _append(target / "dev-shm.txt", "\n$ df -h /dev/shm")
    _run(["df", "-h", "/dev/shm"], target / "dev-shm.txt", append=True)

    processes = target / "ps.txt"
    try:
        result = subprocess.run(
            ["ps", "-eo", "pid,ppid,stat,rss,etime,cmd"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=COMMAND_TIMEOUT_SECONDS,
        )
        lines = (result.stdout or b"").decode("utf-8", "replace").splitlines()
        kept = [lines[0]] if lines else []
        kept += [line for line in lines[1:] if PROCESS_FILTER.search(line)]
        processes.write_text(
            "# ps -eo pid,ppid,stat,rss,etime,cmd filtered to "
            f"{PROCESS_FILTER.pattern}\n" + "\n".join(kept) + "\n",
            encoding="utf-8",
        )
        if result.returncode != 0:
            _append(processes, f"(exit code {result.returncode})")
    except (OSError, subprocess.TimeoutExpired) as error:
        processes.write_text(f"(could not run ps: {error})\n", encoding="utf-8")

    _run(["bash", "-c", "ulimit -a"], target / "ulimit.txt")
    return target


def main(argv) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", required=True, help="the flutter test JSON reporter file")
    parser.add_argument("--label", required=True, help="what ran, for the README and folder name")
    parser.add_argument("--exit-code", required=True, help="the step's own exit code (kept as is)")
    parser.add_argument("--output", required=True, help="evidence root (VERIFY_EVIDENCE_DIR)")
    args = parser.parse_args(argv[1:])

    try:
        target = collect(Path(args.json), args.label, args.exit_code, Path(args.output))
    except Exception as error:  # never let diagnostics replace the step's failure
        print(f"test failure evidence: could not collect: {error}", file=sys.stderr)
        return 0
    print(f"test failure evidence: {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
