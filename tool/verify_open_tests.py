#!/usr/bin/env python3
"""List the tests that started but have not finished, from a `flutter test` JSON reporter file.

Used by the verify stall watcher (tool/verify_steps.sh). The last progress line on the console is not trusted:
in both recorded hangs it named a different test than the one that was stuck. A partial last line (the reporter
was mid-write) is ignored.

usage: verify_open_tests.py <json-reporter-file>
"""
import json
import sys


def open_tests(path):
    suites, tests, done = {}, {}, set()
    try:
        lines = open(path, errors='replace').read().splitlines()
    except FileNotFoundError:
        return []
    for line in lines:
        line = line.strip()
        if not line.startswith('{'):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        kind = event.get('type')
        if kind == 'suite':
            suites[event['suite']['id']] = event['suite'].get('path')
        elif kind == 'testStart':
            test = event['test']
            tests[test['id']] = (suites.get(test.get('suiteID')), test.get('name', ''))
        elif kind == 'testDone':
            done.add(event['testID'])
    return [f'{suite}: {name}' for test_id, (suite, name) in tests.items() if test_id not in done]


if __name__ == '__main__':
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    print('\n'.join(open_tests(sys.argv[1])))
