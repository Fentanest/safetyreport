"""Restore gate host runner. Importable for tests; importing never invokes adb."""
import argparse
from contextlib import nullcontext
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

from restore_gate_host_state import ConsumedRun
from restore_gate_artifacts import backup_filename, cleanup_record, collect_command
from restore_gate_install import install as install_apk, install_signal_handlers, InstallInterrupted, run_owned_command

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
        return run_owned_command([self.adb, '-s', self.serial, *args], input=input,
                                 check=check, timeout=30,
                                 cancellation=getattr(self, 'cancellation', None))

    def shell(self, *args, **kwargs):
        return self.call("shell", shlex.join(args), **kwargs)

    def private_read(self, name):
        return self.shell("run-as", self.package, "cat", f"files/{name}")

    def private_write(self, name, value):
        self.shell("run-as", self.package, "sh", "-c",
                   f"mkdir -p files && cat > files/{name}", input=json.dumps(value))

    def require_screen_awake(self):
        power = self.shell('dumpsys', 'power')
        # The first global wakefulness precedes per-display power groups.
        match = re.search(r'^\s*mWakefulness=(\w+)\b', power, re.M)
        state = match[1] if match else None
        if state != 'Awake':
            raise ScreenUnavailable('screen-off' if state else 'screen-unknown',
                f'mWakefulness={state or "unavailable"}; screen must remain Awake; '
                'Samsung may freeze the test app while the screen is off')

    def stop(self):
        self.shell("am", "force-stop", self.package)


class ScreenUnavailable(ValueError):
    def __init__(self, status, reason):
        super().__init__(reason)
        self.status = status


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
    consumption = (ConsumedRun(device.serial, device.package, request['killEvidence']['request']['run'])
                   if phase == 'verify' else nullcontext())
    # Check the global consumed record (and lock this run) before ANY device call.
    with consumption as record:
        return execute_phase(device, request, out, timeout, clear, receipt_path, record)


def execute_phase(device, request, out, timeout, clear, receipt_path, consumption):
    phase = request['phase']
    log = out / f"{re.sub(r'[^A-Za-z0-9._-]', '_', phase)}-{request['run']}.log"
    pids = set()
    body, status, hit = '', 'failed', None
    since, reason = None, None
    started_app = False
    try:
        device.require_screen_awake()  # no settings changes or automatic wake-up
        device.stop()
        if clear and device.shell('pm', 'clear', device.package) != 'Success':
            raise ValueError('test package data was not cleared')
        device.private_write('sr_gate_request.json', request)
        if json.loads(device.private_read('sr_gate_request.json')) != request:
            raise ValueError('request file not written')
        since = device.shell('date', '+%m-%d %H:%M:%S.000')
        started_app = True  # launch may have reached Android even if its client is cancelled
        device.shell('am', 'start', '-W', '-n', f'{device.package}/com.fentanest.mysafetyreport.MainActivity')
        started = time.monotonic()
        status = 'timeout'
        while time.monotonic() - started < timeout:
            device.require_screen_awake()
            live = device.shell('pidof', device.package, check=False)
            pids.update(int(x) for x in live.split() if x.isdigit())
            if not pids:
                # A very early death can precede pidof. This dump discovers a
                # PID only; it MUST NOT be used to adjudicate the death below.
                discovery = device.shell('logcat', '-d', '-v', 'threadtime', '-T', since)
                pids.update(int(x) for x in re.findall(
                    rf'Start proc (\d+):{re.escape(device.package)}/', discovery))
            dead = {pid for pid in pids if device.shell(
                'sh', '-c', f'if [ -d /proc/{pid} ]; then echo alive; else echo dead; fi') == 'dead'}
            # Adjudication uses logs read AFTER observing process death. A
            # checkpoint written between the prior dump and death is included.
            body = device.shell('logcat', '-d', '-v', 'threadtime', '-T', since)
            pids.update(int(x) for x in re.findall(
                rf'Start proc (\d+):{re.escape(device.package)}/', body))
            status, hit = classify(body, request, pids, dead)
            if status != 'waiting':
                break
            time.sleep(0.5)
        if status == 'waiting':
            status = 'timeout'
        if status == 'killed':
            marker = json.loads(device.private_read('sr_gate_killed'))
            validate_kill(marker, request, hit)
            receipt_path.write_text(json.dumps({'package': device.package, 'serial': device.serial,
                'request': request, 'event': hit, 'marker': marker, 'status': status,
                'observed_dead': True}, indent=2))
        if phase == 'verify' and status == 'done':
            consumption.consume()
            receipt_path.unlink()  # the evidence cannot authorize a second verify
    except InstallInterrupted as error:
        status, reason = 'cancelled', f'runner signal {error.signum}'
        raise
    except ScreenUnavailable as error:
        status, reason = error.status, str(error)
        print(f'{status}: {reason}', file=sys.stderr)
    except Exception as error:
        status, reason = 'failed', str(error)
        raise
    finally:
        cleanup_errors = []
        cancellation = getattr(device, 'cancellation', None)
        if cancellation is not None and cancellation.signum is not None:
            status, reason = 'cancelled', f'runner signal {cancellation.signum}'
        may_continue = started_app
        if started_app and status not in {'screen-off', 'screen-unknown', 'cancelled'}:
            try:
                device.stop()
                may_continue = False
            except InstallInterrupted as error:
                status, reason = 'cancelled', f'runner signal {error.signum}'
            except (OSError, subprocess.SubprocessError) as error:
                cleanup_errors.append(f'stop: {error}')
        if started_app and status not in {'done', 'killed', 'cancelled'}:
            try:
                fresh = device.shell('logcat', '-d', '-v', 'threadtime', '-T', since)
                # Do not change the outcome using these later cleanup records.
                body = '\n'.join(dict.fromkeys((body + '\n' + fresh).splitlines()))
            except InstallInterrupted as error:
                status, reason = 'cancelled', f'runner signal {error.signum}'
            except (OSError, subprocess.SubprocessError) as error:
                cleanup_errors.append(f'cleanup logcat: {error}')
        pids.update(int(x) for x in re.findall(
            rf'Start proc (\d+):{re.escape(device.package)}/', body))
        relevant = []
        for line in body.splitlines():
            match = PID_LINE.match(line)
            if (match and int(match[1]) in pids) or re.search(
                    rf'Start proc (\d+):{re.escape(device.package)}/', line):
                relevant.append(line)
        log.with_suffix('.log.full').write_text('\n'.join(relevant) + '\n')
        current_events = events(body, request, pids)
        recovery = cleanup_record(device, request, current_events, may_continue=may_continue)
        recovery['collect_command'] = collect_command(device, request, out)
        recovery['errors'] = cleanup_errors
        log.with_suffix('.cleanup.json').write_text(json.dumps(recovery, ensure_ascii=False, indent=2))
        log.write_text(json.dumps({'request': request, 'package': device.package,
            'status': status, 'reason': reason, 'since': since, 'pids': sorted(pids),
            'cleanup_errors': cleanup_errors}) + '\n' +
            '\n'.join(json.dumps(e, ensure_ascii=False) for e in current_events) + '\n')
        if started_app and status not in {'done', 'killed'}:
            print(f"RUN_CLEANUP run={request['run']} app_may_continue={may_continue} "
                  f"expected={recovery['expected_filename']} published={recovery['published']} "
                  f"after waking the device: {recovery['collect_command']}", file=sys.stderr)
        if cleanup_errors:
            raise ValueError('cleanup evidence incomplete: ' + '; '.join(cleanup_errors))
    print(f'{status} {log}')
    return 0 if status in {'done', 'killed'} else 1


def collect_run(device, run, phase, out, stop=False):
    backup_filename(run)  # validates before any device access
    if phase not in {'suite', 'trace', 'verify'} and not KILL.fullmatch(phase):
        raise ValueError('invalid collection phase')
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    request = {'run': run, 'phase': phase}
    try:
        return collect_run_inner(device, request, out, stop)
    except InstallInterrupted as error:
        partial = cleanup_record(device, request, [], may_continue=True)
        partial.update(collection_complete=False, cancel_signal=error.signum)
        (out / f'collection-cancelled-{run}.json').write_text(json.dumps(partial, indent=2))
        raise


def collect_run_inner(device, request, out, stop):
    run = request['run']
    if stop:
        device.require_screen_awake()
        device.stop()
        stopped = device.shell('sh', '-c',
            f'if pidof {device.package} >/dev/null; then echo running; else echo stopped; fi')
        if stopped != 'stopped':
            raise ValueError('test package did not stop; collection is not final')
    body = device.shell('logcat', '-d', '-v', 'threadtime')
    pids = {int(x) for x in device.shell('pidof', device.package, check=False).split() if x.isdigit()}
    pids.update(int(x) for x in re.findall(rf'Start proc (\d+):{re.escape(device.package)}/', body))
    # Previously recorded PIDs remain useful after Android evicts Start proc.
    for old in out.glob('*.log'):
        try:
            header = json.loads(old.read_text().splitlines()[0])
            if header.get('request') == request and header.get('package') == device.package:
                pids.update(header['pids'])
        except (ValueError, KeyError, IndexError):
            continue
    current = events(body, request, pids)
    record = cleanup_record(device, request, current, may_continue=not stop)
    for prior in out.glob('*.cleanup.json'):
        saved = json.loads(prior.read_text())
        if all(saved.get(k) == record[k] for k in ('run', 'phase', 'package', 'serial')):
            record['published'] = sorted(set(record['published'] + saved['published']))
    listing = device.shell('ls', '-1', '/sdcard/Documents/mysafetyreport')
    pattern = re.compile(r'backup_data_gate_' + run + r'(?: \(\d+\))?\.db')
    record['files_seen'] = [name for name in listing.splitlines() if pattern.fullmatch(name)]
    record['events'] = current
    target = out / f'collected-{run}.json'
    target.write_text(json.dumps(record, ensure_ascii=False, indent=2))
    print(f'COLLECTED run={run} app_may_continue={not stop} {target}')
    return 0


def uninstall_package(device):
    guard(device.package)
    reply = device.call('uninstall', device.package)
    print(reply)
    if reply != 'Success':
        raise ValueError('uninstall did not report Success')
    listing = device.shell('pm', 'list', 'packages', '--user', '0')
    packages = listing.splitlines()
    if not packages or any(not name.startswith('package:') for name in packages):
        raise ValueError('cannot confirm uninstall from user 0 package list')
    if f'package:{device.package}' in packages:
        raise ValueError('test package is still installed for user 0')
    print(f'UNINSTALL_CONFIRMED package={device.package} user=0')
    return 0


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
    collect = commands.add_parser('collect')
    collect.add_argument('package')
    collect.add_argument('run')
    collect.add_argument('phase')
    collect.add_argument('out')
    collect.add_argument('--stop', action='store_true')
    args = parser.parse_args(argv)
    try:
        device = Device(args.package)  # guards every command before any adb call
        if args.command == 'install' and apk_package(args.apk) != args.package:
            raise ValueError('APK applicationId differs from requested test package')
        with install_signal_handlers() as cancellation:
            device.cancellation = cancellation
            if args.command == 'install':
                print(install_apk(device.adb, device.serial, args.apk, cancellation=cancellation))
                result = 0
            elif args.command == 'collect':
                result = collect_run(device, args.run, args.phase, args.out, args.stop)
            elif args.command == 'uninstall':
                result = uninstall_package(device)
            else:
                result = run_phase(device, args.phase, args.out, args.timeout, args.clear)
            cancellation.check()
            return result
    except InstallInterrupted as error:
        kind = 'INSTALL_CANCELLED' if args.command == 'install' else 'RUNNER_CANCELLED'
        print(f'{kind} command={args.command} signal={error.signum}; owned adb client reaped', file=sys.stderr)
        return 128 + error.signum
    except (ValueError, OSError, subprocess.SubprocessError, KeyError, TypeError) as error:
        print(f"restore gate failed: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
