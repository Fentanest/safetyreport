"""Unit tests for tool/check_integrity_allowlist.py (Play upload gate).

The gate must accept exactly what the 206 Edge function accepts
(`.split(',').filter(Boolean)` + string `includes`) and reject the rest, so an
allow-list a human typed with spaces or leading zeros fails here instead of
silently turning into `build_not_allowed` at runtime.
"""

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


def _server_loaded(raw: str) -> list[str]:
    """What the 206 function sees: printenv's trailing line break is not in the env value."""
    if raw.endswith("\r\n"):
        raw = raw[:-2]
    elif raw.endswith("\n"):
        raw = raw[:-1]
    return [item for item in raw.split(",") if item]


def _gate_accepts(raw: str, version_code: str) -> bool:
    try:
        allowed, _ = check(version_code, parse_allowlist(raw))
    except AllowlistError:
        return False
    return allowed


class ParseAllowlist(unittest.TestCase):
    def test_comma_list(self):
        self.assertEqual(parse_allowlist("206,207,315"), ["206", "207", "315"])

    def test_one_trailing_newline_from_printenv_is_dropped(self):
        self.assertEqual(parse_allowlist("206,315\n"), ["206", "315"])
        self.assertEqual(parse_allowlist("206,315\r\n"), ["206", "315"])

    def test_two_trailing_newlines_are_a_failure(self):
        with self.assertRaises(AllowlistError):
            parse_allowlist("206,315\n\n")
        with self.assertRaises(AllowlistError):
            parse_allowlist("206,315\r\n\r\n")

    def test_inner_newline_is_a_failure(self):
        for raw in ("206,\n315", "206\n,315", "206,315\n206"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_spaces_are_a_failure(self):
        for raw in (" 206", "206 ", "206, 315", "206 ,315", "206,\t315", "206,315 "):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_only_empty_entries_are_skipped(self):
        self.assertEqual(parse_allowlist("206,315,"), ["206", "315"])
        self.assertEqual(parse_allowlist("206,,315"), ["206", "315"])
        self.assertEqual(parse_allowlist(",206,315"), ["206", "315"])

    def test_whitespace_only_entry_is_not_empty(self):
        for raw in ("206, ,315", "   ", " , "):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_empty_is_failure(self):
        for raw in ("", "\n", "\r\n", ",", ",,"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_non_numeric_is_failure(self):
        for raw in ("206,abc", "206,31x", "206,315원", "206,+315", "206,315.0"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_leading_zero_and_zero_are_failures(self):
        for raw in ("206,0316", "0", "206,0", "206,000"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_negative_is_a_failure(self):
        for raw in ("-1,206", "206,-315"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)

    def test_non_ascii_digits_are_failures(self):
        # Full-width and Arabic-Indic digits: the server would load them as
        # strings that can never equal a Play versionCode.
        for raw in ("３１６", "٣١٦", "206,３１６", "206,٣١٦", "２０６,315"):
            with self.assertRaises(AllowlistError):
                parse_allowlist(raw)


class VersionCode(unittest.TestCase):
    def test_positive_ascii_integer(self):
        self.assertEqual(require_version_code("316"), "316")
        self.assertEqual(require_version_code("1"), "1")

    def test_invalid_values(self):
        for raw in (
            "",
            " ",
            "316\n",
            " 316 ",
            "abc",
            "0",
            "0316",
            "-1",
            "316.0",
            "３１６",
            "٣١٦",
        ):
            with self.assertRaises(AllowlistError):
                require_version_code(raw)


class Check(unittest.TestCase):
    def test_member(self):
        allowed, unique = check("315", ["206", "315", "315"])
        self.assertTrue(allowed)
        self.assertEqual(unique, ["206", "315"])

    def test_not_member(self):
        allowed, _ = check("316", ["206", "315"])
        self.assertFalse(allowed)


class ServerParity(unittest.TestCase):
    """Same inputs and results as the 206 function (index.ts:15, attestation.ts:61)."""

    def test_gate_agrees_with_server(self):
        cases = [
            "206,315",
            "206,207,315",
            "206,315,",
            "206,,315",
            ",206,315",
            "206,315\n",
            "206,315\r\n",
            "206,\n315",
            "206, 315",
            "0315",
            "206,0315",
            "206,315\n\n",
        ]
        for raw in cases:
            with self.subTest(raw=raw):
                expected = "315" in _server_loaded(raw)
                self.assertEqual(_gate_accepts(raw, "315"), expected)

    def test_rejected_where_server_would_never_match(self):
        # The server would keep these strings but no Play versionCode can equal
        # them, so the gate fails them up front with a fix hint.
        for raw in ("0315", " 315", "315 ", "３１５", "٣١٥"):
            with self.subTest(raw=raw):
                self.assertFalse(_gate_accepts(raw, "315"))

    def test_a_malformed_entry_blocks_even_if_another_entry_matches(self):
        # The server would accept 315 here, but "206 " can never match a device,
        # so the operator is told to fix the list instead of shipping it.
        self.assertIn("315", _server_loaded("206 ,315"))
        self.assertFalse(_gate_accepts("206 ,315", "315"))
        self.assertFalse(_gate_accepts("206,315, 207", "315"))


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

    def test_pass_with_one_trailing_newline(self):
        result = self._run("--version-code", "315", allowlist="206,315\n")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_blocked(self):
        result = self._run("--version-code", "316", allowlist="206,207,315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("316", result.stderr)
        self.assertIn("206,207,315", result.stderr)

    def test_space_in_list_blocks_with_fix_hint(self):
        result = self._run("--version-code", "315", allowlist="206, 315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("공백", result.stderr)
        self.assertIn("쉼표", result.stderr)

    def test_leading_zero_version_code_blocks(self):
        result = self._run("--version-code", "0315", allowlist="206,315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("앞자리 0", result.stderr)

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
