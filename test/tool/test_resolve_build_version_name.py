"""Offline tests for tool/resolve_build_version_name.py (issue 86).

The alpha candidate name must reach the AAB manifest / artifact name / Play release name, while
staging-internal and preview-internal keep the version name from their policy files.
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[2] / 'tool'
sys.path.insert(0, str(TOOL))

import staging_internal_policy as policy  # noqa: E402
from resolve_build_version_name import (  # noqa: E402
    VersionNameError,
    main,
    resolve,
)

SCRIPT = TOOL / 'resolve_build_version_name.py'


class Resolve(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.version = Path(self.tmp.name) / 'VERSION'
        self.version.write_text('2.7.21+329\n', encoding='utf-8')

    def test_alpha_without_candidate_uses_version_file(self):
        self.assertEqual(resolve('alpha', str(self.version)), '2.7.21')

    def test_alpha_candidate_wins_over_stale_version_file(self):
        self.assertEqual(resolve('alpha', str(self.version), '2.7.22'), '2.7.22')
        self.assertEqual(resolve('alpha', str(self.version), '  2.7.22  '), '2.7.22')

    def test_alpha_candidate_rejects_loose_formats(self):
        for candidate in ('2.7.22+330', 'v2.7.22', '2.7', '2.7.22.1', '2.7.22-beta', '2,7,22'):
            with self.subTest(candidate=candidate):
                with self.assertRaises(VersionNameError):
                    resolve('alpha', str(self.version), candidate)

    def test_internal_profiles_keep_the_policy_name(self):
        for profile in ('staging-internal', 'preview-internal'):
            self.assertEqual(resolve(profile), policy.version_name(profile))

    def test_internal_profiles_refuse_a_candidate(self):
        for profile in ('staging-internal', 'preview-internal'):
            with self.subTest(profile=profile):
                with self.assertRaisesRegex(VersionNameError, '지정할 수 없습니다'):
                    resolve(profile, candidate='2.7.22')

    def test_unknown_profile_is_rejected(self):
        with self.assertRaises(VersionNameError):
            resolve('production', str(self.version))

    def test_missing_version_file_is_rejected(self):
        with self.assertRaises(VersionNameError):
            resolve('alpha', str(self.version) + '.missing')


class CommandLine(unittest.TestCase):
    def _run(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, check=False)

    def test_alpha_candidate_is_printed(self):
        result = self._run('--profile', 'alpha', '--candidate-version-name', '2.7.22')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), '2.7.22')

    def test_bad_candidate_exits_one(self):
        result = self._run('--profile', 'alpha', '--candidate-version-name', '2.7.22+330')
        self.assertEqual(result.returncode, 1)
        self.assertIn('major.minor.patch', result.stderr)

    def test_internal_candidate_exits_one(self):
        result = self._run('--profile', 'preview-internal', '--candidate-version-name', '2.7.22')
        self.assertEqual(result.returncode, 1)

    def test_main_returns_zero(self):
        self.assertEqual(main(['--profile', 'alpha', '--candidate-version-name', '2.7.22']), 0)


if __name__ == '__main__':
    unittest.main()
