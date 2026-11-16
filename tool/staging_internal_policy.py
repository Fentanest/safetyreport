#!/usr/bin/env python3
"""Staging-internal upload policy (tool/staging_internal_policy.json), the single definition.

  python3 tool/staging_internal_policy.py --check-ref "$GITHUB_REF"   # exit 1 with a plain error unless allowed
  python3 tool/staging_internal_policy.py --version-name              # print the staging versionName
"""
import argparse
import json
import sys
from pathlib import Path

POLICY = Path(__file__).with_name('staging_internal_policy.json')


def load():
    return json.loads(POLICY.read_text())


def upload_branches():
    return list(load()['uploadBranches'])


def version_name():
    return load()['versionName']


def ref_allowed(ref):
    return ref in {'refs/heads/' + b for b in upload_branches()}


def main(argv=None):
    p = argparse.ArgumentParser()
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument('--check-ref')
    g.add_argument('--version-name', action='store_true')
    args = p.parse_args(argv)
    if args.version_name:
        print(version_name())
        return 0
    if ref_allowed(args.check_ref):
        print(f'staging-internal upload allowed from {args.check_ref}')
        return 0
    allowed = ', '.join(upload_branches())
    print(f'::error::staging-internal 빌드는 허용된 브랜치({allowed})에서만 Play 내부 트랙에 올립니다. '
          f'이 실행의 브랜치는 {args.check_ref}이라 올리지 않고 멈춥니다(tool/staging_internal_policy.json).')
    return 1


if __name__ == '__main__':
    sys.exit(main())
