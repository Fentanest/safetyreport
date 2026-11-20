"""Exercise the actual verify entry point in a disposable checkout, before any expensive gate."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class VerifyJavaRuntimeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='verify-java-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        (self.root / 'tool').mkdir()
        for name in ('verify_refactoring.sh', 'verify_steps.sh', 'flutter-version'):
            shutil.copyfile(ROOT / 'tool' / name, self.root / 'tool' / name)
        self.flutter = self.root / 'flutter'
        self.flutter.write_text('#!/bin/bash\necho reached-flutter >&2\nexit 91\n')
        self.flutter.chmod(0o755)

    def jdk(self, major, compiler=None):
        home = self.root / ('jdk' + str(major))
        (home / 'bin').mkdir(parents=True)
        java = home / 'bin/java'
        java.write_text(f'#!/bin/bash\necho "    java.specification.version = {major}" >&2\n'
                        f'echo "    java.home = {home}" >&2\n')
        javac = home / 'bin/javac'
        javac.write_text(f'#!/bin/bash\necho "javac {compiler or major}.0.1"\n')
        java.chmod(0o755)
        javac.chmod(0o755)
        return home

    def run_verify(self, home):
        env = {**os.environ, 'JAVA_HOME': str(home), 'FLUTTER_BIN': str(self.flutter)}
        return subprocess.run(['bash', 'tool/verify_refactoring.sh'], cwd=self.root,
                              env=env, text=True, capture_output=True)

    def test_explicit_17_rejected_before_flutter(self):
        result = self.run_verify(self.jdk(17))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('requires matching java/javac JDK 21+', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)

    def test_21_reaches_next_real_gate(self):
        result = self.run_verify(self.jdk(21))
        self.assertIn('Verification JDK:', result.stdout)
        self.assertIn('reached-flutter', result.stderr)
        self.assertNotEqual(result.returncode, 0)  # sentinel stops the fixture, never claims a full PASS

    def test_newer_jdk_not_rejected_by_minimum_requirement(self):
        result = self.run_verify(self.jdk(25))
        self.assertIn('reached-flutter', result.stderr)

    def test_mixed_runtime_compiler_rejected(self):
        result = self.run_verify(self.jdk(21, compiler=17))
        self.assertIn('requires matching java/javac JDK 21+', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)

    def test_invalid_explicit_home_not_replaced(self):
        result = self.run_verify(self.root / 'absent')
        self.assertIn('requires a complete JDK 21+', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)

    def test_compiler_symlink_to_other_installation_rejected(self):
        first, second = self.jdk(21), self.jdk(25)
        (first / 'bin/javac').unlink()
        (first / 'bin/javac').symlink_to(second / 'bin/javac')
        # Match the feature version, so the installation check itself must catch this.
        (second / 'bin/javac').write_text('#!/bin/bash\necho "javac 21.0.1"\n')
        result = self.run_verify(first)
        self.assertIn('must belong to the same JAVA_HOME', result.stderr)
        self.assertNotIn('reached-flutter', result.stderr)


if __name__ == '__main__':
    unittest.main()
