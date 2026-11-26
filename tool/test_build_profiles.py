"""Build profile arg guards (M1b P1-A); no Play credentials or requests.

Verifies against the real build_android_release.sh that the production
profile validates PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER (same env-var path
as staging) and injects it as a dart-define, failing the build step when
it is missing. Executes the extracted case block in bash for both the
present and missing cases.
"""
import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "build_android_release.sh"


def extract_profile_case(text):
    start = text.index('case "$ANDROID_BUILD_PROFILE" in')
    # The block ends at the first line that is exactly "esac".
    lines = text[start:].splitlines(keepends=True)
    out = []
    for line in lines:
        out.append(line)
        if line.strip() == "esac":
            break
    else:
        raise ValueError("profile case block has no esac")
    return "".join(out)


class BuildProfileArgs(unittest.TestCase):
    def setUp(self):
        self.text = SCRIPT.read_text()
        self.case_block = extract_profile_case(self.text)

    def run_profile(self, profile, env_extra):
        with tempfile.NamedTemporaryFile(
            "w", suffix=".sh", delete=False
        ) as f:
            f.write("set -u\n")
            f.write("PROFILE_ARGS=()\n")
            f.write("PROFILE_MAPPING=release\n")
            f.write(f'ANDROID_BUILD_PROFILE="{profile}"\n')
            f.write(self.case_block)
            f.write('printf "ARGS:%s\\n" "${PROFILE_ARGS[*]}"\n')
            runner = f.name
        env = {"PATH": "/usr/bin:/bin"}
        env.update(env_extra)
        try:
            proc = subprocess.run(
                ["bash", runner],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            return proc
        finally:
            Path(runner).unlink()

    def test_production_branch_validates_and_injects(self):
        prod = self.case_block.split("staging)")[0]
        self.assertIn("production)", prod)
        self.assertIn("PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER", prod)
        self.assertIn(
            "--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=", prod
        )

    def test_production_generates_define(self):
        # The Kakao key became a production requirement in 609bc6ca (first-run direct Kakao login); this test was
        # not given it since and failed at 970fee4a. Both defines are asserted.
        proc = self.run_profile(
            "production",
            {
                "PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER": "123456789012",
                "KAKAO_NATIVE_APP_KEY": "synthetic",
            },
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn(
            "ARGS:--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=123456789012"
            " --dart-define=KAKAO_NATIVE_APP_KEY=synthetic",
            proc.stdout,
        )

    def test_production_missing_kakao_key_fails_build_step(self):
        proc = self.run_profile(
            "production", {"PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER": "123456789012"}
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Kakao native app key required", proc.stderr)

    def test_production_missing_number_fails_build_step(self):
        proc = self.run_profile("production", {})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Integrity Cloud project number required", proc.stderr)

    def test_staging_still_requires_number(self):
        proc = self.run_profile("staging", {})
        self.assertNotEqual(proc.returncode, 0)

    # D291 preview: the release code (production args, no flavor/target change) with the staging server only.
    PREVIEW_ENV = {
        "PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER": "123456789012",
        "KAKAO_NATIVE_APP_KEY": "synthetic",
        "COMMUNITY_SUPABASE_URL": "https://v3-staging.worklazy.net",
        "COMMUNITY_SUPABASE_PUBLISHABLE_KEY": "sb_publishable_synthetic",
        "SR_PRODUCTION_COMMUNITY_URL": "https://production.invalid",
    }

    def test_preview_args_equal_production_args(self):
        prod = self.run_profile("production", self.PREVIEW_ENV)
        preview = self.run_profile("preview", self.PREVIEW_ENV)
        self.assertEqual(prod.returncode, 0, msg=prod.stderr)
        self.assertEqual(preview.returncode, 0, msg=preview.stderr)
        self.assertEqual(preview.stdout, prod.stdout)
        self.assertNotIn("--flavor", preview.stdout)
        self.assertNotIn("staging_main.dart", preview.stdout)

    def test_preview_refuses_wrong_server_or_staging_build(self):
        for key, value, message in (
            ("COMMUNITY_SUPABASE_URL", "https://production.invalid", "staging HTTPS origin"),
            ("COMMUNITY_SUPABASE_PUBLISHABLE_KEY", "", "staging public key"),
            ("SR_PRODUCTION_COMMUNITY_URL", "", "SR_PRODUCTION_COMMUNITY_URL"),
            ("SR_PRODUCTION_COMMUNITY_URL", "https://v3-staging.worklazy.net", "SR_PRODUCTION_COMMUNITY_URL"),
            ("SR_STAGING_BUILD", "1", "not a staging flavor"),
            ("SR_TEST_APPLICATION_ID", "com.example", "package override"),
        ):
            env = dict(self.PREVIEW_ENV)
            env[key] = value
            proc = self.run_profile("preview", env)
            self.assertNotEqual(proc.returncode, 0, msg=key)
            self.assertIn(message, proc.stderr, msg=key)


class BuildMetadata(unittest.TestCase):
    @unittest.skipUnless(shutil.which("java"), "requires a JDK to reproduce JVM option banners")
    def test_build_meta_records_jdk_version_without_option_banners(self):
        clean_env = os.environ.copy()
        for name in ("JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS"):
            clean_env.pop(name, None)
        version = subprocess.check_output(["java", "-version"], env=clean_env,
                                          stderr=subprocess.STDOUT, text=True, timeout=30)
        expected = next(line for line in version.splitlines()
                        if line.startswith(('openjdk version "', 'java version "')))

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            scratch = root / "sr-ci-scratch" / "job-example"
            scratch.mkdir(parents=True)
            flutter = root / "flutter"
            flutter.write_text("#!/bin/sh\nprintf '%s\\n' '{\"frameworkVersion\": \"3.47.5\"}'\n")
            flutter.chmod(0o755)
            env = dict(clean_env, FLUTTER_BIN=str(flutter),
                       JAVA_TOOL_OPTIONS=f'"-Djava.io.tmpdir={scratch}"',
                       _JAVA_OPTIONS="-Dsr.test.banner=true")
            banner = subprocess.check_output(["java", "-version"], env=env,
                                             stderr=subprocess.STDOUT, text=True, timeout=30)
            self.assertIn("Picked up JAVA_TOOL_OPTIONS:", banner)
            self.assertIn("Picked up _JAVA_OPTIONS:", banner)
            self.assertIn(str(scratch), banner)
            subprocess.run(
                ["bash", "-euo", "pipefail", "-c",
                 'source "$1/build_android_common.sh"; write_android_build_meta "$1" "$2" 0.0.0 1 test',
                 "bash", str(ROOT), str(root)],
                env=env, check=True, capture_output=True, text=True, timeout=30,
            )
            raw = (root / "build-meta.json").read_text()
            self.assertEqual(json.loads(raw)["jdk"], expected)
            self.assertNotIn("Picked up", raw)
            self.assertNotIn(str(scratch), raw)


if __name__ == "__main__":
    unittest.main()
