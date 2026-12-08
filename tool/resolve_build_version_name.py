#!/usr/bin/env python3
"""Resolve the Android versionName used for one manual test build (one definition, offline-testable).

  python3 tool/resolve_build_version_name.py --profile alpha                 # VERSION name (+ trailing +N ignored)
  python3 tool/resolve_build_version_name.py --profile alpha --candidate-version-name 2.7.22
  python3 tool/resolve_build_version_name.py --profile staging-internal      # tool/staging_internal_policy.json

Rules (issue 86):
  * alpha: an explicit candidate wins, but only as a strict `major.minor.patch` SemVer.  Without a
    candidate the VERSION file name is used, which keeps `alpha` and `alpha_to_internal` on the same
    build name.  `2.7.22+330`, `v2.7.22` and `2.7` are rejected instead of silently shipping the
    previous release name.
  * staging-internal / preview-internal: the versionName belongs to the policy file.  Passing a
    candidate is a hard error so a dispatch cannot overwrite the protected policy name.
"""
import argparse
import re
import sys
from pathlib import Path

import staging_internal_policy as policy

PROFILES = ('alpha', 'staging-internal', 'preview-internal')
INTERNAL_PROFILES = ('staging-internal', 'preview-internal')
_SEMVER = re.compile(r'[0-9]+\.[0-9]+\.[0-9]+')


class VersionNameError(ValueError):
    """The requested versionName is not valid for the selected profile."""


def version_file_name(path):
    try:
        raw = Path(path).read_text(encoding='utf-8')
    except OSError as error:
        raise VersionNameError(f'VERSION 파일을 읽지 못했습니다: {error}') from error
    name = raw.split('+', 1)[0].strip()
    if not name:
        raise VersionNameError(f'{path} 에서 버전 이름을 읽을 수 없습니다.')
    return name


def resolve(profile, version_file='VERSION', candidate='', profile_version_name=None):
    candidate = (candidate or '').strip()
    if profile == 'alpha':
        if not candidate:
            return version_file_name(version_file)
        if not _SEMVER.fullmatch(candidate):
            raise VersionNameError(
                f'alpha 후보 버전 이름은 major.minor.patch 형식이어야 합니다(예: 2.7.22): {candidate!r}'
            )
        return candidate
    if profile in INTERNAL_PROFILES:
        if candidate:
            raise VersionNameError(
                f'{profile} 빌드는 {profile} 정책 파일의 버전 이름을 써야 하므로 version_name 을 지정할 수 없습니다.'
            )
        if profile_version_name is None:
            profile_version_name = policy.version_name(profile)
        return profile_version_name
    raise VersionNameError(f'알 수 없는 profile: {profile!r}')


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile', choices=PROFILES, required=True)
    parser.add_argument('--version-file', default='VERSION')
    parser.add_argument('--candidate-version-name', default='')
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        print(resolve(args.profile, args.version_file, args.candidate_version_name))
    except VersionNameError as error:
        print(f'::error::{error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
