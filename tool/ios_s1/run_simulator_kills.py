#!/usr/bin/env python3
"""Actual Simulator process SIGKILL at product exchange/IO boundaries.

Builds only the dedicated test entrypoint, injects a simulator-only native
observer/gate dylib, and preserves every fixture and result for inspection.
No receipt, lease, integrity check, assertion or recovery phase is bypassed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / '.agent-runs/ios-s1/simulator-kills'
BUNDLE = 'com.fentanest.mysafetyreport'
PHASES = ['drain_close_before', 'drain_close_after', 'journal_sync', 'prepared', 'deactivated', 'publishing', 'metadata_after',
          'copy_chunk', 'file_sync', 'rename_before', 'rename_after',
          'parent_sync_before', 'parent_sync_after', 'published', 'cleanup_backup', 'cleanup_journal']
OLD = {'drain_close_before', 'drain_close_after', 'journal_sync', 'prepared',
       'deactivated', 'publishing', 'metadata_after', 'copy_chunk', 'file_sync', 'rename_before'}

def command(*args, env=None, timeout=300):
    result = subprocess.run(args, cwd=ROOT, env=env, text=True, capture_output=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f'{args[:4]} failed ({result.returncode}):\n{result.stdout}\n{result.stderr}')
    return result.stdout.strip()

def host_canary():
    # Poll without subprocess.run's unbounded post-SIGKILL wait on a stuck host.
    probe = subprocess.Popen(['/usr/local/bin/gh', '--version'],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    deadline = time.monotonic() + 5
    while probe.poll() is None and time.monotonic() < deadline:
        time.sleep(.05)
    if probe.poll() is None:
        probe.kill()
        raise RuntimeError(f'STOP host canary exceeded 5 seconds, pid={probe.pid}')
    if probe.returncode:
        raise RuntimeError('STOP host canary failed')
    print('host canary: PASS', flush=True)


def wait_json(path, *, result=None, timeout=90):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if path.exists():
            try:
                value = json.loads(path.read_text())
                return value
            except (json.JSONDecodeError, OSError):
                pass
        if result is not None and result.exists():
            try:
                value = json.loads(result.read_text())
            except (json.JSONDecodeError, OSError):
                # A result can be visible before its checked writer finishes.
                # Keep waiting for a complete failure or the completion ACK.
                pass
            else:
                if value.get('ok') is False:
                    raise RuntimeError(json.dumps(value, ensure_ascii=False))
        time.sleep(.05)
    raise TimeoutError(f'expected real fixture boundary/result: {path}')

def launch(device, dylib, case_id, phase, action):
    env = os.environ.copy()
    for key, value in {'IOS_S1_KILL_COMMAND': action, 'IOS_S1_KILL_PHASE': phase,
                       'IOS_S1_KILL_CASE': case_id, 'IOS_S1_TEST_DYLIB': str(dylib),
                       'DYLD_INSERT_LIBRARIES': str(dylib)}.items():
        env['SIMCTL_CHILD_' + key] = value
    reply = command('xcrun', 'simctl', 'launch', '--terminate-running-process',
                    f'--stdout={OUT / (case_id + "-" + action + ".stdout")}',
                    f'--stderr={OUT / (case_id + "-" + action + ".stderr")}',
                    device, BUNDLE, env=env)
    match = re.search(r':\s*(\d+)\s*$', reply)
    if not match:
        raise RuntimeError(f'launch returned no process ID: {reply}')
    return int(match[1])

def kill_exact_test_app(pid, installed_app):
    actual = command('ps', '-p', str(pid), '-o', 'command=')
    if str(installed_app / 'Runner') not in actual:
        raise RuntimeError(f'refuse to kill a different process: {pid}: {actual}')
    os.kill(pid, signal.SIGKILL)
    end = time.monotonic() + 15
    while time.monotonic() < end:
        state = subprocess.run(['ps', '-p', str(pid), '-o', 'stat='], text=True, capture_output=True).stdout.strip()
        if not state or state.startswith('Z'):
            return
        time.sleep(.05)
    raise TimeoutError(f'test process did not die: {pid}')

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--device', default='C6CB8F44-CE1C-4DF4-8A0C-606027DB788D')
    parser.add_argument('--phase', choices=PHASES, action='append')
    parser.add_argument('--reuse-verified-test-app', action='store_true',
                        help='reuse only a dedicated app with byte-identical embedded Dart sources and older native inputs')
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    host_canary()
    info = json.loads(command('xcrun', 'simctl', 'list', 'devices', '--json'))
    device = next(d for group in info['devices'].values() for d in group if d['udid'] == args.device)
    if device['state'] != 'Booted':
        command('xcrun', 'simctl', 'boot', args.device)
        command('xcrun', 'simctl', 'bootstatus', args.device, '-b')
    app = ROOT / 'build/ios/iphonesimulator/Runner.app'
    if args.reuse_verified_test_app:
        kernel = app / 'Frameworks/App.framework/flutter_assets/kernel_blob.bin'
        payload = kernel.read_bytes()
        required = [ROOT / 'integration_test/ios_storage_kill_host.dart',
                    ROOT / 'lib/services/bundled_sqlite.dart',
                    ROOT / 'packages/app_file_storage/lib/src/darwin_storage_platform.dart']
        candidates = list((ROOT / 'lib').rglob('*.dart')) + list((ROOT / 'packages/app_file_storage/lib').rglob('*.dart')) + list((ROOT / 'third_party/sqflite_common_ffi/lib').rglob('*.dart'))
        checked = []
        for source in set(required + candidates):
            if source in required or str(source).encode() in payload:
                if source.read_bytes() not in payload:
                    raise RuntimeError(f'refuse stale test app Dart source: {source}')
                checked.append(str(source.relative_to(ROOT)))
        linked = app / 'Runner.debug.dylib'
        native = [p for p in (ROOT / 'packages/app_file_storage/native').iterdir() if p.suffix in {'.c', '.h', '.inc'}]
        native += [p for p in (ROOT / 'packages/app_file_storage/ios/Classes').rglob('*') if p.suffix in {'.c', '.h', '.m', '.mm', '.swift'}]
        if any(p.stat().st_mtime > linked.stat().st_mtime for p in native):
            raise RuntimeError('refuse stale native storage input')
        (OUT / 'reused-app-proof.json').write_text(json.dumps({
            'embedded_source_bytes_match': checked,
            'kernel_sha256': hashlib.sha256(payload).hexdigest(),
            'linked_native_sha256': hashlib.sha256(linked.read_bytes()).hexdigest(),
            'native_source_sha256': {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in native},
        }, indent=2)+'\n')
    else:
        build = subprocess.run(['flutter', 'build', 'ios', '--debug', '--simulator', '--no-codesign', '--no-pub',
                                '--target', 'integration_test/ios_storage_kill_host.dart'], cwd=ROOT,
                                stdout=(OUT / 'build.log').open('w'), stderr=subprocess.STDOUT, timeout=600)
        if build.returncode:
            raise RuntimeError(f'test target build failed: {OUT / "build.log"}')
    sdk = command('xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path')
    arch = command('uname', '-m')
    library = OUT / 'libIOSStorageTest.dylib'
    command('xcrun', '--sdk', 'iphonesimulator', 'clang', '-target', f'{arch}-apple-ios15.0-simulator',
            '-isysroot', sdk, '-std=c11', '-Wall', '-Wextra', '-Werror', '-dynamiclib', '-fvisibility=hidden',
            str(ROOT / 'packages/app_file_storage/native/test/simulator_interpose.c'), '-o', str(library))
    app = ROOT / 'build/ios/iphonesimulator/Runner.app'
    shutil.copy2(library, app / 'Frameworks/libIOSStorageTest.dylib')
    command('xcrun', 'simctl', 'install', args.device, str(app))
    installed = Path(command('xcrun', 'simctl', 'get_app_container', args.device, BUNDLE, 'app'))
    data = Path(command('xcrun', 'simctl', 'get_app_container', args.device, BUNDLE, 'data'))
    dylib = installed / 'Frameworks/libIOSStorageTest.dylib'
    results = []
    for index, phase in enumerate(args.phase or PHASES):
        case_id = f'{int(time.time())}_{index}_{phase}'
        fixture = data / 'Library/Application Support/ios-s1-kill' / case_id
        result_file = fixture / 'result.json'
        print(f'{phase}: prepare', flush=True)
        launch(args.device, dylib, case_id, phase, 'prepare')
        wait_json(fixture / 'prepare.done', result=result_file)
        prepared = wait_json(result_file)
        if prepared != {'command': 'prepare', 'ok': True}:
            raise RuntimeError(json.dumps(prepared, ensure_ascii=False))
        result_file.unlink()  # test status marker only, never database evidence
        pid = launch(args.device, dylib, case_id, phase, 'publish')
        gate = wait_json(fixture / 'gate.json', result=result_file)
        if gate['phase'] != phase:
            raise RuntimeError(f'wrong boundary: {gate}')
        observed = wait_json(fixture / 'fd-observation.json', result=result_file)
        if not observed['independent'] or observed['total'] <= 0 or observed['bad_protection'] != 0:
            raise RuntimeError(f'independent live FD/protection observation failed: {observed}')
        if phase.startswith('drain_close_'):
            target_fds = observed['files']['target.db']['fds']
            if (phase == 'drain_close_before' and target_fds <= 0) or (phase == 'drain_close_after' and target_fds != 0):
                raise RuntimeError(f'actual target close boundary not proven: {observed}')
        (OUT / f'{phase}-fds.json').write_text(json.dumps(observed, indent=2) + '\n')
        kill_exact_test_app(pid, installed)
        print(f'{phase}: actual SIGKILL pid={pid}, native_gate={gate["native"]}', flush=True)
        launch(args.device, dylib, case_id, phase, 'recover')
        wait_json(fixture / 'recover.done', result=result_file)
        recovered = wait_json(result_file)
        expected = 'old' if phase in OLD else 'new'
        if not recovered.get('ok') or recovered.get('winner') != expected:
            raise RuntimeError(json.dumps(recovered, ensure_ascii=False))
        recovered.update({'actual_sigkill': True, 'native_gate': gate['native'], 'independent_live_fds': observed['total'], 'protection_class': 3, 'fixture': str(fixture)})
        results.append(recovered)
        (OUT / 'results.json').write_text(json.dumps(results, ensure_ascii=False, indent=2) + '\n')
        print(f'{phase}: PASS exact {expected} file + dataset / all values / integrity / repeated recovery', flush=True)
        host_canary()
    command('xcrun', 'simctl', 'terminate', args.device, BUNDLE)
    print(f'PASS {len(results)} actual external process-kill boundaries; fixtures preserved', flush=True)

if __name__ == '__main__':
    main()
