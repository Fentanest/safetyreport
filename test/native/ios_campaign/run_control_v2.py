"""Mac-only native control-v2 checks, using real Swift and S1 checked storage.

Evidence stays outside /tmp. Default is a full gate: any CONTRACT_WAIT is an
incomplete exit, even if the protocol subset passed. --core-only explicitly runs
and labels the temporary protocol subset requested during contract revision.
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
DEFAULT_EVIDENCE = Path.home() / 'projects/safetyreport/.team/status/sol-hotfix-ledger-swift'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core-only', action='store_true')
    parser.add_argument('--stress-count', type=int, default=100000)
    parser.add_argument('--evidence', type=Path, default=DEFAULT_EVIDENCE)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.error('requires Darwin, CryptoKit and the checked S1 Darwin core')
    if args.stress_count < 1:
        parser.error('--stress-count must be positive')
    run = args.evidence / ('run-' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S'))
    run.mkdir(parents=True, exist_ok=False)
    lock = Path('/tmp/ios-heavy.lock')
    owner = f'sol-hotfix-ledger-swift pid={os.getpid()}'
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
            'CampaignControlV2Attachment.swift', 'CampaignDurableStore.swift',
            'SessionOperationFence.swift']]
        fingerprints = {str(p.relative_to(REPO)): hashlib.sha256(p.read_bytes()).hexdigest()
                        for p in sources + [native / 'control_v2_contract.swift',
                                            native / 'control_v2_runtime.swift',
                                            REPO / 'contracts/campaign-control-v2/schema.json',
                                            REPO / 'contracts/campaign-control-v2/golden-transitions.json']}
        (run / 'source-sha256.txt').write_text(''.join(f'{k} {v}\n' for k, v in fingerprints.items()))
        stage('storage-compile', ['clang', '-c', str(REPO / 'packages/app_file_storage/native/sr_storage.c'),
                                  '-o', str(run / 'storage.o')])
        base = ['swiftc', '-O', '-j', '2']
        common = [str(p) for p in sources] + [str(native / 'control_v2_contract.swift')]
        if not args.core_only:
            stage('codec-compile', base + common + [str(native / 'control_v2_main.swift'),
                                                   str(run / 'storage.o'), '-o', str(run / 'codec')])
            stage('codec', [str(run / 'codec'), str(REPO)])
        stage('runtime-compile', base + ['-D', 'CCV2_TESTING'] + common +
              [str(native / 'control_v2_runtime.swift'), str(run / 'storage.o'), '-o', str(run / 'runtime')])
        golden = stage('golden', [str(run / 'runtime'), str(REPO), str(run)])
        stage('supplemental', [str(run / 'runtime'), '--supplemental', str(REPO), str(run)])
        stage('capacity-20000', [str(run / 'runtime'), '--capacity', str(REPO), str(run)])
        stage('stress', [str(run / 'runtime'), '--stress', str(args.stress_count)])
        print('Evidence:', run)
        if 'CONTRACT_WAIT' in golden:
            print('INCOMPLETE: proof paths remain CONTRACT_WAIT; no full golden PASS.')
            return 0 if args.core_only else 2
        return 0
    finally:
        # Only remove the lock still owned by this runner.
        if lock.exists() and (lock / 'owner').read_text().startswith(owner):
            (lock / 'owner').unlink()
            lock.rmdir()


if __name__ == '__main__':
    sys.exit(main())
