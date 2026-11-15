"""ENGINE-ORPHAN Dart mutations (optlink-4.8 section 9): each mutation is applied to the committed source, the
value tests are run, and the source is restored from git HEAD in `finally` (the run refuses to start on a dirty
file). Baseline must PASS and every mutation must FAIL.
"""
import json
import os
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
FLUTTER = os.path.expanduser('~/development/flutter-3.47.5/bin/flutter')
LEGACY = 'lib/services/legacy_task_completion.dart'
EXIT = 'lib/services/app_exit.dart'
TESTS = ['test/services/legacy_task_completion_test.dart', 'test/services/app_exit_owned_control_test.dart']
variants = {
    'restore_pending_false_return': [(LEGACY, '  if (!await disposalDone()) {\n', '  if (false) {\n')],
    'stop_handler_does_not_wait': [(LEGACY, "  if (!await disposalDone()) throw StateError('owned_disposal_not_complete');", "  if (false) throw StateError('owned_disposal_not_complete');")],
    'app_exit_pops_before_completion': [(EXIT, 'final complete = await ownedControlDisposal(', 'final complete = true || await ownedControlDisposal(')],
}
files = sorted({c[0] for v in variants.values() for c in v})
dirty = subprocess.run(['git', 'status', '--porcelain', *files], cwd=ROOT, capture_output=True, text=True).stdout
assert not dirty.strip(), 'refuse to mutate uncommitted sources: ' + dirty
summary = []
try:
    for variant in ['baseline', *variants]:
        for file in files:
            subprocess.run(['git', 'checkout', 'HEAD', '--', file], cwd=ROOT, check=True)
        for file, before, after in variants.get(variant, []):
            text = (ROOT / file).read_text()
            assert text.count(before) == 1, (variant, file, text.count(before))
            (ROOT / file).write_text(text.replace(before, after))
        result = subprocess.run([FLUTTER, 'test', *TESTS], cwd=ROOT, capture_output=True, text=True, timeout=900)
        killed = result.returncode != 0
        item = dict(variant=variant, result='KILLED' if killed else 'PASS')
        summary.append(item)
        print(json.dumps(item), flush=True)
        assert killed == (variant != 'baseline'), (variant, result.stdout[-3000:])
finally:
    for file in files:
        subprocess.run(['git', 'checkout', 'HEAD', '--', file], cwd=ROOT, check=True)
print('PASS engine-orphan Dart mutations: baseline PASS, every mutation KILLED', flush=True)
