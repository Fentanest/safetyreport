"""Play upload gate: the versionCode about to be uploaded must be in the allow
list that the 206 Edge function has actually loaded.

The source of truth is the environment of the running `supabase-edge-functions`
container, not `.env.functions`: editing the file without recreating the
container leaves the old list loaded (the 2026-12 incident).  The release
operator reads it with

    docker exec supabase-edge-functions printenv PLAY_INTEGRITY_VERSION_CODES

and passes the output to this script.  An empty or malformed list is a
failure, never a pass: a missing input must block the upload.

The 206 function reads the same variable as
`Deno.env.get(...).split(',').filter(Boolean)` and compares the Play-reported
versionCode as a plain string (`versionCodes.includes(app.versionCode)`), so
this gate accepts exactly what the server accepts:

  * one trailing line break that `printenv` adds is dropped; any other
    whitespace (leading/trailing spaces, inner line breaks) is not,
  * only `,` separates entries and only truly empty entries are skipped,
  * every entry and the versionCode must match `^[1-9][0-9]*$` (ASCII, no
    leading zero).

A value like `315, 316`, `0316`, `３１６` or `206,\\n315` would otherwise pass a
lenient gate and then be rejected at runtime as `build_not_allowed`.

Exit 0: the versionCode is allowed.  Exit 1: blocked (with the reason).
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Iterable

# `[0-9]` is ASCII-only in Python (unlike `\d`), and fullmatch rejects a
# trailing newline that `$` would tolerate.
_CODE_PATTERN = re.compile(r"[1-9][0-9]*")

_FIX_HINT = (
    "206 PLAY_INTEGRITY_VERSION_CODES에서 공백·줄바꿈·앞자리 0·전각(유니코드) 숫자를 "
    "빼고 1 이상의 숫자만 쉼표로 이어 쓰세요. 예: 206,315"
)


class AllowlistError(ValueError):
    """The allow list or the versionCode is missing or malformed."""


def _strip_one_trailing_newline(raw: str) -> str:
    """Drop exactly one line break that `printenv` adds at the very end."""
    if raw.endswith("\r\n"):
        return raw[:-2]
    if raw.endswith("\n"):
        return raw[:-1]
    return raw


def parse_allowlist(raw: str) -> list[str]:
    """Parse the list the Edge function loaded, using the server's own rules."""
    if raw is None:
        raise AllowlistError(
            "206 로드 허용 목록 값이 없습니다. "
            "printenv PLAY_INTEGRITY_VERSION_CODES 출력을 넣으세요."
        )
    text = _strip_one_trailing_newline(raw)
    if text == "":
        raise AllowlistError(
            "206 로드 허용 목록이 비어 있습니다. "
            "printenv PLAY_INTEGRITY_VERSION_CODES 출력을 넣으세요."
        )
    codes: list[str] = []
    for position, item in enumerate(text.split(","), start=1):
        # The server drops only truly empty entries; whitespace-only entries
        # stay in the list and would never match a versionCode.
        if item == "":
            continue
        if not _CODE_PATTERN.fullmatch(item):
            raise AllowlistError(
                f"206 로드 허용 목록의 {position}번째 값 {item!r}이(가) 올바르지 않습니다. "
                f"{_FIX_HINT}"
            )
        codes.append(item)
    if not codes:
        raise AllowlistError(
            "206 로드 허용 목록에 versionCode가 하나도 없습니다. "
            "쉼표로 이어 1 이상의 숫자를 하나 이상 넣으세요."
        )
    return codes


def require_version_code(raw: str) -> str:
    text = "" if raw is None else raw
    if not _CODE_PATTERN.fullmatch(text):
        raise AllowlistError(
            f"versionCode {raw!r}이(가) 올바르지 않습니다. "
            "공백·줄바꿈·앞자리 0·전각(유니코드) 숫자 없이 1 이상의 숫자만 넣으세요. "
            "예: 316"
        )
    return text


def check(version_code: str, allowlist: Iterable[str]) -> tuple[bool, list[str]]:
    """Return (allowed, sorted-unique list) without hiding duplicate entries."""
    codes = list(allowlist)
    return version_code in codes, sorted(set(codes), key=int)


def _read_source(args: argparse.Namespace) -> str:
    selected = [
        name
        for name, value in (
            ("--allowlist", args.allowlist),
            ("--allowlist-file", args.allowlist_file),
            ("--allowlist-env", args.allowlist_env),
        )
        if value is not None
    ]
    if len(selected) != 1:
        raise AllowlistError("허용 목록 원천을 하나만 지정해야 합니다(--allowlist/--allowlist-file/--allowlist-env).")
    if args.allowlist is not None:
        return args.allowlist
    if args.allowlist_file is not None:
        try:
            with open(args.allowlist_file, encoding="utf-8") as handle:
                return handle.read()
        except OSError as error:
            raise AllowlistError(f"허용 목록 파일을 읽지 못했습니다: {error}") from error
    value = os.environ.get(args.allowlist_env)
    if value is None:
        raise AllowlistError(f"환경변수 {args.allowlist_env} 가 비어 있습니다.")
    return value


SSH_KEY_ENV = "PLAY_INTEGRITY_206_SSH_KEY"
SSH_KNOWN_HOSTS_ENV = "PLAY_INTEGRITY_206_KNOWN_HOSTS"
SSH_TARGET_ENV = "PLAY_INTEGRITY_206_SSH_TARGET"


def _required_env(name: str) -> str:
    value = os.environ.get(name, "")
    if not value.strip():
        raise AllowlistError(f"{name} 값이 없습니다. 206 SSH 접속 설정을 확인하세요.")
    return value


def _safe_target(target: str) -> str:
    if not target or target.startswith("-") or any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in target):
        raise AllowlistError("206 SSH 대상 값이 올바르지 않습니다(옵션 주입·공백·제어문자 금지).")
    return target


def _summarize_ssh_error(text: str, secret_key: str = "") -> str:
    line = " ".join(text.split())
    if secret_key:
        fragments = {secret_key.strip(), *(part.strip() for part in secret_key.splitlines())}
        for fragment in sorted((f for f in fragments if len(f) >= 8), key=len, reverse=True):
            line = line.replace(fragment, "[key redacted]")
    return line[:200] if line else "(메시지 없음)"


def read_allowlist_from_ssh(
    ssh_bin: str = "ssh", timeout: int = 10, remote_command: str | None = None
) -> str:
    """Read `printenv PLAY_INTEGRITY_VERSION_CODES` over a forced-command SSH connection.

    When `remote_command` is given it is appended as one more argument after the target.  The 206
    account uses a `command=` forced command, so the extra argument must not change the output; a
    differing output means the forced command is not in force (issue 155 probe).

    The private key and known_hosts live only in a 0700 temporary directory (files 0600) and are
    deleted before this function returns, on success and failure alike.  The key, the Authorization
    value and the raw connection settings are never printed.
    """
    key = _required_env(SSH_KEY_ENV)
    known_hosts = _required_env(SSH_KNOWN_HOSTS_ENV)
    target = _safe_target(_required_env(SSH_TARGET_ENV))
    if timeout < 1:
        raise AllowlistError("--ssh-timeout 은 1 이상이어야 합니다.")
    with tempfile.TemporaryDirectory() as directory:
        os.chmod(directory, 0o700)
        key_path = os.path.join(directory, "id_ed25519")
        with open(key_path, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(key.rstrip("\r\n") + "\n")
        os.chmod(key_path, 0o600)
        known_hosts_path = os.path.join(directory, "known_hosts")
        with open(known_hosts_path, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(known_hosts if known_hosts.endswith("\n") else known_hosts + "\n")
        os.chmod(known_hosts_path, 0o600)
        command = [
            ssh_bin,
            "-T",
            "-n",
            "-i", key_path,
            "-o", "BatchMode=yes",
            "-o", "IdentitiesOnly=yes",
            "-o", f"ConnectTimeout={timeout}",
            "-o", "StrictHostKeyChecking=yes",
            "-o", f"UserKnownHostsFile={known_hosts_path}",
            "--", target,
        ]
        if remote_command is not None:
            command.append(remote_command)
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=timeout + 5, check=False,
                stdin=subprocess.DEVNULL,
            )
        except subprocess.TimeoutExpired as error:
            raise AllowlistError(
                f"206 SSH가 {timeout + 5}초 안에 끝나지 않았습니다(키 내용은 출력하지 않습니다)."
            ) from error
        except OSError as error:
            raise AllowlistError(f"206 SSH를 실행하지 못했습니다: {type(error).__name__}") from error
        if result.returncode != 0:
            raise AllowlistError(
                f"206 SSH가 실패했습니다(exit {result.returncode}): {_summarize_ssh_error(result.stderr, key)}"
            )
        output = result.stdout
    if not output.strip():
        raise AllowlistError("206 SSH 출력이 비어 있습니다(printenv 결과 없음).")
    return output


def _probe_forced_command(args: argparse.Namespace) -> str:
    """Read the allow list twice and prove the 206 forced command ignores extra arguments.

    The plain call must match the call with `ls` byte for byte; anything else means the account can
    run arbitrary commands (the forced command is not in force), so the probe fails.
    """
    primary = read_allowlist_from_ssh(args.ssh_bin, args.ssh_timeout)
    codes = parse_allowlist(primary)
    unique = sorted(set(codes), key=int)
    probed = read_allowlist_from_ssh(args.ssh_bin, args.ssh_timeout, remote_command="ls")
    if probed != primary:
        raise AllowlistError(
            "206 SSH forced-command 검증 실패: 'ls' 명령이 forced-command와 다른 출력을 반환했습니다. "
            f"(기본 출력 {len(primary)}바이트, 'ls' 출력 {len(probed)}바이트 — 원문은 출력하지 않습니다.)"
        )
    parse_allowlist(probed)
    numbers = [int(code) for code in unique]
    contiguous = numbers == list(range(numbers[0], numbers[-1] + 1))
    return (
        "PASS: 206 forced-command SSH probe ok "
        f"(count={len(unique)}, range={numbers[0]}..{numbers[-1]}, ls_ignored=true, "
        f"contiguous={'true' if contiguous else 'false'})"
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version-code", help="이번에 Play에 올릴 versionCode")
    parser.add_argument("--allowlist", help="206에서 읽은 쉼표 구분 목록(숫자만)")
    parser.add_argument("--allowlist-file", help="목록이 담긴 파일")
    parser.add_argument("--allowlist-env", help="목록이 담긴 환경변수 이름")
    parser.add_argument("--from-ssh", action="store_true",
                        help="206에 forced-command SSH로 접속해 printenv PLAY_INTEGRITY_VERSION_CODES 를 읽는다")
    parser.add_argument("--probe-forced-command", action="store_true",
                        help="--from-ssh 와 함께만: 'ls' 인자를 붙여도 출력이 같아야 통과한다(forced-command 확인)")
    parser.add_argument("--ssh-bin", default="ssh", help="SSH 실행 파일(기본 ssh)")
    parser.add_argument("--ssh-timeout", type=int, default=10, help="SSH ConnectTimeout 초(기본 10)")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        if args.probe_forced_command:
            if not args.from_ssh:
                raise AllowlistError("--probe-forced-command 는 --from-ssh 와 함께만 쓸 수 있습니다.")
            if any(value is not None for value in (args.allowlist, args.allowlist_file, args.allowlist_env)):
                raise AllowlistError(
                    "--probe-forced-command(--from-ssh 포함) 와 --allowlist/--allowlist-file/--allowlist-env 는 함께 쓸 수 없습니다."
                )
            print(_probe_forced_command(args))
            return 0
        version_code = require_version_code(args.version_code)
        if args.from_ssh:
            if any(value is not None for value in (args.allowlist, args.allowlist_file, args.allowlist_env)):
                raise AllowlistError(
                    "--from-ssh 와 --allowlist/--allowlist-file/--allowlist-env 는 함께 쓸 수 없습니다."
                )
            raw = read_allowlist_from_ssh(args.ssh_bin, args.ssh_timeout)
        else:
            raw = _read_source(args)
        codes = parse_allowlist(raw)
    except AllowlistError as error:
        print(f"Play 업로드 중단: {error}", file=sys.stderr)
        return 1

    allowed, unique = check(version_code, codes)
    if not allowed:
        shown = ",".join(unique)
        print(
            "Play 업로드 중단: versionCode "
            f"{version_code}이 206에 로드된 허용 목록에 없습니다.\n"
            f"  로드된 목록: {shown}\n"
            "  사용자 승인 뒤 206 PLAY_INTEGRITY_VERSION_CODES에 추가하고 Edge 함수를 "
            "다시 올린 뒤 재실행하세요.",
            file=sys.stderr,
        )
        return 1

    print(f"PASS: versionCode {version_code}이 206 로드 목록({len(unique)}개)에 있습니다.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
