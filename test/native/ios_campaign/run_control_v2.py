"""Mac-only native control-v2 checks, using real Swift and S1 checked storage.

Evidence stays outside /tmp. Native assignment is 14 cases; Dart-only and
Dart/native orchestration cases are delegated explicitly. Additional native
SQLite soak/root tests do not substitute for public Dart integration.
No device, Flutter app build, server calls or golden updates.
"""
from pathlib import Path
import argparse
import datetime
import hashlib
import os
import subprocess
import sys
import time

REPO = Path(__file__).resolve().parents[3]
DEFAULT_EVIDENCE = Path.home() / 'projects/safetyreport-optlink-docs/evidence-sol-optlink-control-swift'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--stress-count', type=int, default=100008)
    parser.add_argument('--evidence', type=Path, default=DEFAULT_EVIDENCE)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('requires Darwin, CryptoKit and the checked S1 Darwin core')
    if args.stress_count < 1:
        parser.error('--stress-count must be positive')
    run = args.evidence / ('run-' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S'))
    run.mkdir(parents=True, exist_ok=False)
    lock = Path('/tmp/ios-heavy.lock')
    owner = f'sol-optlink-control-swift pid={os.getpid()}'
    while True:
        try:
            lock.mkdir()
            (lock / 'owner').write_text(owner + '\n')
            break
        except FileExistsError:
            print('WAIT ios-heavy.lock; retry in 30s', flush=True)
            time.sleep(30)
    env = dict(os.environ)
    env['PATH'] = str(Path.home() / '.local/bin') + ':' + env.get('PATH', '')

    def stage(name, command):
        canary = subprocess.run(['/usr/local/bin/gh', '--version'],
                                capture_output=True, timeout=5, env=env)
        (run / (name + '-canary.log')).write_bytes(canary.stdout + canary.stderr)
        canary.check_returncode()
        (lock / 'owner').write_text(owner + ' ' + name + '\n')
        print('RUN', name, flush=True)
        with (run / (name + '.log')).open('wb') as log:
            completed = subprocess.run(command, cwd=REPO, env=env, stdout=log,
                                       stderr=subprocess.STDOUT)
        completed.check_returncode()
        print('PASS', name, flush=True)
        return (run / (name + '.log')).read_text()

    try:
        classes = REPO / 'packages/community_attestation/ios/Classes'
        native = REPO / 'test/native/ios_campaign'
        sources = [classes / name for name in [
            'CampaignLedger.swift', 'CampaignControlV2Codec.swift',
            'CampaignControlV2Attachment.swift', 'CampaignControlV2Completion.swift', 'CampaignDurableStore.swift',
            'SessionOperationFence.swift']]
        fingerprints = {str(p.relative_to(REPO)): hashlib.sha256(p.read_bytes()).hexdigest()
                        for p in sources + [native / 'control_v2_contract.swift',
                                            native / 'control_v2_runtime.swift', native / 'control_v2_auth_runtime.swift',
                                            native / 'control_v2_lifecycle_runtime.swift', native / 'control_v2_resource_checks.swift', native / 'control_v2_barrier_actions.swift', native / 'control_v2_process_actions.swift', native / 'control_v2_wire.swift',
                                            native / 'control_v2_storage_checks.py', native / 'control_v2_fence_checks.py', native / 'run_control_v2.py',
                                            REPO / 'contracts/campaign-control-v2/schema.json',
                                            REPO / 'contracts/campaign-control-v2/golden-transitions.json']}
        (run / 'source-sha256.txt').write_text(''.join(f'{k} {v}\n' for k, v in fingerprints.items()))
        stage('storage-compile', ['clang', '-c', str(REPO / 'packages/app_file_storage/native/sr_storage.c'),
                                  '-o', str(run / 'storage.o')])
        base = ['swiftc', '-O', '-j', '2']
        common = [str(p) for p in sources] + [str(native / 'control_v2_contract.swift')]
        stage('codec-compile', base + common + [str(native / 'control_v2_main.swift'),
                                                   str(run / 'storage.o'), '-o', str(run / 'codec')])
        stage('codec', [str(run / 'codec'), str(REPO)])
        stage('runtime-compile', base + ['-D', 'CCV2_TESTING'] + common +
              [str(native / 'control_v2_runtime.swift'), str(native / 'control_v2_auth_runtime.swift'), str(native / 'control_v2_lifecycle_runtime.swift'), str(native / 'control_v2_wire.swift'), str(native / 'control_v2_resource_checks.swift'), str(native / 'control_v2_barrier_actions.swift'), str(native / 'control_v2_process_actions.swift'), '-lsqlite3', str(run / 'storage.o'), '-o', str(run / 'runtime')])
        golden = stage('golden', [str(run / 'runtime'), str(REPO), str(run)])
        stage('storage-process', [sys.executable, str(native / 'control_v2_storage_checks.py'), str(run / 'runtime'), str(REPO), str(run)])
        stage('resources', [str(run / 'runtime'), '--resources'])
        stage('lifecycle', [str(run / 'runtime'), '--lifecycle'])
        # Standalone regression probes that the golden scenarios do not cover:
        # each must exit 0 (a mutation that weakens the guarded check fails
        # the corresponding probe, hence this stage).
        stage('barrier-probe-x7-uncovered', [str(run / 'runtime'), '--barrier-x7'])
        stage('barrier-probe-xroot-cross', [str(run / 'runtime'), '--barrier-xroot'])
        stage('barrier-probe-p2-1a-orphan', [str(run / 'runtime'), '--p2-1-probe'])
        stage('barrier-probe-p2-1b-late-release', [str(run / 'runtime'), '--p2-1-b'])
        stage('barrier-probe-p2-1c-fenced', [str(run / 'runtime'), '--p2-1-c'])
        stage('S1-compile', base + [str(classes / 'SessionOperationFence.swift'), str(REPO / 'test/native/ios_session_fence/main.swift'), str(run / 'storage.o'), '-o', str(run / 'fence')])
        stage('S1', [sys.executable, str(native / 'control_v2_fence_checks.py'), str(run / 'fence'), str(run)])
        stage('native-short-roots', [str(run / 'runtime'), '--short-roots', '1000'])
        stage('native-auth-write', [str(run / 'runtime'), '--auth-soak', str((args.stress_count + 8) // 9)])
        print('Evidence:', run)
        return 0
    finally:
        # Only remove the lock still owned by this runner.
        if lock.exists() and (lock / 'owner').read_text().startswith(owner):
            (lock / 'owner').unlink()
            lock.rmdir()


if __name__ == '__main__':
    sys.exit(main())
