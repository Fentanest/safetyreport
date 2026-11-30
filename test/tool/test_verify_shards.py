import copy
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tool'))
import verify_shards as shards
import verify_run_reuse as reuse


class VerifyShardsTest(unittest.TestCase):
    identity = ['owner/repo', '42', '1', 'a' * 40, 'false']

    def setUp(self):
        self.receipts = {
            lane: {
                'format': 'verify-shard-v1',
                'lane': lane,
                'run': self.identity.copy(),
                'steps': [[name, 'PASS', '0'] for name in shards.step_names(lane)],
                'flutter': shards.flutter_digest(lane),
                'int14': {},
                'gradle': {'discovery': 'fixture', 'total': 3, 'selected': size},
            }
            for lane, size in (('core', 2), ('extended', 1))
        }
        self.receipts['core']['int14'] = {'case12 reduced soak': True, 'case13 success': False}
        self.receipts['extended']['int14'] = {
            **{f'case{case} fixture': True for case in shards.EXPECTED_NOT_RUN if case != 12},
            'case44 separate pass': False,
        }

    def test_combined_proof_uses_the_existing_validator(self):
        proof = shards.merge(self.receipts, self.identity)
        data = io.BytesIO()
        with zipfile.ZipFile(data, 'w') as archive:
            archive.writestr(reuse.PROOF_FILE, proof)
        reuse.check_proof(lambda *_: (data.getvalue(), 200), 'local', self.identity[0],
                          self.identity[3], self.identity[1], int(self.identity[2]), False)

    def test_local_lanes_get_separate_checkouts_and_only_success_publishes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / 'repo'
            scratch = Path(directory) / 'scratch'
            root.mkdir()
            scratch.mkdir()

            def git(*args):
                return subprocess.check_output(['git', *args], cwd=root, text=True).strip()

            git('init', '--quiet')
            (root / 'tool').mkdir()
            (root / 'tool/verify_refactoring.sh').write_text('''set -eu
test "$(git rev-parse HEAD)" = "$GITHUB_SHA"
test "${PWD##*/}" = "$VERIFY_LANE"
test -z "${VERIFY_REUSE_PROOF:-}"
touch build-output
cp "$FIXTURE_RECEIPTS/$VERIFY_LANE.json" "$VERIFY_LANE_RESULT"
test "$VERIFY_LANE" != "$FAIL_LANE"
''')
            git('add', '.')
            git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                'commit', '--quiet', '-m', 'fixture')
            sha = git('rev-parse', 'HEAD')
            proof = Path(directory) / reuse.PROOF_FILE
            for lane, receipt in self.receipts.items():
                receipt['run'][3] = sha
                receipt['seconds'] = {name: 1 for name in shards.step_names(lane)}
                receipt['flutter'] = shards.digest([
                    ('shard', path, total, index)
                    for path in shards.sharded_flutter_files()
                    for total, index in shards.flutter_shards(lane)
                ])
                (Path(directory) / f'{lane}.json').write_text(json.dumps(receipt))
            for failing_lane in ('extended', ''):
                run = subprocess.run(
                    [sys.executable, '-B', str(ROOT / 'tool/verify_shards.py'), 'run'],
                    cwd=root, capture_output=True, text=True, timeout=20,
                    env={**os.environ, 'GITHUB_REPOSITORY': self.identity[0],
                         'GITHUB_RUN_ID': '42', 'GITHUB_RUN_ATTEMPT': '1', 'GITHUB_SHA': sha,
                         'VERIFY_STAGING_CONTRACTS': 'false', 'VERIFY_REUSE_PROOF': str(proof),
                         'FIXTURE_RECEIPTS': directory, 'FAIL_LANE': failing_lane, 'TMPDIR': str(scratch)},
                )
                self.assertEqual(run.returncode, int(bool(failing_lane)), run.stdout + run.stderr)
                self.assertEqual(proof.exists(), not failing_lane)
                self.assertEqual(git('worktree', 'list', '--porcelain').count('worktree '), 1)
                self.assertEqual(list(scratch.iterdir()), [])

    def test_rejects_missing_step_stale_run_and_discovery_mismatch(self):
        for field, value in [
            ('steps', []),
            ('run', self.identity[:-2] + ['b' * 40, 'false']),
            ('flutter', 'other paths'),
            ('gradle', {'discovery': 'other', 'total': 3, 'selected': 1}),
        ]:
            with self.subTest(field=field):
                receipts = copy.deepcopy(self.receipts)
                receipts['extended'][field] = value
                with self.assertRaises(ValueError):
                    shards.merge(receipts, self.identity)

    def test_int14_checks_partition_and_existing_skip_contract(self):
        bad = copy.deepcopy(self.receipts)
        bad['extended']['int14']['case13 success'] = False
        with self.assertRaises(ValueError):
            shards.merge(bad, self.identity)
        del bad['extended']['int14']['case13 success']
        del bad['core']['int14']['case12 reduced soak']
        with self.assertRaises(ValueError):
            shards.merge(bad, self.identity)

    def test_failed_or_missing_lane_cannot_make_a_shared_step_pass(self):
        partial = copy.deepcopy(self.receipts)
        row = next(row for row in partial['core']['steps'] if row[0] == 'flutter-test')
        row[1:] = ['FAIL', '137 (signal 9 KILL)']
        combined = list(shards.failed_rows(partial, self.identity))
        self.assertEqual(len(combined), 13)
        self.assertIn('flutter-test\tFAIL\t137 (signal 9 KILL)', combined)
        combined = list(shards.failed_rows({'core': partial['core']}, self.identity))
        self.assertIn('native-hosts\tNOT_RUN\t-', combined)
        self.assertIn('flutter-test-perf\tNOT_RUN\t-', combined)
        self.assertIn('analyze\tPASS\t0', combined)

    def test_flutter_file_partition_is_exact_including_a_new_suite(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw) / 'test'
            root.mkdir()
            for name in ('b_test.dart', 'c space_test.dart', 'a_test.dart', 'helper.dart'):
                (root / name).touch()
            left, right = map(lambda lane: set(shards.flutter_files(lane, root)), shards.LANES)
            self.assertFalse(left & right)
            self.assertEqual(left | right, set(map(str, root.glob('*_test.dart'))))
            (root / 'new_test.dart').touch()
            found = [p for lane in shards.LANES for p in shards.flutter_files(lane, root)]
            self.assertEqual(sorted(found), sorted(map(str, root.glob('*_test.dart'))))

    def test_checkout_partition_covers_default_suites_and_restore_host_stage(self):
        test_root = ROOT / 'test'
        expected = {
            (Path(directory) / name).relative_to(ROOT).as_posix()
            for directory, _, files in os.walk(test_root, followlinks=False)
            for name in files
            if name.endswith('_test.dart') and (Path(directory) / name).is_file()
        }
        left, right = (
            {Path(path).relative_to(ROOT).as_posix()
             for path in shards.flutter_files(lane, test_root)}
            for lane in shards.LANES
        )
        self.assertFalse(left & right)
        sharded = {Path(path).relative_to(ROOT).as_posix()
                   for path in shards.sharded_flutter_files(test_root)}
        self.assertEqual(left | right, expected - sharded)
        self.assertFalse((left | right) & sharded)
        self.assertLessEqual(sharded, expected)
        slices = [shards.flutter_shards(lane) for lane in shards.LANES]
        totals = {total for lane in slices for total, _ in lane}
        self.assertEqual(len(totals), 1)
        total, = totals
        self.assertGreater(total, 1)
        self.assertTrue(all(slices))
        self.assertCountEqual(
            [index for lane in slices for _, index in lane],
            range(total),
        )
        self.assertLessEqual({
            'test/integration_support/restore_gate_data_host_test.dart',
            'test/integration_support/restore_gate_protocol_host_test.dart',
            'test/services/official_ios_identity_fixture_test.dart',
        }, expected)
        stages = [set(shards.step_names(lane)) for lane in shards.LANES]
        self.assertEqual(stages[0] | stages[1], set(reuse.STEPS))
        self.assertEqual(stages[0] & stages[1], shards.SHARED_STEPS)
        self.assertIn('host-scripts', stages[0])
        self.assertNotIn('host-scripts', stages[1])

    def test_gradle_actual_partition_must_match_dry_run_discovery(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            discovery = root / 'discovery'
            actual = root / 'actual'
            discovery.mkdir()
            actual.mkdir()
            def report(directory, body):
                (directory / 'TEST-fixture.xml').write_text(f'<testsuite>{body}</testsuite>')
            p2 = shards.P2_CLASS
            report(discovery,
                   f'<testcase classname="{p2}" name="real"><skipped/></testcase>'
                   '<testcase classname="example.Other" name="other"><skipped/></testcase>')
            report(actual, f'<testcase classname="{p2}" name="real"/>')
            self.assertEqual(shards.gradle_coverage('extended', discovery, actual)['selected'], 1)
            with self.assertRaises(ValueError):
                shards.gradle_coverage('core', discovery, actual)
            report(actual, f'<testcase classname="{p2}" name="real"><skipped/></testcase>')
            with self.assertRaises(ValueError):
                shards.gradle_coverage('extended', discovery, actual)
            report(actual, f'<testcase classname="{p2}" name="other"/>')
            with self.assertRaises(ValueError):
                shards.gradle_coverage('extended', discovery, actual)


if __name__ == '__main__':
    unittest.main()
