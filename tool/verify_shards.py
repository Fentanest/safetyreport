#!/usr/bin/env python3
"""Run isolated verification lanes and assemble the existing 13-row proof."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

from check_int14_golden_run import EXPECTED_NOT_RUN
from verify_run_reuse import STEPS

LANES = ('core', 'extended')
# Each slice has its own checkout and runs concurrently. List the sharing
# restart suite first because it contains the longest individual cases.
FLUTTER_SHARD_COUNT = 6
FLUTTER_SHARD_INDICES = {'core': (0, 2, 4), 'extended': (1, 3, 5)}
SHARDED_FLUTTER_FILES = (
    'native/android_campaign_host/dart_sharing_restart_golden_test.dart',
    'native/android_campaign_host/dart_recovery_golden_test.dart',
    'community/campaign/control/d370_alias_vertical_host_test.dart',
)
SHARED_STEPS = {
    'pub-get', 'native-hosts', 'flutter-test', 'int14-golden', 'gradle-attestation',
}
LANE_STEPS = {
    'core': {
        'analyze', 'prefs-inventory', 'host-scripts', 'dart-host-integrations', 'gradle-app',
        'gradle-file-storage', 'kakao-key-gate',
    },
    'extended': {'flutter-test-perf'},
}
INT14_FIRST_CASES = r'case(?:12|13)\b'
P2_CLASS = 'com.fentanest.community_attestation.P2StartupObservationTest'
GRADLE_XML = Path('build/community_attestation/test-results/testDebugUnitTest')


def step_names(lane):
    return [name for name in STEPS if name in SHARED_STEPS | LANE_STEPS[lane]]


def flutter_files(lane, root=Path('test')):
    sharded = {root / path for path in SHARDED_FLUTTER_FILES}
    files = sorted(path.as_posix() for path in root.rglob('*_test.dart')
                   if path.is_file() and path not in sharded)
    return files[LANES.index(lane)::len(LANES)]


def flutter_shards(lane):
    indices = FLUTTER_SHARD_INDICES[lane]
    if not indices:
        raise ValueError(f'Flutter lane {lane} has no host shard indices')
    return [(FLUTTER_SHARD_COUNT, index) for index in indices]


def sharded_flutter_files(root=Path('test')):
    return [(root / path).as_posix() for path in SHARDED_FLUTTER_FILES]


def flutter_digest(lane):
    return digest([
        *(('full', path) for path in flutter_files(lane)),
        *(('shard', path, total, index)
          for path in sharded_flutter_files() for total, index in flutter_shards(lane)),
    ])


def int14_pattern(lane):
    if lane == 'core':
        return f'^{INT14_FIRST_CASES}'
    return f'^(?!{INT14_FIRST_CASES})'


def digest(values):
    encoded = json.dumps(sorted(values), separators=(',', ':')).encode()
    return hashlib.sha256(encoded).hexdigest()


def gradle_tests(directory):
    outcomes = {}
    for report in directory.glob('TEST-*.xml'):
        for element in ET.parse(report).getroot().findall('testcase'):
            identity = (element.attrib['classname'], element.attrib['name'])
            if identity in outcomes:
                raise ValueError(f'duplicate Gradle test: {identity}')
            if element.find('failure') is not None or element.find('error') is not None:
                raise ValueError(f'Gradle XML reported a failed test: {identity}')
            outcomes[identity] = element.find('skipped') is not None
    if not outcomes:
        raise ValueError(f'no Gradle tests in {directory}')
    return outcomes


def gradle_selection(lane, discovered):
    return {test for test in discovered if (test[0] == P2_CLASS) == (lane == 'extended')}


def gradle_coverage(lane, discovery_dir, results_dir=GRADLE_XML):
    discovered = gradle_tests(discovery_dir)
    if not all(discovered.values()):
        raise ValueError('Gradle discovery must be the output of --test-dry-run')
    selected = gradle_selection(lane, discovered)
    results = gradle_tests(results_dir)
    if all(results.values()):
        raise ValueError(f'Gradle lane {lane}: no selected test actually passed')
    executed = set(results)
    if selected != executed:
        raise ValueError(
            f'Gradle lane {lane}: missing {sorted(selected - executed)}, '
            f'unexpected {sorted(executed - selected)}'
        )
    return {
        'discovery': digest(discovered),
        'total': len(discovered),
        'selected': len(selected),
    }


def int14_cases(lane, path):
    started, finished = {}, set()
    cases = {}
    complete = False
    for line in path.open():
        event = json.loads(line)
        if event['type'] == 'testStart':
            started[event['test']['id']] = event['test']['name']
        elif event['type'] == 'testDone':
            test_id = event['testID']
            if test_id not in started or test_id in finished or event['result'] != 'success':
                raise ValueError('INT14 failed or has inconsistent test events')
            finished.add(test_id)
            if event['hidden']:
                continue
            name = started[test_id]
            if not re.search(int14_pattern(lane), name) or name in cases:
                raise ValueError(f'INT14 unexpected or duplicate case: {name}')
            cases[name] = event['skipped']
        elif event['type'] == 'done':
            complete = event['success'] is True
    if not complete or set(started) != finished or not cases or all(cases.values()):
        raise ValueError(f'INT14 lane {lane} has no complete successful result')
    return cases


def run_identity():
    return [
        os.environ[key] for key in (
            'GITHUB_REPOSITORY', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_SHA',
            'VERIFY_STAGING_CONTRACTS',
        )
    ]


def report_identity(lane, run_dir, exit_code):
    steps = [line.split('\t') for line in (run_dir / 'lane-steps.tsv').read_text().splitlines()]
    if [row[0] for row in steps] != step_names(lane):
        raise ValueError(f'lane {lane} ledger does not match the verification plan')
    result = {
        'format': 'verify-shard-v1',
        'lane': lane,
        'run': run_identity(),
        'steps': steps,
        'seconds': {
            name: int(seconds) for name, seconds in
            (line.split('\t') for line in (run_dir / 'lane-times.tsv').read_text().splitlines())
            if seconds
        },
    }
    if exit_code == 0:
        if steps != [[name, 'PASS', '0'] for name in step_names(lane)]:
            raise ValueError(f'lane {lane} ledger is incomplete or failed')
        result.update({
            'flutter': flutter_digest(lane),
            'int14': int14_cases(lane, run_dir / 'int14.json'),
            'gradle': gradle_coverage(lane, run_dir / 'gradle-discovery'),
        })
    return result


def failed_rows(receipts, identity):
    rows = {}
    for lane in LANES:
        receipt = receipts.get(lane)
        if (receipt is None or receipt['format'] != 'verify-shard-v1' or
                receipt['lane'] != lane or receipt['run'] != identity or
                [row[0] for row in receipt['steps']] != step_names(lane)):
            rows[lane] = {}
        else:
            rows[lane] = {name: (status, code) for name, status, code in receipt['steps']}
    for name in STEPS:
        states = [rows[lane].get(name, ('NOT_RUN', '-')) for lane in LANES
                  if name in step_names(lane)]
        failure = next((code for status, code in states if status == 'FAIL'), None)
        if failure is not None:
            yield f'{name}\tFAIL\t{failure}'
        elif states and all(state == ('PASS', '0') for state in states):
            yield f'{name}\tPASS\t0'
        else:
            yield f'{name}\tNOT_RUN\t-'


def merge(receipts, identity):
    int14 = {}
    gradle = []
    coverage = set()
    for lane in LANES:
        result = receipts[lane]
        expected_steps = [[name, 'PASS', '0'] for name in step_names(lane)]
        if (result['format'] != 'verify-shard-v1' or result['lane'] != lane or
                result['run'] != identity or result['steps'] != expected_steps):
            raise ValueError(f'wrong run or incomplete ledger for lane {lane}')
        if result['flutter'] != flutter_digest(lane):
            raise ValueError(f'Flutter suite receipt does not match lane {lane}')
        for case, skipped in result['int14'].items():
            if type(skipped) is not bool or not re.search(int14_pattern(lane), case) or case in int14:
                raise ValueError(f'INT14 unexpected or duplicate case: {case}')
            int14[case] = skipped
        gradle.append(result['gradle'])
        coverage.update(name for name, _, _ in expected_steps)

    skips = [re.match(r'^case(\d+)\b', name) for name, skipped in int14.items() if skipped]
    if None in skips or {int(match[1]) for match in skips} != set(EXPECTED_NOT_RUN):
        raise ValueError('INT14 combined skips differ from the existing verify contract')
    if not any(not skipped for skipped in int14.values()):
        raise ValueError('no INT14 case passed')
    first, second = gradle
    if (first['discovery'] != second['discovery'] or first['total'] != second['total'] or
            min(first['selected'], second['selected']) <= 0 or
            first['selected'] + second['selected'] != first['total']):
        raise ValueError('Gradle discovery or combined shard counts do not match')
    if coverage != set(STEPS):
        raise ValueError('combined verify ledger is incomplete')
    return '\n'.join(['\t'.join(('verify-reuse-v1', *identity)),
                      *(f'{name}\tPASS\t0' for name in STEPS)]) + '\n'


def print_paths(paths):
    if not paths:
        raise ValueError('shard selected no paths')
    sys.stdout.buffer.write(b'\0'.join(os.fsencode(path) for path in paths) + b'\0')


def run_local_lanes():
    identity = run_identity()
    root = Path.cwd()
    if subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip() != identity[3]:
        raise ValueError('verification checkout does not match GITHUB_SHA')

    children = {}
    worktrees = []
    interrupted = 0

    def stop(number, _frame=None):
        nonlocal interrupted
        interrupted = interrupted or number
        for child in children.values():
            if child.poll() is None:
                try:
                    os.killpg(child.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass

    for number in (signal.SIGINT, signal.SIGTERM):
        signal.signal(number, stop)

    # Separate Flutter test assets, Gradle project outputs and native host
    # builds. Git objects, fixture tags and dependency caches are shared.
    with tempfile.TemporaryDirectory(prefix='verify-lanes-') as directory:
        scratch = Path(directory)
        env = os.environ.copy()
        proof_path = env.pop('VERIFY_REUSE_PROOF', None)
        stall_dir = Path(env.get('VERIFY_STALL_DIR') or root / '.agent-runs/verify-stalls').resolve()
        env['GRADLE_OPTS'] = f"{env.get('GRADLE_OPTS', '')} -Dorg.gradle.workers.max=3"
        try:
            names = [*LANES, *(f'flutter-{index}' for index in range(FLUTTER_SHARD_COUNT)),
                     *(f'{lane}-int14' for lane in LANES)]
            for name in names:
                if interrupted:
                    return 128 + interrupted
                worktree = scratch / name
                subprocess.run(['git', 'worktree', 'add', '--quiet', '--detach',
                                str(worktree), identity[3]], check=True)
                worktrees.append(worktree)
            for lane in LANES:
                if interrupted:
                    return 128 + interrupted
                children[lane] = subprocess.Popen(
                    ['bash', 'tool/verify_refactoring.sh'], cwd=scratch / lane, start_new_session=True,
                    env={**env, 'VERIFY_LANE': lane,
                         'VERIFY_LANE_RESULT': str(scratch / f'{lane}.json'),
                         'VERIFY_LANE_WORKTREES': str(scratch),
                         'VERIFY_STALL_DIR': str(stall_dir / lane)},
                )
                if interrupted:
                    stop(interrupted)
            codes = {}
            for lane, child in children.items():
                codes[lane] = child.wait()
                (scratch / f'{lane}.done').touch()
            receipts = {lane: json.loads(path.read_text()) for lane in LANES
                        if (path := scratch / f'{lane}.json').is_file()}
        finally:
            for child in children.values():
                if child.poll() is None:
                    stop(signal.SIGTERM)
                    break
            for child in children.values():
                child.wait()
            for worktree in reversed(worktrees):
                subprocess.run(['git', 'worktree', 'remove', '--force', str(worktree)], check=True)

    print('== verify step results (NOT_RUN is not a pass)')
    if interrupted or any(codes.values()):
        print('\n'.join(failed_rows(receipts, identity)))
        print(f'== verify: FAIL (lane exit codes: {codes}, signal: {interrupted or "-"})')
        return 128 + interrupted if interrupted else 1
    proof = merge(receipts, identity)
    print(f'{"step":28} {"result":8} {"core":8} extended')
    for name in STEPS:
        core, extended = (receipts[lane]['seconds'].get(name) for lane in LANES)
        core_time = '-' if core is None else f'{core}s'
        extended_time = '-' if extended is None else f'{extended}s'
        print(f'{name:28} {"PASS":8} {core_time:8} {extended_time}')
    if proof_path:
        Path(proof_path).write_text(proof)
    print(f'== verify: PASS (all {len(STEPS)} steps ran and passed)')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='operation', required=True)
    for operation in ('steps', 'flutter-files', 'flutter-shards', 'int14-pattern', 'int14-check',
                      'gradle-filters', 'gradle-check', 'receipt'):
        command = commands.add_parser(operation)
        command.add_argument('lane', choices=LANES)
        if operation == 'flutter-files':
            command.add_argument('--sharded', action='store_true')
        if operation in ('int14-check', 'gradle-filters', 'gradle-check', 'receipt'):
            command.add_argument('directory', type=Path)
        if operation == 'receipt':
            command.add_argument('exit_code', type=int)
    commands.add_parser('run')
    args = parser.parse_args()
    if args.operation == 'steps':
        print('\n'.join(step_names(args.lane)))
    elif args.operation == 'flutter-files':
        print_paths(sharded_flutter_files() if args.sharded else flutter_files(args.lane))
    elif args.operation == 'flutter-shards':
        for total, index in flutter_shards(args.lane):
            print(total, index)
    elif args.operation == 'int14-pattern':
        print(int14_pattern(args.lane))
    elif args.operation == 'int14-check':
        int14_cases(args.lane, args.directory)
    elif args.operation == 'gradle-check':
        gradle_coverage(args.lane, args.directory)
    elif args.operation == 'gradle-filters':
        selected = gradle_selection(args.lane, gradle_tests(args.directory))
        print_paths(sorted({class_name for class_name, _ in selected}))
    elif args.operation == 'receipt':
        receipt = report_identity(args.lane, args.directory, args.exit_code)
        print(json.dumps(receipt, sort_keys=True))
    else:
        return run_local_lanes()


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (KeyError, TypeError, ValueError, OSError, ET.ParseError, subprocess.CalledProcessError) as error:
        sys.exit(f'verify shards: {error}')
