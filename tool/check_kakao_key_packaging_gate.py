"""Kakao key packaging gate, checked by REAL Gradle runs (--dry-run; nothing is built).

The app's Kakao native key has one source, the `KAKAO_NATIVE_APP_KEY` dart-define, and android/app/build.gradle.kts
stops any build that packages the app (APK/AAB) while it is empty. Verification (unit tests + lint) packages nothing
and must run without a key. This script asserts both on the actual task graph:
- no key: the verify command (`:app:testDebugUnitTest :app:lintDebug`, as tool/verify_refactoring.sh runs it) passes;
- no key: `:app:bundleRelease`, `:app:assembleRelease`, `:app:assembleDebug` stop with the key message;
- a dummy (non-secret) key: `:app:bundleRelease` passes the gate.
Run from the repo root with android/gradlew and android/local.properties in place (verify_refactoring.sh calls it).
Exit 1 lists every expectation that did not hold.
"""
import base64
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STOP = 'KAKAO_NATIVE_APP_KEY dart-define이 비어 있어 Android 패키징을 중단합니다.'
VERIFY = [':app:testDebugUnitTest', ':app:lintDebug', '-x', ':app:compileFlutterBuildDebug', '-x', ':app:mergeDebugAssets']
DUMMY = '-Pdart-defines=' + base64.b64encode(b'KAKAO_NATIVE_APP_KEY=gate-check-dummy').decode()

env = {k: v for k, v in os.environ.items() if 'dart-defines' not in k and k != 'KAKAO_NATIVE_APP_KEY'}


def dry_run(args):
    result = subprocess.run(
        ['bash', str(ROOT / 'android/gradlew'), '-p', str(ROOT / 'android'), '--dry-run', '-q', *args],
        cwd=ROOT, env=env, capture_output=True, text=True)
    return result.returncode, result.stdout + result.stderr


problems = []
code, out = dry_run(VERIFY)
if code != 0 or STOP in out:
    problems.append(f'no key: verify tasks must pass (exit {code}, key stop {STOP in out})')
for task in (':app:bundleRelease', ':app:assembleRelease', ':app:assembleDebug'):
    code, out = dry_run([task])
    if code == 0 or STOP not in out:
        problems.append(f'no key: {task} must stop with the key message (exit {code}, key stop {STOP in out})')
code, out = dry_run([':app:bundleRelease', DUMMY])
if code != 0 or STOP in out:
    problems.append(f'dummy key: :app:bundleRelease must pass the gate (exit {code}, key stop {STOP in out})')
if problems:
    print('KAKAO KEY PACKAGING GATE FAILED:')
    for p in problems:
        print('  - ' + p)
    sys.exit(1)
print('PASS kakao key packaging gate: verify runs without a key; bundleRelease/assembleRelease/assembleDebug stop; a key passes')
