#!/usr/bin/env python3
"""Judge one `flutter test` run from its JSON reporter file, not from its exit code.

The flutter tool exits 0 when it is sent SIGTERM while tests are still running (reproduced 2026-11-17: a hanging
test, SIGTERM to the tool process -> exit 0 with "Failing tests: ... (did not complete)"). tool/verify_refactoring.sh
therefore also requires the machine-readable result to say the run finished and passed:
- a final `done` event with success true;
- every started test has a `testDone`, and none ended with result failure/error (hidden loading errors included).
Skipped tests are counted and printed; they are not counted as passed.

An optional NUL-delimited suite list checks the set of files loaded by a
targeted invocation.
"""
import argparse
import json
import pathlib
import sys


def judge(path, suite_list=None):
    problems = []
    file = pathlib.Path(path)
    if not file.is_file() or file.stat().st_size == 0:
        return {'passed': 0, 'skipped': 0}, [f'no JSON result at {path} (the run did not start or was cut off)']
    started, done, failed = {}, {}, []
    loaded = set()
    finished = None
    for line in file.read_text(errors='replace').splitlines():
        line = line.strip()
        if not line.startswith('{'):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            problems.append('truncated JSON line (the run was cut off)')
            continue
        kind = event.get('type')
        if kind == 'suite' and suite_list is not None:
            loaded.add(pathlib.Path(event['suite']['path']).resolve())
        elif kind == 'testStart':
            started[event['test']['id']] = event['test'].get('name', '')
        elif kind == 'testDone':
            done[event['testID']] = event
            if event.get('result') != 'success':
                failed.append(f"{event.get('result')}: {started.get(event['testID'], event['testID'])}")
        elif kind == 'done':
            finished = event.get('success')
    if finished is None:
        problems.append('no final "done" event: the run did not finish (killed, signalled or crashed)')
    elif finished is not True:
        problems.append('final "done" event reports success=false')
    for test_id, name in started.items():
        if test_id not in done:
            problems.append(f'started but never finished: {name}')
    problems += failed
    if suite_list is not None:
        expected = {
            pathlib.Path(name).resolve()
            for name in pathlib.Path(suite_list).read_text().split('\0')
            if name
        }
        if not expected:
            problems.append('expected suite list is empty')
        problems.extend(f'selected suite never loaded: {path}' for path in sorted(expected - loaded))
        problems.extend(f'unselected suite loaded: {path}' for path in sorted(loaded - expected))
    visible = [e for e in done.values() if not e.get('hidden')]
    counts = {
        'passed': sum(1 for e in visible if e.get('result') == 'success' and not e.get('skipped')),
        'skipped': sum(1 for e in visible if e.get('skipped')),
    }
    return counts, problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('result')
    parser.add_argument('label', nargs='?')
    parser.add_argument('--suite-list')
    args = parser.parse_args(argv[1:])
    label = args.label or args.result
    counts, problems = judge(args.result, args.suite_list)
    print(f"flutter test result [{label}]: passed {counts['passed']}, skipped {counts['skipped']} (skips are not passes)")
    if problems:
        for problem in problems[:50]:
            print(f'flutter test result [{label}] FAIL: {problem}', file=sys.stderr)
        if len(problems) > 50:
            print(f'flutter test result [{label}] FAIL: ... and {len(problems) - 50} more', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
