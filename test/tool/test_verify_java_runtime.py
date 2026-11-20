"""Exercise the workflow's JDK block and the verify entry point without running later gates."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / '.github/workflows/verify.yml'
MARKER = 'verify-java-test-marker'


class VerifyJavaRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='verify-java-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'tool').mkdir()
        for name in ('verify_refactoring.sh', 'verify_java_runtime.py', 'verify_steps.sh', 'flutter-version'):
            shutil.copyfile(ROOT / 'tool' / name, self.root / 'tool' / name)
        self.flutter = self.root / 'flutter'
        self.flutter.write_text('#!/bin/bash\necho reached-flutter >&2\nexit 91\n')
        self.flutter.chmod(0o755)

    def jdk(self, major, compiler=None, runtime_home=None, exit_code=0):
        home = self.root / ('jdk' + str(major))
        (home / 'bin').mkdir(parents=True)
        banner = 'if [[ "${JAVA_TOOL_OPTIONS:-}" != "${EXPECTED_JAVA_TOOL_OPTIONS:-}" ]]; then exit 38; fi\n' \
                 'if [[ -n "${JAVA_TOOL_OPTIONS:-}" ]]; then\n' \
                 '  printf "Picked up JAVA_TOOL_OPTIONS: %s\\n" "$JAVA_TOOL_OPTIONS" >&2\n' \
                 'fi\n'
        java = home / 'bin/java'
        java.write_text('#!/bin/bash\n' + banner +
                        f'echo "Property settings:" >&2\n'
                        f'echo "    java.specification.version = {major}" >&2\n'
                        f'echo "    java.home = {runtime_home or home}" >&2\n'
                        f'echo \'openjdk version "{major}.0.1"\' >&2\n'
                        f'exit {exit_code}\n')
        javac = home / 'bin/javac'
        javac.write_text('#!/bin/bash\n' + banner + f'echo "javac {compiler or major}.0.1"\n')
        java.chmod(0o755)
        javac.chmod(0o755)
        return home

    def run_gate(self, home, *, ci=False, marked=False, path_home=None):
        env = {
            'PATH': f'{path_home or home}/bin:{os.defpath}',
            'HOME': str(self.root),
            'JAVA_HOME': str(home),
            'FLUTTER_BIN': str(self.flutter),
        }
        if marked:
            env['JAVA_TOOL_OPTIONS'] = f'-Dreview.marker={MARKER}'
            env['EXPECTED_JAVA_TOOL_OPTIONS'] = env['JAVA_TOOL_OPTIONS']
        command = ['bash', 'tool/verify_refactoring.sh']
        if ci:
            block = re.search(
                r'^      - name: Verify job JDK 21\n        shell: bash\n        run: \|\n'
                r'((?:^          .*\n)+)', WORKFLOW.read_text(), re.M,
            )
            self.assertIsNotNone(block)
            command = ['bash', '--noprofile', '--norc', '-eo', 'pipefail', '-c',
                       '\n'.join(line[10:] for line in block[1].splitlines())]
        return subprocess.run(command, cwd=self.root, env=env, text=True,
                              capture_output=True, timeout=10)

    def assert_clean_output(self, result):
        for output in (result.stdout, result.stderr):
            self.assertNotIn(MARKER, output)
            self.assertNotIn('Picked up JAVA_TOOL_OPTIONS', output)
            self.assertNotIn('Property settings:', output)

    def test_explicit_17_rejected_before_flutter(self):
        result = self.run_gate(self.jdk(17))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('requires matching java/javac JDK 21+', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)

    def test_21_reaches_next_real_gate(self):
        result = self.run_gate(self.jdk(21), path_home=self.jdk(17))
        self.assertIn('Verification JDK:', result.stdout)
        self.assertIn('reached-flutter', result.stderr)
        self.assertNotEqual(result.returncode, 0)  # sentinel stops the fixture, never claims a full PASS

    def test_newer_jdk_not_rejected_by_minimum_requirement(self):
        result = self.run_gate(self.jdk(25))
        self.assertIn('reached-flutter', result.stderr)

    def test_mixed_runtime_compiler_rejected(self):
        home = self.jdk(21, compiler=17)
        for ci in (True, False):
            with self.subTest(ci=ci):
                result = self.run_gate(home, ci=ci, marked=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('requires matching java/javac JDK 21', result.stderr)
                self.assertNotIn('reached-flutter', result.stderr)
                self.assert_clean_output(result)

    def test_invalid_explicit_home_not_replaced(self):
        fallback = self.jdk(21)
        for ci in (True, False):
            with self.subTest(ci=ci):
                result = self.run_gate(self.root / 'absent', ci=ci, marked=True, path_home=fallback)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('requires a complete JDK 21', result.stderr)
                self.assertNotIn('reached-flutter', result.stderr)
                self.assert_clean_output(result)

    def test_compiler_symlink_to_other_installation_rejected(self):
        first, second = self.jdk(21), self.jdk(25)
        (first / 'bin/javac').unlink()
        (first / 'bin/javac').symlink_to(second / 'bin/javac')
        # Match the feature version, so the installation check itself must catch this.
        (second / 'bin/javac').write_text('#!/bin/bash\necho "javac 21.0.1"\n')
        result = self.run_gate(first)
        self.assertIn('must belong to the same JAVA_HOME', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)

    def test_21_with_launcher_banner_passes_both_gates_without_raw_output(self):
        home = self.jdk(21)
        ci = self.run_gate(home, ci=True, marked=True)
        self.assertEqual(ci.returncode, 0)
        local = self.run_gate(home, marked=True)
        self.assertIn('reached-flutter', local.stderr)
        for result in (ci, local):
            self.assertIn('Verification JDK: Java 21', result.stdout)
            self.assert_clean_output(result)

    def test_17_with_launcher_banner_rejected_by_both_gates(self):
        home = self.jdk(17)
        for ci in (True, False):
            with self.subTest(ci=ci):
                result = self.run_gate(home, ci=ci, marked=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('requires matching java/javac JDK 21', result.stderr)
                self.assertNotIn('reached-flutter', result.stderr)
                self.assert_clean_output(result)

    def test_ci_rejects_25(self):
        result = self.run_gate(self.jdk(25), ci=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('requires matching java/javac JDK 21;', result.stderr)

    def test_ci_rejects_path_from_different_installation(self):
        result = self.run_gate(self.jdk(21), ci=True, path_home=self.jdk(25))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('job PATH must select java/javac from JAVA_HOME', result.stderr)

    def test_java_home_property_mismatch_rejected(self):
        home = self.jdk(21, runtime_home=self.root / MARKER)
        for ci in (True, False):
            with self.subTest(ci=ci):
                result = self.run_gate(home, ci=ci, marked=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('java.home differs from JAVA_HOME', result.stderr)
                self.assertNotIn('reached-flutter', result.stderr)
                self.assert_clean_output(result)

    def test_probe_failure_exits_without_raw_output(self):
        home = self.jdk(21, exit_code=37)
        for ci in (True, False):
            with self.subTest(ci=ci):
                result = self.run_gate(home, ci=ci, marked=True)
                self.assertEqual(result.returncode, 37)
                self.assertIn('java version probe failed (exit 37)', result.stderr)
                self.assertNotIn('reached-flutter', result.stderr)
                self.assert_clean_output(result)


if __name__ == '__main__':
    unittest.main()
