#!/usr/bin/env python3
"""Checks for the mobile V3 contract drift validator."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tool"))
import check_v3_contract_drift as drift

DEFAULT_SERVER_DIR = Path(
    os.environ.get(
        "SAFETYREPORT_V3_SERVER_DIR",
        "/home/better0101/projects/safetyreport/safetyreport-community-map/"
        "contracts/community-ingest-v3",
    )
)


class CheckV3ContractDriftTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.temporary = Path(temporary.name)
        self.contract = self.temporary / "contracts" / "community-ingest-v3"
        shutil.copytree(drift.CONTRACT_DIR, self.contract)

    def check(self, **kwargs):
        return drift.check(contract_dir=self.contract, **kwargs)

    def tamper(self, name="README.md"):
        path = self.contract / name
        path.write_bytes(path.read_bytes() + b"tampered\n")
        return path

    def rewrite_manifest(self, name):
        manifest = self.contract / drift.MANIFEST_NAME
        lines = []
        for line in manifest.read_text(encoding="utf-8").splitlines():
            digest, separator, listed = line.partition("  ")
            if listed.removeprefix("./") == name:
                digest = drift.sha256_file(self.contract / name)
            lines.append(f"{digest}  {listed}")
        manifest.write_text("\n".join(lines) + "\n", encoding="utf-8")

    def test_accepts_the_untouched_copy(self):
        self.assertEqual(self.check(), [])

    def test_rejects_a_one_byte_change_to_a_contract_file(self):
        self.tamper("README.md")
        errors = self.check()
        self.assertTrue(
            any("SHA-256 mismatch for README.md" in error for error in errors), errors
        )

    def test_rejects_a_self_consistent_manifest_that_drifted_from_the_pin(self):
        self.tamper("README.md")
        self.rewrite_manifest("README.md")
        errors = self.check()
        self.assertTrue(
            any("does not match the pinned" in error for error in errors), errors
        )

    def test_rejects_a_changed_compat_version_field(self):
        compat = self.contract / "compat.json"
        data = json.loads(compat.read_text(encoding="utf-8"))
        data["schema_id"] = "community-v3-19990101000000"
        compat.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
        errors = self.check()
        self.assertTrue(
            any("compat.json schema_id" in error for error in errors), errors
        )

    def test_rejects_an_unlisted_or_missing_file(self):
        (self.contract / "unlisted.txt").write_text("x", encoding="utf-8")
        errors = self.check()
        self.assertTrue(
            any("file not listed in MANIFEST.sha256: unlisted.txt" in error
                for error in errors), errors
        )

        (self.contract / "unlisted.txt").unlink()
        listed = drift.parse_manifest(self.contract / drift.MANIFEST_NAME)
        victim = next(iter(listed))
        (self.contract / victim).unlink()
        errors = self.check()
        self.assertTrue(
            any(f"manifest lists missing file {victim}" in error for error in errors),
            errors,
        )

    def test_rejects_a_server_copy_that_differs_by_one_byte(self):
        server = self.temporary / "server"
        shutil.copytree(self.contract, server)
        self.assertEqual(self.check(server_dir=server), [])
        (server / "README.md").write_bytes(
            (server / "README.md").read_bytes() + b"tampered\n"
        )
        errors = self.check(server_dir=server)
        self.assertTrue(
            any("server copy differs: README.md" in error for error in errors), errors
        )

    def test_cli_passes_on_the_repository_copy(self):
        result = subprocess.run(
            [sys.executable, "-B", str(ROOT / "tool/check_v3_contract_drift.py")],
            cwd=ROOT, capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    @unittest.skipUnless(
        DEFAULT_SERVER_DIR.is_dir(), "the server contract directory is not available"
    )
    def test_cli_passes_against_the_server_copy(self):
        result = subprocess.run(
            [sys.executable, "-B", str(ROOT / "tool/check_v3_contract_drift.py"),
             "--server-dir", str(DEFAULT_SERVER_DIR)],
            cwd=ROOT, capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
