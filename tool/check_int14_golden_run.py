#!/usr/bin/env python3
"""Read the JSON reporter output of the INT14 golden run and refuse a run that
would be read as "all passed" when it was not.

`flutter test` exits 0 when a test calls markTestSkipped, so a reduced soak
(INT14_SOAK_CYCLES below the golden 11112) or a missing host would otherwise
look green. This check:
- fails on any failed/errored test or a run that did not finish;
- requires the skipped tests to be exactly the known NOT_RUN/NOT_IMPLEMENTED
  cases below (a missing SR_CONTROL_V2_HOST skips every host case and fails here);
- prints every skipped case as NOT_RUN with its reason, and counts it apart
  from PASS.

When a NOT_IMPLEMENTED case gets implemented, drop it from EXPECTED_NOT_RUN in
the same change; this check then fails until the list matches the run.

usage: check_int14_golden_run.py <json-reporter-file>
"""
import json
import pathlib
import re
import sys

# case number -> why it is not a pass in a verify run.
EXPECTED_NOT_RUN = {
    12: 'reduced soak (INT14_SOAK_CYCLES < 11112); the full soak is a separate run',
    24: 'NOT_IMPLEMENTED: production worker/engine teardown (real device)',
    28: 'NOT_IMPLEMENTED: production worker/engine teardown (real device)',
    41: 'NOT_IMPLEMENTED: db_reset InProgress original target SOURCE',
    43: 'NOT_IMPLEMENTED: FLOW/OWNER entry point',
    44: 'NOT_IMPLEMENTED: 1000x db-observed soak needs the InProgress fence resolved',
}

_CASE = re.compile(r'^case(\d+)\b')


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    names: dict[int, str] = {}
    skip_reason: dict[int, str] = {}
    done: dict[int, dict] = {}
    finished = None
    for line in pathlib.Path(argv[1]).read_text().splitlines():
        line = line.strip()
        if not line.startswith('{'):
            continue
        event = json.loads(line)
        kind = event.get('type')
        if kind == 'testStart':
            names[event['test']['id']] = event['test']['name']
        elif kind == 'print' and event.get('messageType') == 'skip':
            skip_reason[event['testID']] = event.get('message', '')
        elif kind == 'testDone':
            done[event['testID']] = event
        elif kind == 'done':
            finished = event.get('success')

    problems: list[str] = []
    passed: list[str] = []
    not_run: dict[int, list[str]] = {}
    for test_id, event in done.items():
        if event.get('hidden'):
            if event.get('result') != 'success':
                problems.append(f'load failure: {names.get(test_id, test_id)}')
            continue
        name = names.get(test_id, str(test_id))
        if event.get('result') != 'success':
            problems.append(f'{event.get("result")}: {name}')
            continue
        if event.get('skipped'):
            match = _CASE.match(name)
            case = int(match.group(1)) if match else -1
            reason = skip_reason.get(test_id, '').strip()
            not_run.setdefault(case, []).append(f'{name} — {reason}')
            if case not in EXPECTED_NOT_RUN:
                problems.append(f'unexpected skip (not a pass): {name} — {reason}')
            continue
        passed.append(name)

    missing = sorted(set(EXPECTED_NOT_RUN) - set(not_run))
    for case in missing:
        problems.append(
            f'case{case} was expected NOT_RUN but was not skipped; update '
            'EXPECTED_NOT_RUN in tool/check_int14_golden_run.py if it is now implemented',
        )
    if finished is not True:
        problems.append(f'run did not finish successfully (done.success={finished})')
    if not passed:
        problems.append('no INT14 case passed')

    print(f'INT14 golden: PASS {len(passed)}, NOT_RUN {sum(len(v) for v in not_run.values())} '
          '(NOT_RUN is not counted as pass)')
    for case in sorted(not_run):
        for entry in not_run[case]:
            print(f'  NOT_RUN {entry}')
    if problems:
        for problem in problems:
            print(f'INT14 golden FAIL: {problem}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
