#!/usr/bin/env python3
"""Offline checks for the Play build's verify run validation."""

from contextlib import chdir, contextmanager, redirect_stdout
from functools import partial
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import urllib.error
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tool"))
from verify_run_reuse import (
    PROOF_FILE, PROOF_LIMIT, ZIP_LIMIT, VerificationError, api_get, main, validate,
)


class VerifyRunReuseTest(unittest.TestCase):
    repo = "example/mobile"
    sha = "a" * 40
    run_path = "repos/example/mobile/actions/runs/123"
    jobs_path = run_path + "/attempts/2/jobs?per_page=100"
    artifact_name = f"verify-reuse-123-2-{sha}"
    artifacts_path = run_path + f"/artifacts?name={artifact_name}"
    zip_path = "repos/example/mobile/actions/artifacts/789/zip"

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
            "steps": [
                {"name": name, "status": "completed", "conclusion": "success"}
                for name in ("Verify with pinned SDK and fixtures", "Publish verify reuse proof")
            ],
        }
        self.artifact = {
            "id": 789, "name": self.artifact_name, "expired": False,
            "size_in_bytes": 600, "workflow_run": {"id": 123, "head_sha": self.sha},
        }
        self.proof = f"""verify-reuse-v1\t{self.repo}\t123\t2\t{self.sha}\tfalse
pub-get\tPASS\t0
analyze\tPASS\t0
native-hosts\tPASS\t0
flutter-test\tPASS\t0
flutter-test-perf\tPASS\t0
prefs-inventory\tPASS\t0
host-scripts\tPASS\t0
dart-host-integrations\tPASS\t0
int14-golden\tPASS\t0
gradle-app\tPASS\t0
gradle-file-storage\tPASS\t0
gradle-attestation\tPASS\t0
kakao-key-gate\tPASS\t0
"""
        self.requests = []
        # None means the default single, valid verify-proof.tsv entry. Tests set a
        # list of (name, contents) pairs to build a malformed proof ZIP.
        self.zip_entries = None
        self.zip_size = 0

    def fetch(self, stage, path, limit):
        self.requests.append((stage, path))
        if path == self.zip_path:
            body = io.BytesIO()
            with zipfile.ZipFile(body, "w", zipfile.ZIP_DEFLATED) as archive:
                for name, data in self.zip_entries or [(PROOF_FILE, self.proof)]:
                    archive.writestr(name, data)
            self.zip_size = len(body.getvalue())
            return body.getvalue(), 200
        payload = {
            self.run_path: self.run,
            self.jobs_path: {"total_count": 1, "jobs": [self.job]},
            self.artifacts_path: {"total_count": 1, "artifacts": [self.artifact]},
        }[path]
        return json.dumps(payload).encode(), 200

    def validate(self, profile="alpha", reuse="", build_sha=None):
        return validate(self.repo, build_sha or self.sha, "123", reuse, profile, fetch=self.fetch)

    def git(self, *args):
        return subprocess.run(["git", *args], capture_output=True, text=True, check=True).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def set_verified_sha(self, verified_sha):
        previous_sha = self.run["head_sha"]
        self.run["head_sha"] = self.job["head_sha"] = verified_sha
        self.artifact_name = self.artifact_name.replace(previous_sha, verified_sha)
        self.artifacts_path = self.run_path + f"/artifacts?name={self.artifact_name}"
        self.artifact.update(name=self.artifact_name,
                             workflow_run={"id": 123, "head_sha": verified_sha})
        self.proof = self.proof.replace(previous_sha, verified_sha)

    @contextmanager
    def git_history(self):
        with tempfile.TemporaryDirectory() as directory, chdir(directory):
            self.git("init", "-q")
            self.git("config", "user.name", "Verify test")
            self.git("config", "user.email", "verify@example.test")
            self.git("config", "commit.gpgSign", "false")
            self.git("config", "core.fileMode", "true")
            self.git("config", "diff.renames", "true")
            note = Path("docs/releases/unreleased.md")
            note.parent.mkdir(parents=True)
            note.write_text("Original notes\n")
            code = Path("app.dart")
            code.write_text("const version = 1;\n")
            verified_sha = self.commit("Verified tree")
            self.set_verified_sha(verified_sha)
            yield note, code, verified_sha

    def test_accepts_an_ancestor_with_only_an_unreleased_note_edit(self):
        with self.git_history() as (note, _, verified_sha):
            note.write_text("Updated notes\n")
            build_sha = self.commit("Edit the unreleased note")
            self.assertNotEqual(verified_sha, build_sha)
            self.assertEqual(self.validate(build_sha=build_sha), verified_sha)
            self.assertIn(("artifacts", self.artifacts_path), self.requests)
            self.assertIn(("artifact-download", self.zip_path), self.requests)

            with patch.dict(self.job, {"head_sha": build_sha}):
                with self.assertRaisesRegex(VerificationError, "stage=jobs.*SHA"):
                    self.validate(build_sha=build_sha)
            with patch.dict(self.artifact, {"workflow_run": {"id": 123, "head_sha": build_sha}}):
                with self.assertRaisesRegex(VerificationError, "stage=artifacts.*SHA"):
                    self.validate(build_sha=build_sha)
            self.proof = self.proof.replace(verified_sha, build_sha)
            with self.assertRaisesRegex(VerificationError, "stage=proof.*SHA"):
                self.validate(build_sha=build_sha)

    def test_main_reports_both_verified_and_build_shas(self):
        with self.git_history() as (note, _, verified_sha):
            note.write_text("Updated notes\n")
            build_sha = self.commit("Edit the unreleased note")
            self.assertNotEqual(verified_sha, build_sha)
            env = {
                "GITHUB_REPOSITORY": self.repo,
                "GITHUB_SHA": build_sha,
                "VERIFIED_RUN_ID": "123",
                "REUSE_RUN_ID": "",
                "BUILD_PROFILE": "production",
            }
            stdout = io.StringIO()
            with patch.dict(os.environ, env), patch(
                "verify_run_reuse.validate", partial(validate, fetch=self.fetch),
            ), redirect_stdout(stdout):
                self.assertEqual(main(), 0)
            self.assertIn(f"verified_sha={verified_sha}", stdout.getvalue())
            self.assertIn(f"build_sha={build_sha}", stdout.getvalue())

    def test_rejects_code_changes_with_or_without_a_note_edit(self):
        with self.git_history() as (note, code, _):
            code.write_text("const version = 2;\n")
            code_sha = self.commit("Edit code")
            note.write_text("Updated notes\n")
            mixed_sha = self.commit("Also edit the unreleased note")
            for build_sha in (code_sha, mixed_sha):
                with self.subTest(build_sha=build_sha), self.assertRaisesRegex(
                    VerificationError, r"stage=history.*app\.dart.*outside the allowlist"
                ):
                    self.validate(build_sha=build_sha)
            self.assertEqual(self.requests, [("run", self.run_path)] * 2)

    def test_rejects_an_unrelated_commit_with_only_a_note_difference(self):
        with self.git_history() as (note, _, _):
            self.git("checkout", "--orphan", "unrelated")
            note.write_text("Updated notes\n")
            build_sha = self.commit("Unrelated root")
            with self.assertRaisesRegex(VerificationError, "stage=history.*not an ancestor"):
                self.validate(build_sha=build_sha)
            self.assertEqual(self.requests, [("run", self.run_path)])

    def test_rejects_note_rename_deletion_mode_change_and_symlink(self):
        with self.git_history() as (note, _, verified_sha):
            renamed = note.with_name("v2.7.7.md")
            note.rename(renamed)
            rename_sha = self.commit("Rename the unreleased note")
            self.git("reset", "--hard", verified_sha)
            note.unlink()
            deletion_sha = self.commit("Delete the unreleased note")
            self.git("reset", "--hard", verified_sha)
            note.chmod(0o755)
            mode_sha = self.commit("Make the unreleased note executable")
            self.git("reset", "--hard", verified_sha)
            note.unlink()
            note.symlink_to("../../app.dart")
            symlink_sha = self.commit("Replace the unreleased note with a symlink")

            for build_sha, message in (
                (rename_sha, r"unreleased\.md.*v2\.7\.7\.md.*outside the allowlist"),
                (deletion_sha, r"unreleased\.md.*regular file content edit.* D "),
                (mode_sha, r"unreleased\.md.*100644 -> 100755"),
                (symlink_sha, r"unreleased\.md.*100644 -> 120000"),
            ):
                with self.subTest(build_sha=build_sha), self.assertRaisesRegex(
                    VerificationError, message
                ):
                    self.validate(build_sha=build_sha)
            self.assertEqual(self.requests, [("run", self.run_path)] * 4)

    def test_rejects_changing_an_existing_symlink_at_the_note_path(self):
        with self.git_history() as (note, _, _):
            note.unlink()
            note.symlink_to("../../app.dart")
            self.set_verified_sha(self.commit("Use a symlink at the note path"))
            note.unlink()
            note.symlink_to("../../other.dart")
            build_sha = self.commit("Change the symlink target")
            with self.assertRaisesRegex(
                VerificationError, r"stage=history.*unreleased\.md.*M 120000 -> 120000"
            ):
                self.validate(build_sha=build_sha)
            self.assertEqual(self.requests, [("run", self.run_path)])

    def test_rejects_updating_an_existing_gitlink_at_the_note_path(self):
        with self.git_history() as (note, _, initial_sha):
            note.unlink()
            # Stage the gitlink directly, without cloning or checking out a submodule.
            self.git("update-index", "--cacheinfo", f"160000,{initial_sha},{note}")
            self.git("commit", "-qm", "Use a gitlink at the note path")
            verified_sha = self.git("rev-parse", "HEAD")
            self.set_verified_sha(verified_sha)
            self.git("update-index", "--cacheinfo", f"160000,{verified_sha},{note}")
            self.git("commit", "-qm", "Update the gitlink target")
            build_sha = self.git("rev-parse", "HEAD")
            with self.assertRaisesRegex(
                VerificationError, r"stage=history.*unreleased\.md.*M 160000 -> 160000"
            ):
                self.validate(build_sha=build_sha)
            self.assertEqual(self.requests, [("run", self.run_path)])

    def test_accepts_all_profiles_and_reads_only_the_proof_artifact(self):
        for profile in ("alpha", "preview-internal", "production", "staging-internal"):
            with self.subTest(profile=profile):
                if profile == "staging-internal":
                    self.proof = self.proof.replace("\tfalse\n", "\ttrue\n")
                self.requests.clear()
                self.validate(profile)
                self.assertEqual(self.requests, [
                    ("run", self.run_path), ("jobs", self.jobs_path),
                    ("artifacts", self.artifacts_path), ("artifact-download", self.zip_path),
                ])

    def test_accepts_the_verify_scripts_proof_only_when_all_steps_pass(self):
        script = Path("tool/verify_refactoring.sh").read_text().replace("\\\n", "")
        names = re.search(r"^verify_steps_declare (.+)$", script, re.M).group(1).split()
        with tempfile.TemporaryDirectory() as directory:
            proof_path = Path(directory) / "verify-proof.tsv"
            env = {**os.environ, "VERIFY_REUSE_PROOF": str(proof_path), "GITHUB_REPOSITORY": self.repo,
                   "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_SHA": self.sha,
                   "VERIFY_STAGING_CONTRACTS": "false"}
            incomplete = subprocess.run(
                ["bash", "-c", 'source tool/verify_steps.sh; verify_steps_declare "$@"; verify_steps_finish 0',
                 "verify-ledger", *names], env=env, capture_output=True, check=False,
            )
            self.assertNotEqual(incomplete.returncode, 0)
            self.assertFalse(proof_path.exists())
            subprocess.run(
                ["bash", "-c", """
                    set -e
                    source tool/verify_steps.sh
                    verify_steps_declare "$@"
                    for name in "$@"; do run_step "$name" true; done
                    verify_steps_finish 0
                """, "verify-ledger", *names], env=env, capture_output=True, check=True,
            )
            self.proof = proof_path.read_text()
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
            with self.subTest(field=field), patch.dict(self.run, {field: value}):
                with self.assertRaisesRegex(VerificationError, message):
                    self.validate()

    def test_rejects_a_failed_or_unfinished_run(self):
        self.run["conclusion"] = "failure"
        with self.assertRaisesRegex(VerificationError, "stage=run.*not completed successfully"):
            self.validate()
        self.run.update(status="in_progress", conclusion=None)
        with self.assertRaisesRegex(VerificationError, "stage=run.*not completed successfully"):
            self.validate()

    def test_rejects_a_failed_job_and_skipped_verification_or_publication_step(self):
        with patch.dict(self.job, {"conclusion": "failure"}):
            with self.assertRaisesRegex(VerificationError, "stage=jobs.*job .* did not complete"):
                self.validate()
        for step in self.job["steps"]:
            with self.subTest(step=step["name"]), patch.dict(step, {"conclusion": "skipped"}):
                with self.assertRaisesRegex(VerificationError, f"stage=jobs.*{step['name']}"):
                    self.validate()

    def test_rejects_expired_artifact_and_wrong_artifact_origin_or_attempt(self):
        for fields in ({"expired": True}, {"workflow_run": {"id": 456, "head_sha": self.sha}},
                       {"workflow_run": {"id": 123, "head_sha": "b" * 40}},
                       {"name": f"verify-reuse-123-1-{self.sha}"}):
            with self.subTest(fields=fields), patch.dict(self.artifact, fields):
                with self.assertRaisesRegex(VerificationError, "stage=artifacts.*expired or belongs"):
                    self.validate()
        self.assertNotIn(("artifact-download", self.zip_path), self.requests)

    def test_rejects_a_proof_from_another_attempt_or_sha(self):
        original = self.proof
        for proof in (original.replace("\t123\t2\t", "\t123\t1\t"),
                      original.replace(self.sha, "b" * 40)):
            with self.subTest(proof_header=proof.splitlines()[0]):
                self.proof = proof
                with self.assertRaisesRegex(VerificationError, "stage=proof.*does not match"):
                    self.validate()

    def test_rejects_proof_zip_with_wrong_name_extra_file_or_directory(self):
        for entries in (
            [("other-proof.tsv", self.proof)],
            [("subdir/verify-proof.tsv", self.proof)],
            [("../verify-proof.tsv", self.proof)],
            [(PROOF_FILE, self.proof), ("extra.txt", "extra")],
        ):
            with self.subTest(entries=[name for name, _ in entries]):
                self.requests.clear()
                self.zip_entries = entries
                with self.assertRaisesRegex(
                    VerificationError, "stage=proof.*Expected one small verify proof file"
                ):
                    self.validate()
                self.assertIn(("artifact-download", self.zip_path), self.requests)

    def test_rejects_a_proof_file_larger_than_the_proof_limit_after_decompression(self):
        self.zip_entries = [(PROOF_FILE, "A" * (PROOF_LIMIT + 1))]
        with self.assertRaisesRegex(
            VerificationError, "stage=proof.*Expected one small verify proof file"
        ):
            self.validate()
        # The rejection comes from the decompressed size, not the ZIP download cap.
        self.assertLessEqual(self.zip_size, ZIP_LIMIT)

    def test_rejects_invalid_artifact_size_metadata_without_downloading(self):
        for size in (0, -1, ZIP_LIMIT + 1, True, "600"):
            with self.subTest(size=size):
                self.requests.clear()
                with patch.dict(self.artifact, {"size_in_bytes": size}):
                    with self.assertRaisesRegex(
                        VerificationError, "stage=artifacts.*ID or size is invalid"
                    ):
                        self.validate()
                self.assertEqual(
                    [request for request in self.requests
                     if request[0] == "artifact-download"],
                    [],
                )

    def test_api_get_rejects_a_response_over_the_limit(self):
        limit = 64
        body = b"x" * (limit + 1)

        class Response:
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *exception):
                return False

            def read(self, size=-1):
                return body[:size]

        with patch.dict(os.environ, {"GH_TOKEN": "token"}), patch(
            "urllib.request.urlopen", return_value=Response(),
        ):
            with self.assertRaisesRegex(VerificationError, r"stage=run.*exceeds the size limit"):
                api_get("run", "safe", limit)

    def test_rejects_incomplete_ledger(self):
        original = self.proof
        self.proof = original.replace("flutter-test\tPASS\t0", "flutter-test\tNOT_RUN\t-")
        with self.assertRaisesRegex(VerificationError, "flutter-test did not pass"):
            self.validate()
        self.proof = original.replace("gradle-file-storage\tPASS\t0\n", "")
        with self.assertRaisesRegex(VerificationError, "result table is incomplete"):
            self.validate()

    def test_rejects_wrong_staging_mode(self):
        with self.assertRaisesRegex(VerificationError, "staging_contracts"):
            self.validate("staging-internal")
        self.proof = self.proof.replace("\tfalse\n", "\ttrue\n")
        for profile in ("preview-internal", "production"):
            with self.subTest(profile=profile), self.assertRaisesRegex(
                VerificationError, "staging_contracts"
            ):
                self.validate(profile)

    def test_api_errors_report_stage_http_and_class_without_secrets(self):
        marker = "private-response-data"
        for stage, error, expected in (
            ("run", urllib.error.HTTPError(marker, 403, marker, {}, None), "http=403 exception=HTTPError"),
            ("jobs", urllib.error.URLError(TimeoutError(marker)), "exception=TimeoutError"),
            ("artifact-download", urllib.error.HTTPError(marker, 404, marker, {}, None),
             "http=404 exception=HTTPError"),
        ):
            with self.subTest(stage=stage), patch.dict(os.environ, {"GH_TOKEN": marker}), patch(
                "urllib.request.urlopen", side_effect=error,
            ) as urlopen:
                with self.assertRaises(VerificationError) as raised:
                    api_get(stage, "safe", 1024)
                self.assertIn(f"stage={stage} {expected}", str(raised.exception))
                self.assertNotIn(marker, str(raised.exception))
                request = urlopen.call_args.args[0]
                self.assertEqual(request.get_header("Authorization"), f"Bearer {marker}")
                self.assertNotIn("Authorization", request.headers)


if __name__ == "__main__":
    unittest.main()
