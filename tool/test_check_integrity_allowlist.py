"""Unit tests for tool/check_integrity_allowlist.py (Play upload gate)."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from check_integrity_allowlist import (  # noqa: E402
    AllowlistError,
    check,
    main,
    parse_allowlist,
    require_version_code,
)

SCRIPT = Path(__file__).resolve().parent / "check_integrity_allowlist.py"


class ParseAllowlist(unittest.TestCase):
    def test_comma_list(self):
        self.assertEqual(parse_allowlist("206,207,315"), [206, 207, 315])

    def test_spaces_newlines_and_trailing_comma(self):
        self.assertEqual(parse_allowlist(" 206, 207 ,\n315,\n"), [206, 207, 315])

    def test_empty_is_failure(self):
        for raw in ("", "   ", "\n", ","):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_non_numeric_is_failure(self):
        for raw in ("206,abc", "206,31x", "206,315원"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_zero_and_negative_are_failures(self):
        for raw in ("206,0", "-1,206", "0"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)


class VersionCode(unittest.TestCase):
    def test_positive_integer(self):
        self.assertEqual(require_version_code(" 316 "), 316)

    def test_invalid_values(self):
        for raw in ("", "abc", "0", "-1", "316.0"):
            with self.assertRaises(AllowlistError):
                require_version_code(raw)


class Check(unittest.TestCase):
    def test_member(self):
        allowed, unique = check(315, [206, 315, 315])
        self.assertTrue(allowed)
        self.assertEqual(unique, [206, 315])

    def test_not_member(self):
        allowed, _ = check(316, [206, 315])
        self.assertFalse(allowed)


class CommandLine(unittest.TestCase):
    def _run(self, *args, allowlist=None):
        command = [sys.executable, str(SCRIPT), *args]
        if allowlist is not None:
            command += ["--allowlist", allowlist]
        return subprocess.run(command, capture_output=True, text=True, check=False)

    def test_pass(self):
        result = self._run("--version-code", "315", allowlist="206,207,315")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PASS", result.stdout)

    def test_blocked(self):
        result = self._run("--version-code", "316", allowlist="206,207,315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("316", result.stderr)
        self.assertIn("206,207,315", result.stderr)

    def test_empty_input_blocks(self):
        result = self._run("--version-code", "315", allowlist="")
        self.assertEqual(result.returncode, 1)
        self.assertIn("비어 있습니다", result.stderr)

    def test_missing_source_blocks(self):
        result = self._run("--version-code", "315")
        self.assertEqual(result.returncode, 1)

    def test_file_source(self):
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as handle:
            handle.write("206,315\n")
            name = handle.name
        try:
            result = self._run("--version-code", "315", "--allowlist-file", name)
            self.assertEqual(result.returncode, 0, result.stderr)
        finally:
            os.unlink(name)

    def test_env_source(self):
        env = dict(os.environ, SR_ALLOWLIST="206,315")
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--version-code", "315", "--allowlist-env", "SR_ALLOWLIST"],
            capture_output=True,
            text=True,
            check=False,
            env=env,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_main_is_importable(self):
        self.assertEqual(main(["--version-code", "206", "--allowlist", "206"]), 0)


if __name__ == "__main__":
    unittest.main()
