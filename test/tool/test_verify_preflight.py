"""Exercise the real verify entry point without running the full test schedule."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class VerifyPreflightTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix='verify-preflight-')
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / 'tool').mkdir()
        (self.root / 'bin').mkdir()
        self.bin = self.root / 'bin'
        for name in ('bash', 'dirname', 'git', 'tr', 'mktemp', 'rm'):
            (self.bin / name).symlink_to(shutil.which(name))
        (self.bin / 'python3').symlink_to(sys.executable)
        self.write_executable(self.bin / 'node', 'exit 0')
        self.font = self.root / 'synthetic-font.ttc'
        self.font.touch()
        for name in ('verify_refactoring.sh', 'flutter-version'):
            shutil.copyfile(ROOT / 'tool' / name, self.root / 'tool' / name)
        (self.root / 'tool/verify_java_runtime.py').touch()
        shutil.copyfile(ROOT / 'tool/verify_preflight.py', self.root / 'tool/preflight_impl.py')
        # Substitute a fixture font path without changing the production check.
        (self.root / 'tool/verify_preflight.py').write_text(
            'from pathlib import Path\nimport preflight_impl\n'
            'preflight_impl.CJK_FONT = Path("synthetic-font.ttc")\n'
            'raise SystemExit(preflight_impl.main())\n'
        )
        (self.root / 'tool/verify_steps.sh').write_text(
            'verify_steps_declare() { :; }\n'
            'verify_steps_finish() { return "$1"; }\n'
            'run_step() {\n'
            '  echo "first-step:$1 tz:$TZ"\n'
            '  exit 91\n'
            '}\n'
        )
        self.flutter = self.root / 'flutter'
        version = (ROOT / 'tool/flutter-version').read_text().strip()
        self.write_executable(
            self.flutter, f"""[[ "$1" == --version ]] || exit 92\nprintf '%s\\n' '{json.dumps({"frameworkVersion": version})}'""",
        )
        self.env = {
            'PATH': str(self.bin),
            'HOME': str(self.root),
            'TMPDIR': str(self.root),
            'JAVA_HOME': str(self.root / 'jdk-fixture'),
            'FLUTTER_BIN': str(self.flutter),
            'TZ': 'UTC',
            'PYTHONDONTWRITEBYTECODE': '1',
        }
        self.git('init', '--quiet')
        self.git('-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.test',
                 'commit', '--allow-empty', '--quiet', '-m', 'fixture')
        self.git('tag', 'v2.7.5')

    @staticmethod
    def write_executable(path, command):
        path.write_text(f'#!/bin/bash\n{command}\n')
        path.chmod(0o755)

    def git(self, *args):
        subprocess.run([self.bin / 'git', *args], cwd=self.root, env=self.env,
                       check=True, stdout=subprocess.DEVNULL)

    def verify(self):
        return subprocess.run(
            [self.bin / 'bash', 'tool/verify_refactoring.sh'],
            cwd=self.root, env=self.env, text=True, capture_output=True, timeout=10,
        )

    def assert_preflight_failure(self, hint):
        result = self.verify()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(hint, result.stderr)
        self.assertNotIn('first-step:', result.stdout)

    def test_missing_font(self):
        self.font.unlink()
        self.assert_preflight_failure('sudo apt-get install -y fonts-noto-cjk')

    def test_missing_node(self):
        (self.bin / 'node').unlink()
        self.assert_preflight_failure('Install Node.js 22+ and put node on PATH')

    def test_missing_fixture_tag(self):
        self.git('tag', '--delete', 'v2.7.5')
        self.assert_preflight_failure('refs/tags/v2.7.5 is required. Run bash tool/verify_fixture_tags.sh')

    def test_utc_caller_and_flutter_date_fixtures_use_seoul_timezone(self):
        result = self.verify()
        self.assertEqual(result.returncode, 91, result.stdout + result.stderr)
        self.assertIn('first-step:pub-get tz:Asia/Seoul', result.stdout)
        timezone = result.stdout.strip().split('tz:', 1)[1]
        pin = (ROOT / 'tool/flutter-version').read_text().strip()
        flutter = os.environ.get('FLUTTER_BIN') or Path.home() / f'development/flutter-{pin}/bin/flutter'
        dates = subprocess.run(
            [flutter, 'test', '--no-pub', '--reporter', 'expanded',
             'test/services/raw_detail_test.dart', 'test/services/supplement_completion_test.dart'],
            cwd=ROOT, env={**os.environ, 'TZ': timezone},
            text=True, capture_output=True, timeout=120,
        )
        self.assertEqual(dates.returncode, 0, dates.stdout + dates.stderr)

    def test_native_builder_uses_custom_gradle_cache_and_default(self):
        builder_dir = self.root / 'test/native/android_campaign_host'
        builder_dir.mkdir(parents=True)
        builder = builder_dir / 'build_v2.py'
        shutil.copyfile(ROOT / 'test/native/android_campaign_host/build_v2.py', builder)
        (builder_dir / 'host-inputs.json').write_text('{"kotlin":[],"metadata":[]}')
        dependency = b'dummy cached jar'
        (builder_dir / 'toolchain.json').write_text(json.dumps({
            'test.jar': {
                'url': (self.root / 'unavailable-download.jar').as_uri(),
                'sha256': hashlib.sha256(dependency).hexdigest(),
            },
        }))
        (self.root / 'jdk-fixture/bin').mkdir(parents=True)
        # The compiler stub stops the build after the real dependency lookup.
        self.write_executable(self.root / 'jdk-fixture/bin/java', 'exit 73')
        for gradle_home in (self.root / 'custom-gradle', self.root / '.gradle'):
            with self.subTest(cache=gradle_home.name):
                cache = gradle_home / 'caches/modules-2/files-2.1/test'
                cache.mkdir(parents=True)
                (cache / 'unavailable-download.jar').write_bytes(dependency)
                out = self.root / (gradle_home.name + '-out')
                env = {**self.env, 'CAMPAIGN_HOST_OUT': str(out)}
                if gradle_home.name != '.gradle':
                    env['GRADLE_USER_HOME'] = str(gradle_home)
                result = subprocess.run(
                    [sys.executable, builder], cwd=self.root, env=env, text=True,
                    capture_output=True, timeout=10,
                )
                self.assertIn("returned non-zero exit status 73", result.stderr)
                self.assertEqual((out / 'test.jar').read_bytes(), dependency)


if __name__ == '__main__':
    unittest.main()
