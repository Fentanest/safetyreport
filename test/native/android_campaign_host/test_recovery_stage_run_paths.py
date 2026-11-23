"""Two cut runs on the same checkout or STAGE_PROCESS_LOG keep their result, first-error and summary files apart."""
from pathlib import Path
import tempfile

import test_recovery_stage_process_cuts as cuts

label = '00-candidate_opened-killed'
with tempfile.TemporaryDirectory(prefix='stage-run-paths-test-') as raw:
    base = Path(raw) / 'shared-log'
    a = cuts.new_run_dir(base)
    a_output, a_error = cuts.child_paths(a, label)
    a_output.write_text('result of run A'); a_error.write_text('first error of run A')
    cuts.summary_path(a).write_text('summary of run A')

    # Run B starts on the same base while A is between its child's exit and reading the result.
    b = cuts.new_run_dir(base)
    b_output, b_error = cuts.child_paths(b, label)
    assert a != b and a.parent == b.parent == base, (a, b)
    assert not b_output.exists() and not b_error.exists(), 'run B sees run A\'s files as its own'
    b_output.write_text('result of run B'); b_error.write_text('first error of run B')
    cuts.summary_path(b).write_text('summary of run B')

    assert a_output.read_text() == 'result of run A'
    assert a_error.read_text() == 'first error of run A'
    assert cuts.summary_path(a).read_text() == 'summary of run A'
    assert sorted(p.name for p in base.iterdir()) == sorted([a.name, b.name])

print('stage cut runs: separate result, first-error and summary files per run: PASS')
