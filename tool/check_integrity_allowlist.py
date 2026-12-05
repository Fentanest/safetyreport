"""Play upload gate: the versionCode about to be uploaded must be in the allow
list that the 206 Edge function has actually loaded.

The source of truth is the environment of the running `supabase-edge-functions`
container, not `.env.functions`: editing the file without recreating the
container leaves the old list loaded (the 2026-12 incident).  The release
operator reads it with

    docker exec supabase-edge-functions printenv PLAY_INTEGRITY_VERSION_CODES

and passes the output to this script.  An empty or malformed list is a
failure, never a pass: a missing input must block the upload.

Exit 0: the versionCode is allowed.  Exit 1: blocked (with the reason).
"""

from __future__ import annotations

import argparse
import os
import sys
from collections.abc import Iterable


class AllowlistError(ValueError):
    """The allow list or the versionCode is missing or malformed."""


def parse_allowlist(raw: str) -> list[int]:
    """Parse the comma/whitespace separated list loaded by the Edge function."""
    if raw is None or not raw.strip():
        raise AllowlistError("허용 목록이 비어 있습니다(206 로드 값을 입력해야 합니다).")
    codes: list[int] = []
    for item in raw.replace("\n", ",").split(","):
        item = item.strip()
        if not item:
            continue
        if not item.isdigit():
            raise AllowlistError(f"허용 목록에 숫자가 아닌 값이 있습니다: {item!r}")
        code = int(item)
        if code <= 0:
            raise AllowlistError(f"허용 목록의 versionCode는 양수여야 합니다: {item!r}")
        codes.append(code)
    if not codes:
        raise AllowlistError("허용 목록에 versionCode가 하나도 없습니다.")
    return codes


def require_version_code(raw: str) -> int:
    text = (raw or "").strip()
    if not text.isdigit():
        raise AllowlistError(f"versionCode가 양의 정수가 아닙니다: {raw!r}")
    code = int(text)
    if code <= 0:
        raise AllowlistError(f"versionCode는 양수여야 합니다: {raw!r}")
    return code


def check(version_code: int, allowlist: Iterable[int]) -> tuple[bool, list[int]]:
    """Return (allowed, sorted-unique list) without hiding duplicate entries."""
    codes = list(allowlist)
    return version_code in codes, sorted(set(codes))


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
    parser.add_argument("--allowlist", help="206에서 읽은 쉼표 구분 목록")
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
        shown = ",".join(str(code) for code in unique)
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
