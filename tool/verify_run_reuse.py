#!/usr/bin/env python3
"""Validate a manual verify run before reusing it for a Play test build."""

import json
import os
import re
import subprocess
import sys

WORKFLOW_PATH = ".github/workflows/verify.yml"
WORKFLOW_NAME = "Verify mobile contracts"
VERIFY_STEP = "Verify with pinned SDK and fixtures"
LEDGER_HEADER = "== verify step results (NOT_RUN is not a pass)"
PASS = "== verify: PASS (all 13 steps ran and passed)"
MODE_PREFIX = "== verify staging_contracts: "
STEPS = (
    "pub-get", "analyze", "native-hosts", "flutter-test", "flutter-test-perf",
    "prefs-inventory", "host-scripts", "dart-host-integrations", "int14-golden",
    "gradle-app", "gradle-file-storage", "gradle-attestation", "kakao-key-gate",
)
LOG_TIMESTAMP = re.compile(r"^\d{4}-\d{2}-\d{2}T\S+Z\s+")


class VerificationError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise VerificationError(message)


def api_get(endpoint):
    # Never copy downloaded logs or API errors into the build's output.
    return subprocess.run(
        ["gh", "api", "--method", "GET", endpoint],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        encoding="utf-8", errors="replace", timeout=60,
    ).stdout


def check_log(log, staging_contracts):
    lines = [LOG_TIMESTAMP.sub("", line).strip() for line in log.splitlines()]
    modes = [line for line in lines if line.startswith(MODE_PREFIX)]
    require(modes == [MODE_PREFIX + str(staging_contracts).lower()],
            "Verify staging_contracts does not match the build profile or is missing.")
    require(lines.count(LEDGER_HEADER) == 1 and lines.count(PASS) == 1,
            "Verify log must show one ledger and the final PASS for all 13 steps.")

    start = lines.index(LEDGER_HEADER)
    end = lines.index(PASS)
    require(lines.index(modes[0]) < start and end == start + len(STEPS) + 2
            and lines[start + 1].split() == ["step", "result", "time", "exit"],
            "Verify step result table is incomplete.")
    for name, line in zip(STEPS, lines[start + 2:end]):
        require(re.fullmatch(rf"{re.escape(name)}\s+PASS\s+\d+s\s+0(?:\s+.*)?", line),
                f"Verify step {name} did not pass.")


def validate(repo, sha, run_id, reuse_run_id, profile, fetch=api_get):
    require(not reuse_run_id, "verified_run_id and reuse_run_id cannot be used together.")
    require(re.fullmatch(r"[1-9][0-9]*", run_id), "verified_run_id must be a numeric run ID.")
    require(profile in ("alpha", "preview-internal", "staging-internal"), "Unknown build profile.")

    run_path = f"repos/{repo}/actions/runs/{run_id}"
    run = json.loads(fetch(run_path))
    require(run.get("id") == int(run_id)
            and (run.get("repository") or {}).get("full_name", "").casefold() == repo.casefold()
            and (run.get("head_repository") or {}).get("full_name", "").casefold() == repo.casefold(),
            "Verify run must belong to this repository.")
    require(run.get("name") == WORKFLOW_NAME
            and run.get("path", "").partition("@")[0] == WORKFLOW_PATH
            and run.get("event") == "workflow_dispatch",
            "Run is not a manual verify.yml execution.")
    require(run.get("status") == "completed" and run.get("conclusion") == "success",
            "Verify run has not completed successfully.")
    require(run.get("head_sha") == sha, "Verify run SHA does not match the build SHA.")
    attempt = run.get("run_attempt")
    require(type(attempt) is int and attempt > 0, "Verify run attempt is missing.")

    response = json.loads(fetch(f"{run_path}/attempts/{attempt}/jobs?per_page=100"))
    jobs = response["jobs"]
    require(len(jobs) == response["total_count"], "Verify job list is incomplete.")
    matching = [job for job in jobs if job.get("name") == "verify"]
    require(len(matching) == 1, "Expected one verify job in the selected attempt.")
    job = matching[0]
    require(job.get("run_id") == int(run_id) and job.get("head_sha") == sha
            and job.get("status") == "completed" and job.get("conclusion") == "success",
            "Verify job for this SHA did not complete successfully.")
    steps = [step for step in job["steps"] if step.get("name") == VERIFY_STEP]
    require(len(steps) == 1 and steps[0].get("status") == "completed"
            and steps[0].get("conclusion") == "success",
            "The pinned-SDK verification step did not complete successfully.")
    job_id = job.get("id")
    require(type(job_id) is int and job_id > 0, "Verify job ID is missing.")
    check_log(fetch(f"repos/{repo}/actions/jobs/{job_id}/logs"), profile == "staging-internal")


def main():
    try:
        validate(os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"],
                 os.environ["VERIFIED_RUN_ID"], os.environ.get("REUSE_RUN_ID", ""),
                 os.environ["BUILD_PROFILE"])
    except VerificationError as error:
        print(f"::error::{error}", file=sys.stderr)
        return 1
    except (subprocess.SubprocessError, OSError, ValueError, KeyError, TypeError, AttributeError):
        print("::error::Could not read and validate the verify run from GitHub.", file=sys.stderr)
        return 1
    print("Verified the same commit, profile and all 13 checks.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
