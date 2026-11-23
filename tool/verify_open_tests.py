#!/usr/bin/env python3
"""List the tests that started but have not finished, from a `flutter test` JSON reporter file.

Used by the verify stall watcher (tool/verify_steps.sh). The last progress line on the console is not trusted:
in both recorded hangs it named a different test than the one that was stuck. A partial last line (the reporter
was mid-write) and a valid event without the id it needs are skipped; the number of skipped lines is printed as
the last line, never dropped silently.

usage: verify_open_tests.py <json-reporter-file>
"""
import json
import sys


def open_tests(path):
    """Returns (open test lines, unreadable line count, events skipped for a missing id)."""
    suites, tests, done = {}, {}, set()
    unreadable = missing_id = 0
    try:
        lines = open(path, errors='replace').read().splitlines()
    except FileNotFoundError:
        return [], 0, 0
    for line in lines:
        line = line.strip()
        if not line.startswith('{'):
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            unreadable += 1
            continue
        kind = event.get('type') if isinstance(event, dict) else None
        try:
            if kind == 'suite':
                suites[event['suite']['id']] = event['suite'].get('path')
            elif kind == 'testStart':
                test = event['test']
                tests[test['id']] = (suites.get(test.get('suiteID')), test.get('name', ''))
            elif kind == 'testDone':
                done.add(event['testID'])
        except (KeyError, TypeError, AttributeError):
            missing_id += 1
    open_lines = [f'{suite}: {name}' for test_id, (suite, name) in tests.items() if test_id not in done]
    return open_lines, unreadable, missing_id


if __name__ == '__main__':
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    open_lines, unreadable, missing_id = open_tests(sys.argv[1])
    for line in open_lines:
        print(line)
    if unreadable or missing_id:
        print(f'(skipped {unreadable} unreadable line(s) and {missing_id} event(s) without the id they need)')
