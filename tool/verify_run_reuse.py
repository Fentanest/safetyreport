#!/usr/bin/env python3
"""Validate a manual verify run before reusing it for a Play build."""

import http.client
import io
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
import zipfile
import zlib

WORKFLOW_PATH = ".github/workflows/verify.yml"
WORKFLOW_NAME = "Verify mobile contracts"
VERIFY_STEP = "Verify with pinned SDK and fixtures"
PUBLISH_STEP = "Publish verify reuse proof"
PROOF_FILE = "verify-proof.tsv"
REUSABLE_NOTES_PATH = b"docs/releases/unreleased.md"
JSON_LIMIT = 2 * 1024 * 1024
ZIP_LIMIT = 64 * 1024
PROOF_LIMIT = 8 * 1024
STEPS = (
    "pub-get", "analyze", "native-hosts", "flutter-test", "flutter-test-perf",
    "prefs-inventory", "host-scripts", "dart-host-integrations", "int14-golden",
    "gradle-app", "gradle-file-storage", "gradle-attestation", "kakao-key-gate",
)


class VerificationError(Exception):
    def __init__(self, stage, message, status=None, error_class=None):
        details = f"stage={stage}"
        if status is not None:
            details += f" http={status}"
        if error_class:
            details += f" exception={error_class}"
        super().__init__(f"{details}: {message}")


def require(condition, stage, message):
    if not condition:
        raise VerificationError(stage, message)


def api_get(stage, endpoint, limit):
    # Report only the stage, status and class. URLs, bodies and exception
    # messages can contain the token or the signed download URL.
    status = None
    try:
        api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com")
        request = urllib.request.Request(
            f"{api_url}/{endpoint}",
            headers={"Accept": "application/vnd.github+json",
                     "X-GitHub-Api-Version": "2022-11-28"},
        )
        # The ZIP endpoint redirects to signed storage. Do not forward auth.
        request.add_unredirected_header("Authorization", "Bearer " + os.environ["GH_TOKEN"])
        with urllib.request.urlopen(request, timeout=20) as response:
            status = response.status
            body = response.read(limit + 1)
    except urllib.error.HTTPError as error:
        raise VerificationError(stage, "GitHub request failed.", error.code,
                                type(error).__name__) from None
    except urllib.error.URLError as error:
        reason = error.reason
        error_class = type(reason).__name__ if isinstance(reason, BaseException) else type(error).__name__
        raise VerificationError(stage, "GitHub request failed.", status, error_class) from None
    except (OSError, http.client.HTTPException, ValueError, KeyError) as error:
        raise VerificationError(stage, "GitHub request failed.", status,
                                type(error).__name__) from None
    if len(body) > limit:
        raise VerificationError(stage, "GitHub response exceeds the size limit.", status)
    return body, status


def read_json(fetch, stage, endpoint):
    body, status = fetch(stage, endpoint, JSON_LIMIT)
    try:
        data = json.loads(body)
    except ValueError as error:
        raise VerificationError(stage, "Invalid GitHub JSON response.", status,
                                type(error).__name__) from None
    if not isinstance(data, dict):
        raise VerificationError(stage, "Expected a GitHub JSON object.", status, "TypeError")
    return data


def check_proof(fetch, endpoint, repo, sha, run_id, attempt, staging_contracts):
    body, status = fetch("artifact-download", endpoint, ZIP_LIMIT)
    try:
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            files = archive.infolist()
            require(len(files) == 1 and files[0].filename == PROOF_FILE
                    and files[0].file_size <= PROOF_LIMIT,
                    "proof", "Expected one small verify proof file.")
            lines = archive.read(files[0]).decode("utf-8").splitlines()
    except (OSError, ValueError, EOFError, RuntimeError, NotImplementedError,
            zipfile.BadZipFile, zlib.error) as error:
        raise VerificationError("proof", "Cannot read the verify proof ZIP.", status,
                                type(error).__name__) from None

    require(len(lines) == len(STEPS) + 1, "proof", "Verify step result table is incomplete.")
    header = lines[0].split("\t")
    require(header[:-1] == ["verify-reuse-v1", repo, run_id, str(attempt), sha],
            "proof", "Verify proof does not match this repository, run, attempt and SHA.")
    require(header[-1] == str(staging_contracts).lower(),
            "proof", "Verify staging_contracts does not match the build profile.")
    for name, line in zip(STEPS, lines[1:]):
        require(line.split("\t") == [name, "PASS", "0"], "proof", f"Verify step {name} did not pass.")


def check_build_tree(verified_sha, build_sha):
    if verified_sha == build_sha:
        return

    git = ["git", "--no-replace-objects"]
    try:
        ancestry = subprocess.run(
            [*git, "merge-base", "--is-ancestor", verified_sha, build_sha],
            capture_output=True, check=False,
        )
        require(ancestry.returncode != 1, "history",
                "Verify run SHA is not an ancestor of the build SHA.")
        require(ancestry.returncode == 0, "history",
                f"Verify run SHA does not match the build SHA and Git could not check ancestry "
                f"(exit {ancestry.returncode}). Check that the checkout has full history.")
        # Raw NUL-delimited records retain modes and paths without filename quoting.
        # Treat renames as deletion/addition so neither path can evade the checks.
        diff = subprocess.run(
            [*git, "diff", "--raw", "-z", "--no-renames", "--no-relative",
             "--no-ext-diff", "--ignore-submodules=none", verified_sha, build_sha, "--"],
            capture_output=True, check=False,
        )
    except OSError as error:
        raise VerificationError("history", "Cannot run Git to compare the commits.",
                                error_class=type(error).__name__) from None
    require(diff.returncode == 0, "history",
            f"Git could not compare the verify and build trees (exit {diff.returncode}).")

    fields = diff.stdout.split(b"\0")
    require(fields[-1] == b"" and len(fields) % 2 == 1, "history", "Invalid Git diff records.")
    rejected = []
    for metadata, path in zip(fields[0:-1:2], fields[1:-1:2]):
        old_mode, new_mode, _, _, status = metadata.removeprefix(b":").split()
        if path != REUSABLE_NOTES_PATH:
            rejected.append(f"{path!r} (path outside the allowlist)")
        elif status != b"M" or old_mode != new_mode or old_mode not in (b"100644", b"100755"):
            rejected.append(f"{path!r} (expected a regular file content edit, "
                            f"got {status.decode()} {old_mode.decode()} -> {new_mode.decode()})")
    require(not rejected, "history", "Changes prevent verify reuse: " + ", ".join(rejected))


def validate(repo, build_sha, run_id, reuse_run_id, profile, fetch=api_get):
    require(not reuse_run_id, "inputs", "verified_run_id and reuse_run_id cannot be used together.")
    require(re.fullmatch(r"[1-9][0-9]*", run_id), "inputs", "verified_run_id must be a numeric run ID.")
    require(profile in ("alpha", "preview-internal", "staging-internal", "production"), "inputs", "Unknown build profile.")
    require(re.fullmatch(r"[0-9a-f]{40}", build_sha), "inputs", "Invalid build SHA.")

    run_path = f"repos/{repo}/actions/runs/{run_id}"
    run = read_json(fetch, "run", run_path)
    require(run.get("id") == int(run_id)
            and (run.get("repository") or {}).get("full_name", "").casefold() == repo.casefold()
            and (run.get("head_repository") or {}).get("full_name", "").casefold() == repo.casefold(),
            "run", "Verify run must belong to this repository.")
    require(run.get("name") == WORKFLOW_NAME
            and run.get("path", "").partition("@")[0] == WORKFLOW_PATH
            and run.get("event") == "workflow_dispatch",
            "run", "Run is not a manual verify.yml execution.")
    require(run.get("status") == "completed" and run.get("conclusion") == "success",
            "run", "Verify run has not completed successfully.")
    verified_sha = run.get("head_sha")
    require(isinstance(verified_sha, str) and re.fullmatch(r"[0-9a-f]{40}", verified_sha),
            "run", "Invalid verify run SHA.")
    attempt = run.get("run_attempt")
    require(type(attempt) is int and attempt > 0, "run", "Verify run attempt is missing.")
    check_build_tree(verified_sha, build_sha)

    response = read_json(fetch, "jobs", f"{run_path}/attempts/{attempt}/jobs?per_page=100")
    jobs = response.get("jobs")
    require(isinstance(jobs, list) and len(jobs) == response.get("total_count"),
            "jobs", "Verify job list is incomplete.")
    matching = [job for job in jobs if job.get("name") == "verify"]
    require(len(matching) == 1, "jobs", "Expected one verify job in the selected attempt.")
    job = matching[0]
    require(job.get("run_id") == int(run_id) and job.get("head_sha") == verified_sha
            and job.get("status") == "completed" and job.get("conclusion") == "success",
            "jobs", "Verify job for this SHA did not complete successfully.")
    for name in (VERIFY_STEP, PUBLISH_STEP):
        steps = [step for step in job.get("steps", []) if step.get("name") == name]
        require(len(steps) == 1 and steps[0].get("status") == "completed"
                and steps[0].get("conclusion") == "success",
                "jobs", f"Required step did not complete successfully: {name}.")

    artifact_name = f"verify-reuse-{run_id}-{attempt}-{verified_sha}"
    response = read_json(fetch, "artifacts", f"{run_path}/artifacts?name={artifact_name}")
    artifacts = response.get("artifacts")
    require(response.get("total_count") == 1 and isinstance(artifacts, list) and len(artifacts) == 1,
            "artifacts", "Expected one verify proof for the selected attempt. Dispatch verify again if it expired.")
    artifact = artifacts[0]
    origin = artifact.get("workflow_run") or {}
    require(artifact.get("name") == artifact_name and artifact.get("expired") is False
            and origin.get("id") == int(run_id) and origin.get("head_sha") == verified_sha,
            "artifacts", "Verify proof is expired or belongs to a different run, attempt or SHA.")
    artifact_id = artifact.get("id")
    size = artifact.get("size_in_bytes")
    require(type(artifact_id) is int and artifact_id > 0 and type(size) is int and 0 < size <= ZIP_LIMIT,
            "artifacts", "Verify proof ID or size is invalid.")
    check_proof(fetch, f"repos/{repo}/actions/artifacts/{artifact_id}/zip",
                repo, verified_sha, run_id, attempt, profile == "staging-internal")
    return verified_sha


def main():
    try:
        build_sha = os.environ["GITHUB_SHA"]
        verified_sha = validate(os.environ["GITHUB_REPOSITORY"], build_sha,
                                os.environ["VERIFIED_RUN_ID"], os.environ.get("REUSE_RUN_ID", ""),
                                os.environ["BUILD_PROFILE"])
    except VerificationError as error:
        print(f"::error::{error}", file=sys.stderr)
        return 1
    except (KeyError, TypeError, AttributeError, ValueError) as error:
        print(f"::error::stage=metadata exception={type(error).__name__}: Invalid verify metadata.", file=sys.stderr)
        return 1
    print(f"Verify reuse accepted for verified_sha={verified_sha} build_sha={build_sha} "
          "with a matching profile and all 13 checks.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
