"""Restore gate host runner. Importable for tests; importing never invokes adb."""
import argparse
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import time

from restore_gate_install import install as install_apk

PACKAGES = frozenset({"com.fentanest.mysafetyreport.restoregate",
                      "com.fentanest.mysafetyreport.restorebase"})
KILL = re.compile(r"kill:([A-Za-z0-9_.-]+):([A-Za-z0-9_./-]+):([1-9][0-9]*)\Z")
PID_LINE = re.compile(r"^\d\d-\d\d\s+[\d:.]+\s+(\d+)\s+\d+\s+\w\s+")
LINE = re.compile(r"^\d\d-\d\d\s+[\d:.]+\s+(\d+)\s+\d+\s+\w\s+.*?SR_GATE (\{.*\})\s*$")


def guard(package):
    if package not in PACKAGES:
        raise ValueError(f"refusing non-test package: {package}")


def apk_package(apk):
    if not Path(apk).is_file():
        raise ValueError(f"APK does not exist: {apk}")
    sdk = Path(os.environ.get("ANDROID_SDK_ROOT", os.environ.get("ANDROID_HOME", str(Path.home() / "Android/Sdk"))))
    tool = os.environ.get("SR_GATE_APKANALYZER") or shutil.which("apkanalyzer")
    if not tool:
        tool = str(sdk / "cmdline-tools/latest/bin/apkanalyzer")
    # Tool errors, empty output, multiline output and unknown IDs all fail closed.
    result = subprocess.run([tool, "manifest", "application-id", str(Path(apk).resolve())],
                            check=True, capture_output=True, text=True, timeout=60)
    package = result.stdout.strip()
    guard(package)
    return package


def events(body, request, target_pids):
    found = []
    for line in body.splitlines():
        match = LINE.match(line)
        if not match:
            continue
        try:
            event = json.loads(match[2])
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        if (event.get("run") == request["run"] and event.get("phase") == request["phase"]
                and event.get("pid") == int(match[1]) and int(match[1]) in target_pids):
            found.append(event)
    return found


def classify(body, request, target_pids, dead_pids):
    current = events(body, request, target_pids)
    started = {e["pid"] for e in current if e.get("event") == "start"}
    current = [e for e in current if e["pid"] in started]
    # Failure always wins, even if a success is present in the same log dump.
    if any(e.get("event") == "failed" or e.get("message", "").startswith("FAIL ") for e in current):
        return "failed", None
    if len(started) > 1:
        return "failed", None
    if request["phase"].startswith("kill:"):
        hits = [e for e in current if e.get("event") == "kill-reached"]
        if hits and hits[-1]["pid"] in dead_pids:
            return "killed", hits[-1]
        if any(e.get("event") == "done" for e in current):
            return "failed", None
    elif any(e.get("event") == "done" for e in current):
        return "done", None
    if started & dead_pids:
        return "failed", None
    return "waiting", None


def validate_kill(marker, request, event):
    match = KILL.fullmatch(request["phase"])
    if not match or not isinstance(marker, dict):
        raise ValueError("missing kill marker or invalid phase")
    expected = {"run": request["run"], "phase": request["phase"], "pid": event["pid"],
                "point": match[1], "nth": int(match[3])}
    if (event.get("event") != "kill-reached" or event.get("run") != request["run"]
            or event.get("phase") != request["phase"]
            or any(marker.get(k) != v for k, v in expected.items())
            or not isinstance(marker.get("path"), str) or match[2] not in marker["path"]
            or event.get("marker") != marker):
        raise ValueError("kill marker does not match this run and requested checkpoint")
    return marker


class Device:
    def __init__(self, package):
        guard(package)
        self.package = package
        self.serial = os.environ.get("SR_GATE_SERIAL", "10.30.10.34:5555")
        self.adb = os.environ.get("ADB", str(Path.home() / "Android/Sdk/platform-tools/adb"))

    def call(self, *args, input=None, check=True):
        # All callers construct operations here, after the exact package allowlist.
        return subprocess.run([self.adb, "-s", self.serial, *args], input=input,
                              capture_output=True, text=True, check=check, timeout=30).stdout.strip()

    def shell(self, *args, **kwargs):
        return self.call("shell", shlex.join(args), **kwargs)

    def private_read(self, name):
        return self.shell("run-as", self.package, "cat", f"files/{name}")

    def private_write(self, name, value):
        self.shell("run-as", self.package, "sh", "-c",
                   f"mkdir -p files && cat > files/{name}", input=json.dumps(value))

    def stop(self):
        self.shell("am", "force-stop", self.package)


def run_phase(device, phase, out, timeout, clear):
    if phase not in {"suite", "trace", "verify"} and not KILL.fullmatch(phase):
        raise ValueError(f"invalid phase: {phase}")
    if timeout <= 0:
        raise ValueError("timeout must be positive")
    if phase == "verify" and clear:
        raise ValueError("verify must preserve the interrupted database; --clear is forbidden")
    if phase != "verify" and not clear:
        raise ValueError("suite/trace/kill require --clear to start with a fresh synthetic database")
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    receipt_path = out / f"kill-{device.package}.json"
    request = {"run": secrets.token_hex(16), "phase": phase}
    if phase == "verify":
        receipt = json.loads(receipt_path.read_text())
        if (receipt.get("package") != device.package or receipt.get("serial") != device.serial
                or receipt.get("status") != "killed" or receipt.get("observed_dead") is not True):
            raise ValueError("verify requires a confirmed kill receipt for this package and device")
        validate_kill(receipt["marker"], receipt["request"], receipt["event"])
        request["killEvidence"] = receipt
    else:
        receipt_path.unlink(missing_ok=True)
    log = out / f"{re.sub(r'[^A-Za-z0-9._-]', '_', phase)}-{request['run']}.log"
    device.stop()
    if clear:
        if device.shell("pm", "clear", device.package) != "Success":
            raise ValueError("test package data was not cleared")
    device.private_write("sr_gate_request.json", request)
    if json.loads(device.private_read("sr_gate_request.json")) != request:
        raise ValueError("request file not written")
    # Device clock and logcat's own timestamp use the same time zone. Nonce + PID
    # also exclude stale/same-second messages without clearing the shared buffer.
    since = device.shell("date", "+%m-%d %H:%M:%S.000")
    device.shell("am", "start", "-W", "-n", f"{device.package}/com.fentanest.mysafetyreport.MainActivity")
    started = time.monotonic()
    pids = set()
    body, status, hit = "", "timeout", None
    try:
        while time.monotonic() - started < timeout:
            live = device.shell("pidof", device.package, check=False)
            pids.update(int(x) for x in live.split() if x.isdigit())
            body = device.shell("logcat", "-d", "-v", "threadtime", "-T", since)
            pids.update(int(x) for x in re.findall(
                rf"Start proc (\d+):{re.escape(device.package)}/", body))
            # /proc confirms the PID is gone, even if Android auto-restarts it.
            dead = {pid for pid in pids if device.shell(
                "sh", "-c", f"if [ -d /proc/{pid} ]; then echo alive; else echo dead; fi") == "dead"}
            status, hit = classify(body, request, pids, dead)
            if status != "waiting":
                break
            time.sleep(0.5)
        if status == "waiting":
            status = "timeout"
        if status == "killed":
            marker = json.loads(device.private_read("sr_gate_killed"))
            validate_kill(marker, request, hit)
            receipt_path.write_text(json.dumps({"package": device.package, "serial": device.serial,
                "request": request, "event": hit, "marker": marker, "status": status,
                "observed_dead": True}, indent=2))
        if phase == "verify" and status == "done":
            receipt_path.unlink()  # the evidence cannot authorize a second verify
    except Exception:
        status = "failed"
        raise
    finally:
        # Persist only this test package's logs, not other apps' messages.
        relevant = []
        for line in body.splitlines():
            match = PID_LINE.match(line)
            if (match and int(match[1]) in pids) or re.search(
                    rf"Start proc (\d+):{re.escape(device.package)}/", line):
                relevant.append(line)
        log.with_suffix(".log.full").write_text("\n".join(relevant) + "\n")
        log.write_text(json.dumps({"request": request, "package": device.package,
            "status": status, "since": since, "pids": sorted(pids)}) + "\n" +
            "\n".join(json.dumps(e, ensure_ascii=False) for e in events(body, request, pids)) + "\n")
        # A cleanup force-stop never counts as evidence: status was decided above.
        device.stop()
    print(f"{status} {log}")
    return 0 if status in {"done", "killed"} else 1


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    install = commands.add_parser("install")
    install.add_argument("apk")
    install.add_argument("package")
    uninstall = commands.add_parser("uninstall")
    uninstall.add_argument("package")
    run = commands.add_parser("run")
    run.add_argument("package")
    run.add_argument("phase")
    run.add_argument("out")
    run.add_argument("timeout", type=int, nargs="?", default=900)
    run.add_argument("--clear", action="store_true")
    args = parser.parse_args(argv)
    try:
        device = Device(args.package)  # guards every command before any adb call
        if args.command == "install":
            if apk_package(args.apk) != args.package:
                raise ValueError("APK applicationId differs from requested test package")
            print(install_apk(device.adb, device.serial, args.apk))
        elif args.command == "uninstall":
            device.call("uninstall", args.package)
        else:
            return run_phase(device, args.phase, args.out, args.timeout, args.clear)
        return 0
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError) as error:
        print(f"restore gate failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
