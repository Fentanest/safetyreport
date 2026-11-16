#!/usr/bin/env python3
"""Internal-track upload policies, one JSON file per profile (the single definition of each).

  python3 tool/staging_internal_policy.py --check-ref "$GITHUB_REF"   # exit 1 with a plain error unless allowed
  python3 tool/staging_internal_policy.py --version-name              # print the staging versionName
  python3 tool/staging_internal_policy.py --profile preview-internal --check-ref "$GITHUB_REF"   # D291 preview

Without --profile the staging-internal policy (tool/staging_internal_policy.json) is read, as before.
"""
import argparse
import json
import sys
from pathlib import Path

POLICIES = {
    'staging-internal': Path(__file__).with_name('staging_internal_policy.json'),
    'preview-internal': Path(__file__).with_name('preview_internal_policy.json'),
}
POLICY = POLICIES['staging-internal']


def load(profile='staging-internal'):
    return json.loads(POLICIES[profile].read_text())


def upload_branches(profile='staging-internal'):
    return list(load(profile)['uploadBranches'])


def version_name(profile='staging-internal'):
    return load(profile)['versionName']


def ref_allowed(ref, profile='staging-internal'):
    return ref in {'refs/heads/' + b for b in upload_branches(profile)}


def main(argv=None):
    p = argparse.ArgumentParser()
    p.add_argument('--profile', choices=sorted(POLICIES), default='staging-internal')
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument('--check-ref')
    g.add_argument('--version-name', action='store_true')
    args = p.parse_args(argv)
    if args.version_name:
        print(version_name(args.profile))
        return 0
    if ref_allowed(args.check_ref, args.profile):
        print(f'{args.profile} upload allowed from {args.check_ref}')
        return 0
    allowed = ', '.join(upload_branches(args.profile))
    print(f'::error::{args.profile} 빌드는 허용된 브랜치({allowed})에서만 Play 내부 트랙에 올립니다. '
          f'이 실행의 브랜치는 {args.check_ref}이라 올리지 않고 멈춥니다(tool/{POLICIES[args.profile].name}).')
    return 1


if __name__ == '__main__':
    sys.exit(main())
