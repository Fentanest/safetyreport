"""Run original S1/core/S5 suites in separate Simulator app processes, retaining every result."""
import argparse
import json
import os
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = 'com.fentanest.mysafetyreport'
OUT = ROOT / '.agent-runs/ios-ident'
parser = argparse.ArgumentParser()
parser.add_argument('--device', required=True)
parser.add_argument('--app', required=True)
args = parser.parse_args()

def run(*command):
    return subprocess.check_output(command, cwd=ROOT, text=True).strip()

run('xcrun', 'simctl', 'install', args.device, args.app)
container = Path(run('xcrun', 'simctl', 'get_app_container', args.device, BUNDLE, 'data'))
OUT.mkdir(parents=True, exist_ok=True)
proof = {}
for suite, count in [('core', 12), ('files', 2), ('scenarios', 88)]:
    receipt = container / f'Library/Application Support/ios-ident-storage-{suite}-complete.json'
    receipt.unlink(missing_ok=True)
    env = dict(os.environ, SIMCTL_CHILD_IOS_IDENT_STORAGE_SUITE=suite)
    with (OUT / f'storage-product-{suite}.log').open('w') as log:
        process = subprocess.Popen(
            ['xcrun', 'simctl', 'launch', '--console', '--terminate-running-process', args.device, BUNDLE],
            cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT,
        )
        try:
            deadline = time.monotonic() + 600
            while not receipt.exists() and time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError(f'{suite} exited without its result receipt')
                time.sleep(.5)
            if not receipt.exists():
                raise TimeoutError(f'{suite} did not publish a result receipt')
            result = json.loads(receipt.read_text())
            proof[suite] = result
            (OUT / 'storage-product-proof.json').write_text(json.dumps(proof, indent=2) + '\n')
            assert result['suite'] == suite and result['tests'] == count, result
            assert result['passed'] and not result['failed'] and not result['errors'], result
            assert len(result['results']) == count and {row['result'] for row in result['results']} == {'success'} and [row['index'] for row in result['results']] == list(range(count)), result
            print(f'PASS {suite}: {count}, fresh app process, ordinary/widget results all observed', flush=True)
        finally:
            subprocess.run(['xcrun', 'simctl', 'terminate', args.device, BUNDLE], capture_output=True)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.terminate()
assert sum(result['tests'] for result in proof.values()) == 102
print('PASS original S1 scenarios 88 + core 12 + S5 files 2; no input/assertion changes')
