"""Build profile arg guards (M1b P1-A); no Play credentials or requests.

Verifies against the real build_android_release.sh that the production
profile validates PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER (same env-var path
as staging) and injects it as a dart-define, failing the build step when
it is missing. Executes the extracted case block in bash for both the
present and missing cases.
"""
import re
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
        proc = self.run_profile(
            "production", {"PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER": "123456789012"}
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn(
            "ARGS:--dart-define=PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER=123456789012",
            proc.stdout,
        )

    def test_production_missing_number_fails_build_step(self):
        proc = self.run_profile("production", {})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("Integrity Cloud project number required", proc.stderr)

    def test_staging_still_requires_number(self):
        proc = self.run_profile("staging", {})
        self.assertNotEqual(proc.returncode, 0)


if __name__ == "__main__":
    unittest.main()
