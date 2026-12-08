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


SSH_SCRIPT = r"""#!/usr/bin/env bash
set -u
record="${SR_FAKE_SSH_RECORD:?}"
: > "$record"
for a in "$@"; do printf 'ARG %s\n' "$a" >> "$record"; done
key=''
prev=''
for a in "$@"; do
  if [ "$prev" = '-i' ]; then key="$a"; fi
  prev="$a"
done
if [ -n "$key" ]; then
  printf 'KEYMODE %s\n' "$(stat -c '%a' "$key")" >> "$record"
  printf 'KEYDIR %s\n' "$key" >> "$record"
fi
last=''
for a in "$@"; do last="$a"; done
if [ "$last" = 'ls' ]; then
  printf '%s' "${SR_FAKE_SSH_OUTPUT_LS-${SR_FAKE_SSH_OUTPUT-}}"
else
  printf '%s' "${SR_FAKE_SSH_OUTPUT-}"
fi
printf '%s' "${SR_FAKE_SSH_STDERR-}" >&2
exit "${SR_FAKE_SSH_EXIT:-0}"
"""


class SshFixture(unittest.TestCase):
    """Shared fake-ssh fixture; subclasses add the actual cases."""

    KEY = "SECRET_KEY_MATERIAL"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.record = str(Path(self.tmp.name) / "record.txt")
        self.ssh = Path(self.tmp.name) / "fake-ssh"
        self.ssh.write_text(SSH_SCRIPT, encoding="utf-8")
        self.ssh.chmod(0o755)

    def _base_env(self, **overrides):
        env = dict(os.environ)
        env.update({
            "PLAY_INTEGRITY_206_SSH_KEY": self.KEY,
            "PLAY_INTEGRITY_206_KNOWN_HOSTS": "206.example ssh-ed25519 AAAAC3Nza",
            "PLAY_INTEGRITY_206_SSH_TARGET": "ops@206.example",
            "SR_FAKE_SSH_RECORD": self.record,
            "SR_FAKE_SSH_OUTPUT": "206,315,330\n",
            "SR_FAKE_SSH_EXIT": "0",
        })
        for key, value in overrides.items():
            if value is None:
                env.pop(key, None)
            else:
                env[key] = value
        return env

    def _run(self, env, *args):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--from-ssh", "--ssh-bin", str(self.ssh), *args],
            capture_output=True, text=True, check=False, env=env,
        )

    def _values(self, marker):
        return [line.split(" ", 1)[1] for line in Path(self.record).read_text().splitlines()
                if line.startswith(marker + " ")]


class FromSsh(SshFixture):
    """forced-command SSH path: key/host handling and the same strict parser (issue 155)."""

    def test_success_reads_forced_command_and_deletes_the_key(self):
        result = self._run(self._base_env(), "--version-code", "315")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PASS", result.stdout)
        arguments = self._values("ARG")
        self.assertIn("-T", arguments, "no PTY allocation")
        self.assertIn("-n", arguments, "stdin is blocked")
        self.assertIn("BatchMode=yes", arguments)
        self.assertIn("IdentitiesOnly=yes", arguments)
        self.assertIn("StrictHostKeyChecking=yes", arguments)
        self.assertTrue(any(a.startswith("UserKnownHostsFile=") for a in arguments))
        self.assertIn("ConnectTimeout=10", arguments)
        self.assertIn("--", arguments)
        self.assertEqual(arguments[-1], "ops@206.example")
        self.assertEqual(self._values("KEYMODE"), ["600"])
        key_path = Path(self._values("KEYDIR")[0])
        self.assertFalse(key_path.exists(), "temporary private key must be deleted")
        self.assertFalse(key_path.parent.exists(), "temporary directory must be deleted")
        self.assertNotIn(self.KEY, result.stdout + result.stderr)

    def test_version_not_in_loaded_list_blocks(self):
        result = self._run(self._base_env(), "--version-code", "316")
        self.assertEqual(result.returncode, 1)
        self.assertIn("316", result.stderr)

    def test_ssh_failure_blocks_without_the_key(self):
        result = self._run(self._base_env(SR_FAKE_SSH_EXIT="255", SR_FAKE_SSH_STDERR="Host key verification failed"),
                           "--version-code", "315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("exit 255", result.stderr)
        self.assertNotIn(self.KEY, result.stdout + result.stderr)

    def test_a_key_body_in_ssh_stderr_is_redacted(self):
        key_body = "Zk9uZZLeReVIEwBODYLINE9x"
        key = f"-----BEGIN OPENSSH PRIVATE KEY-----\n{key_body}\n-----END OPENSSH PRIVATE KEY-----"
        result = self._run(
            self._base_env(
                PLAY_INTEGRITY_206_SSH_KEY=key,
                SR_FAKE_SSH_EXIT="255",
                SR_FAKE_SSH_STDERR=f"warning: {key_body}\nPermission denied (publickey).",
            ),
            "--version-code",
            "315",
        )
        self.assertEqual(result.returncode, 1)
        self.assertNotIn(key_body, result.stdout + result.stderr)
        self.assertIn("[key redacted]", result.stderr)
        self.assertIn("Permission denied", result.stderr)

    def test_empty_output_blocks(self):
        result = self._run(self._base_env(SR_FAKE_SSH_OUTPUT=""), "--version-code", "315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("비어 있습니다", result.stderr)

    def test_malformed_output_blocks(self):
        result = self._run(self._base_env(SR_FAKE_SSH_OUTPUT="315, 316\n"), "--version-code", "315")
        self.assertEqual(result.returncode, 1)

    def test_each_missing_setting_blocks(self):
        for name in ("PLAY_INTEGRITY_206_SSH_KEY", "PLAY_INTEGRITY_206_KNOWN_HOSTS",
                     "PLAY_INTEGRITY_206_SSH_TARGET"):
            with self.subTest(name=name):
                result = self._run(self._base_env(**{name: None}), "--version-code", "315")
                self.assertEqual(result.returncode, 1)
                self.assertIn(name, result.stderr)

    def test_option_injection_in_target_blocks(self):
        for target in ("-oProxyCommand=evil", "ops@206 example", "ops@206\x01"):
            with self.subTest(target=target):
                result = self._run(self._base_env(PLAY_INTEGRITY_206_SSH_TARGET=target),
                                   "--version-code", "315")
                self.assertEqual(result.returncode, 1)
                self.assertIn("올바르지 않습니다", result.stderr)

    def test_from_ssh_cannot_be_combined_with_an_inline_source(self):
        result = self._run(self._base_env(), "--version-code", "315", "--allowlist", "206,315")
        self.assertEqual(result.returncode, 1)
        self.assertIn("함께", result.stderr)


class ProbeForcedCommand(SshFixture):
    """--probe-forced-command: `ls` must not change the 206 output (issue 155 runner probe)."""

    def test_probe_passes_when_ls_is_ignored(self):
        env = self._base_env(SR_FAKE_SSH_OUTPUT="206,315,350\n")
        result = self._run(env, "--probe-forced-command")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PASS: 206 forced-command SSH probe ok", result.stdout)
        self.assertIn("count=3", result.stdout)
        self.assertIn("range=206..350", result.stdout)
        self.assertIn("ls_ignored=true", result.stdout)
        self.assertIn("contiguous=false", result.stdout)
        arguments = self._values("ARG")
        self.assertEqual(arguments[-1], "ls", "the second call must send `ls` as one argument")
        self.assertNotIn(self.KEY, result.stdout + result.stderr)

    def test_probe_reports_contiguous_range(self):
        env = self._base_env(SR_FAKE_SSH_OUTPUT="206,207,208\n")
        result = self._run(env, "--probe-forced-command")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("contiguous=true", result.stdout)

    def test_probe_fails_when_ls_runs_a_different_command(self):
        env = self._base_env(
            SR_FAKE_SSH_OUTPUT="206,315\n",
            SR_FAKE_SSH_OUTPUT_LS="README.md\nbin\n",
        )
        result = self._run(env, "--probe-forced-command")
        self.assertEqual(result.returncode, 1)
        self.assertIn("forced-command 검증 실패", result.stderr)
        self.assertNotIn("README.md", result.stdout + result.stderr)
        self.assertNotIn(self.KEY, result.stdout + result.stderr)

    def test_probe_requires_from_ssh(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--ssh-bin", str(self.ssh), "--probe-forced-command"],
            capture_output=True, text=True, check=False, env=self._base_env(),
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("--from-ssh", result.stderr)

    def test_version_code_is_still_required_without_the_probe(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--allowlist", "206"],
            capture_output=True, text=True, check=False,
        )
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
