#!/usr/bin/env python3
"""Exercise the real Flutter Demo button and save the Simulator framebuffer."""
import argparse
import json
from pathlib import Path
import subprocess
import time

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / '.agent-runs/ios-s1/demo'
BUNDLE = 'com.fentanest.mysafetyreport'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--device', required=True)
    parser.add_argument('--name', required=True, choices=['iphone', 'ipad'])
    args = parser.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    def run(*cmd):
        return subprocess.check_output(cmd, cwd=ROOT, text=True).strip()
    devices = json.loads(run('xcrun', 'simctl', 'list', 'devices', '--json'))
    device = next(d for g in devices['devices'].values() for d in g if d['udid'] == args.device)
    if device['state'] != 'Booted':
        run('xcrun', 'simctl', 'boot', args.device)
        run('xcrun', 'simctl', 'bootstatus', args.device, '-b')
    started = time.time()
    with (OUT / f'{args.name}.log').open('w') as log:
        process = subprocess.Popen(['flutter', 'test', '--no-pub', '--concurrency=2', '-d', args.device,
            'integration_test/ios_demo_dashboard_test.dart'], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        captured = False
        deadline = time.monotonic() + 600
        while process.poll() is None and time.monotonic() < deadline:
            if not captured:
                result = subprocess.run(['xcrun', 'simctl', 'get_app_container', args.device, BUNDLE, 'data'],
                    text=True, capture_output=True)
                if result.returncode == 0:
                    support = Path(result.stdout.strip()) / 'Library/Application Support'
                    ready = support / 'ios-s1-demo-ready.json'
                    if ready.exists() and ready.stat().st_mtime > started:
                        proof = json.loads(ready.read_text())
                        assert proof['dashboard'] and proof['demo'] and proof['integrity'] == 'ok'
                        run('xcrun', 'simctl', 'io', args.device, 'screenshot', str(OUT / f'{args.name}-dashboard.png'))
                        (OUT / f'{args.name}-proof.json').write_text(json.dumps(proof, ensure_ascii=False, indent=2)+'\n')
                        (support / 'ios-s1-demo-captured').write_text('host captured actual Simulator framebuffer\n')
                        captured = True
                        print(f'{args.name}: actual Demo dashboard captured', flush=True)
            time.sleep(.5)
        if process.poll() is None:
            process.terminate()
            raise TimeoutError(f'Demo test did not finish: {OUT / (args.name + ".log")}')
        if process.returncode or not captured:
            raise RuntimeError(f'Demo test failed: {OUT / (args.name + ".log")}')
    print(f'{args.name}: PASS actual main → Demo → dashboard / integrity / host framebuffer', flush=True)

if __name__ == '__main__':
    main()
