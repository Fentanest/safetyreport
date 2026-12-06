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
import sys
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


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version-code", required=True, help="이번에 Play에 올릴 versionCode")
    parser.add_argument("--allowlist", help="206에서 읽은 쉼표 구분 목록(숫자만)")
    parser.add_argument("--allowlist-file", help="목록이 담긴 파일")
    parser.add_argument("--allowlist-env", help="목록이 담긴 환경변수 이름")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        version_code = require_version_code(args.version_code)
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
