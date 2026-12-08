#!/usr/bin/env python3
"""Checks for the pinned actionlint runner."""

from contextlib import redirect_stderr, redirect_stdout
import hashlib
import io
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tool"))
import run_actionlint


def _fixture_archive():
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as bundle:
        payload = b"#!/bin/sh\nexit 0\n"
        info = tarfile.TarInfo("actionlint")
        info.size = len(payload)
        info.mode = 0o755
        bundle.addfile(info, io.BytesIO(payload))
    return buffer.getvalue()


class RunActionlintTest(unittest.TestCase):
    def test_version_only_needs_no_download(self):
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            self.assertEqual(run_actionlint.main(["--version"]), 0)
        self.assertIn("actionlint 1.7.12", stdout.getvalue())

    def test_checksum_mismatch_is_rejected_and_the_bad_file_is_removed(self):
        config = run_actionlint.load_config()
        downloaded = []

        def fetch(url, destination):
            downloaded.append(url)
            Path(destination).write_bytes(b"not the pinned actionlint archive")

        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaisesRegex(
                run_actionlint.ActionlintError, "checksum mismatch"
            ):
                run_actionlint.install(
                    config, "linux_amd64", cache_root=directory, fetch=fetch
                )
            self.assertEqual(
                downloaded, [run_actionlint.release_url(config, "linux_amd64")]
            )
            cache = Path(directory) / config["version"] / "linux_amd64"
            self.assertEqual(list(cache.iterdir()), [])

    def test_a_corrupt_cached_archive_is_replaced_after_verification(self):
        config = run_actionlint.load_config()
        archive_bytes = _fixture_archive()
        fixture_config = {
            **config,
            "checksums": {
                **config["checksums"],
                "linux_amd64": hashlib.sha256(archive_bytes).hexdigest(),
            },
        }
        fetched = []

        def fetch(url, destination):
            fetched.append(url)
            Path(destination).write_bytes(archive_bytes)

        with tempfile.TemporaryDirectory() as directory:
            cache = Path(directory) / config["version"] / "linux_amd64"
            cache.mkdir(parents=True)
            archive = cache / run_actionlint.archive_name(config, "linux_amd64")
            archive.write_bytes(b"corrupt")
            binary = run_actionlint.install(
                fixture_config, "linux_amd64", cache_root=directory, fetch=fetch
            )
            self.assertEqual(len(fetched), 1)
            self.assertTrue(binary.is_file())
            self.assertEqual(
                run_actionlint.sha256_file(archive),
                fixture_config["checksums"]["linux_amd64"],
            )

            # A verified cache entry is reused without another download.
            run_actionlint.install(
                fixture_config, "linux_amd64", cache_root=directory, fetch=fetch
            )
            self.assertEqual(len(fetched), 1)

    def test_pinned_actionlint_passes_all_repository_workflows(self):
        stdout = io.StringIO()
        stderr = io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            result = run_actionlint.main([])
        self.assertEqual(result, 0, f"{stdout.getvalue()}{stderr.getvalue()}")

    def test_pinned_actionlint_passes_the_verify_workflow(self):
        with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            result = run_actionlint.main([".github/workflows/verify.yml"])
        self.assertEqual(result, 0)

    def test_a_broken_workflow_copy_fails_with_a_nonzero_exit(self):
        broken = """name: broken
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo ${{ github.not_a_real_context }}
"""
        # TemporaryDirectory deletes the temporary workflow copy immediately.
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "broken.yml"
            path.write_text(broken, encoding="utf-8")
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                result = run_actionlint.main([str(path)])
            self.assertNotEqual(result, 0)


if __name__ == "__main__":
    unittest.main()
