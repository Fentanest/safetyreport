#!/usr/bin/env python3
"""Capture real main -> Demo -> settings; caller owns the heavy stage lock."""
import argparse, json, subprocess, time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / '.agent-runs/ios-s2-dev274'
ASSETS = ROOT / 'docs/reviews/assets/2026-11-12-ios-s2-dev274'
TEAM = Path('/Users/better0101/projects/safetyreport/.team/ios/s2-dev274')
BUNDLE = 'com.fentanest.mysafetyreport'

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--device', required=True)
    parser.add_argument('--name', required=True, choices=['iphone', 'ipad'])
    args = parser.parse_args()
    assert Path('/tmp/ios-heavy.lock/owner').read_text().strip()
    for path in [OUT, ASSETS, TEAM]: path.mkdir(parents=True, exist_ok=True)
    subprocess.run(['/usr/local/bin/gh', '--version'], check=True, capture_output=True, timeout=5)
    started = time.time()
    phases = set()
    final = None
    with (OUT/f'{args.name}-app.log').open('w') as log:
        process = subprocess.Popen([str(Path.home()/'.local/bin/flutter'), 'test', '--no-pub', '--concurrency=2', '--timeout', '2m', '-d', args.device, 'integration_test/ios_dev274_settings_test.dart'], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
        deadline = time.monotonic()+1200
        try:
            while process.poll() is None and time.monotonic()<deadline:
                result = subprocess.run(['xcrun', 'simctl', 'get_app_container', args.device, BUNDLE, 'data'], text=True, capture_output=True)
                if result.returncode == 0:
                    support = Path(result.stdout.strip())/'Library/Application Support'
                    ready = support/'ios-dev274-ready.json'
                    if ready.exists() and ready.stat().st_mtime>started:
                        proof = json.loads(ready.read_text())
                        phase = proof['phase']
                        if phase not in phases:
                            assert proof['user_version']==json.loads((ROOT/'contracts/storage-contract.json').read_text())['schema_version']['mobile']
                            assert proof['integrity']=='ok' and proof['demo']
                            if phase in ['dashboard', 'settings']:
                                suffix = 'dashboard' if phase=='dashboard' else 'settings-notifications-light'
                                name = f'{args.name}-{suffix}.png'
                                subprocess.run(['xcrun','simctl','io',args.device,'screenshot',str(ASSETS/name)], check=True, capture_output=True)
                                (TEAM/name).write_bytes((ASSETS/name).read_bytes())
                                print('captured real framebuffer',name,flush=True)
                            if phase=='settings':
                                assert proof['sms_preference_key']=='iosSmsRecognitionEnabledV1'
                            if phase=='complete': final=proof
                            (support/f'ios-dev274-{phase}-captured').write_text('actual host capture receipt\n')
                            phases.add(phase)
                time.sleep(.25)
            if process.poll() is None:
                process.terminate(); process.wait(timeout=30)
                raise TimeoutError('product test timeout; own Flutter process terminated')
        finally:
            if process.poll() is None: process.terminate(); process.wait(timeout=30)
    if final is not None:
        final['device']=args.device
        final['captures']=sorted(phases)
        for base in [ASSETS,TEAM,OUT]: (base/f'{args.name}-proof.json').write_text(json.dumps(final,ensure_ascii=False,indent=2)+'\n')
    subprocess.run(['/usr/local/bin/gh','--version'],check=True,capture_output=True,timeout=5)
    assert process.returncode==0 and phases=={'dashboard','settings','complete'}, (process.returncode,phases)
    assert final['sms_off_saved'] and final['sms_on_saved']
    print(args.name,'PASS real Demo/settings, schema, disabled sources and SMS preference',flush=True)

if __name__=='__main__': main()
