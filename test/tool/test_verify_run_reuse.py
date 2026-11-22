#!/usr/bin/env python3
"""Offline checks for the Play build's verify run validation."""

import json
from pathlib import Path
import re
import subprocess
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tool"))
from verify_run_reuse import VerificationError, validate


class VerifyRunReuseTest(unittest.TestCase):
    repo = "example/mobile"
    sha = "a" * 40
    run_path = "repos/example/mobile/actions/runs/123"
    jobs_path = run_path + "/attempts/2/jobs?per_page=100"
    log_path = "repos/example/mobile/actions/jobs/456/logs"

    def setUp(self):
        self.run = {
            "id": 123,
            "run_attempt": 2,
            "repository": {"full_name": self.repo},
            "head_repository": {"full_name": self.repo},
            "head_sha": self.sha,
            "path": ".github/workflows/verify.yml",
            "name": "Verify mobile contracts",
            "event": "workflow_dispatch",
            "status": "completed",
            "conclusion": "success",
        }
        self.job = {
            "name": "verify", "id": 456, "run_id": 123, "head_sha": self.sha,
            "status": "completed", "conclusion": "success",
            "steps": [{
                "name": "Verify with pinned SDK and fixtures",
                "status": "completed", "conclusion": "success",
            }],
        }
        self.log = """== verify staging_contracts: false
== verify step results (NOT_RUN is not a pass)
step                         result   time    exit
pub-get                      PASS     2s      0
analyze                      PASS     3s      0
native-hosts                 PASS     20s     0
flutter-test                 PASS     44s     0
flutter-test-perf            PASS     2s      0
prefs-inventory              PASS     3s      0
host-scripts                 PASS     42s     0
dart-host-integrations       PASS     32s     0
int14-golden                 PASS     59s     0
gradle-app                   PASS     21s     0
gradle-file-storage          PASS     3s      0
gradle-attestation           PASS     74s     0  STALL_DUMPED(paths)
kakao-key-gate               PASS     2s      0
== verify: PASS (all 13 steps ran and passed)
"""
        self.requests = []

    def fetch(self, path):
        self.requests.append(path)
        return {
            self.run_path: json.dumps(self.run),
            self.jobs_path: json.dumps({"total_count": 1, "jobs": [self.job]}),
            self.log_path: self.log,
        }[path]

    def validate(self, profile="alpha", reuse=""):
        validate(self.repo, self.sha, "123", reuse, profile, fetch=self.fetch)

    def test_accepts_all_profiles_with_the_matching_mode(self):
        for profile in ("alpha", "preview-internal", "staging-internal"):
            with self.subTest(profile=profile):
                if profile == "staging-internal":
                    self.log = self.log.replace("staging_contracts: false", "staging_contracts: true")
                self.requests.clear()
                self.validate(profile)
                self.assertEqual(self.requests, [self.run_path, self.jobs_path, self.log_path])

    def test_accepts_github_timestamp_prefixes(self):
        self.log = "\n".join("2026-11-22T12:01:10.1234567Z " + line for line in self.log.splitlines())
        self.validate()

    def test_accepts_the_verify_scripts_ledger_format(self):
        script = Path("tool/verify_refactoring.sh").read_text().replace("\\\n", "")
        names = re.search(r"^verify_steps_declare (.+)$", script, re.M).group(1).split()
        result = subprocess.run(
            ["bash", "-c", """
                set -e
                source tool/verify_steps.sh
                verify_steps_declare "$@"
                for name in "$@"; do run_step "$name" true; done
                verify_steps_finish 0
            """, "verify-ledger", *names],
            capture_output=True, check=True, text=True,
        )
        self.log = "== verify staging_contracts: false\n" + result.stdout
        self.validate()

    def test_rejects_both_reuse_inputs_without_calling_github(self):
        with self.assertRaisesRegex(VerificationError, "cannot be used together"):
            self.validate("staging-internal", reuse="789")
        self.assertEqual(self.requests, [])

    def test_rejects_a_different_repository_sha_or_workflow(self):
        for field, value, message in [
            ("repository", {"full_name": "example/other"}, "this repository"),
            ("head_repository", {"full_name": "example/fork"}, "this repository"),
            ("head_sha", "b" * 40, "SHA does not match"),
            ("path", ".github/workflows/other.yml", "manual verify.yml"),
            ("name", "A different check", "manual verify.yml"),
            ("event", "pull_request", "manual verify.yml"),
        ]:
            with self.subTest(field=field):
                original = self.run[field]
                self.run[field] = value
                with self.assertRaisesRegex(VerificationError, message):
                    self.validate()
                self.run[field] = original

    def test_rejects_a_failed_or_unfinished_run(self):
        self.run["conclusion"] = "failure"
        with self.assertRaisesRegex(VerificationError, "not completed successfully"):
            self.validate()
        self.run.update(status="in_progress", conclusion=None)
        with self.assertRaisesRegex(VerificationError, "not completed successfully"):
            self.validate()

    def test_rejects_a_failed_job_or_skipped_sdk_step(self):
        self.job["conclusion"] = "failure"
        with self.assertRaisesRegex(VerificationError, "job .* did not complete"):
            self.validate()
        self.job["conclusion"] = "success"
        self.job["steps"][0]["conclusion"] = "skipped"
        with self.assertRaisesRegex(VerificationError, "pinned-SDK .* did not complete"):
            self.validate()

    def test_rejects_incomplete_ledger_even_with_the_pass_footer(self):
        self.log = self.log.replace("flutter-test                 PASS     44s     0",
                                    "flutter-test                 NOT_RUN          -")
        with self.assertRaisesRegex(VerificationError, "flutter-test did not pass"):
            self.validate()

    def test_rejects_missing_ledger_or_footer(self):
        original = self.log
        self.log = original.replace("gradle-file-storage          PASS     3s      0\n", "")
        with self.assertRaisesRegex(VerificationError, "result table is incomplete"):
            self.validate()
        self.log = original.replace("== verify: PASS (all 13 steps ran and passed)", "")
        with self.assertRaisesRegex(VerificationError, "final PASS for all 13"):
            self.validate()

    def test_rejects_missing_or_wrong_staging_mode(self):
        with self.assertRaisesRegex(VerificationError, "staging_contracts"):
            self.validate("staging-internal")
        self.log = self.log.replace("staging_contracts: false", "staging_contracts: true")
        with self.assertRaisesRegex(VerificationError, "staging_contracts"):
            self.validate("preview-internal")
        self.log = self.log.removeprefix("== verify staging_contracts: true\n")
        with self.assertRaisesRegex(VerificationError, "staging_contracts"):
            self.validate("alpha")


if __name__ == "__main__":
    unittest.main()
