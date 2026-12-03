"""Check local dependencies before starting any verification step."""

import os
from pathlib import Path
import shutil
import subprocess
import sys

CJK_FONT = Path('/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc')
FIXTURE_TAG = 'refs/tags/v2.7.5'


def main() -> int:
    errors = []
    if not CJK_FONT.is_file() or not os.access(CJK_FONT, os.R_OK):
        errors.append(f'{CJK_FONT} is required. Run sudo apt-get install -y fonts-noto-cjk.')
    if shutil.which('node') is None:
        errors.append('node is required. Install Node.js 22+ and put node on PATH.')
    tag = subprocess.run(
        ['git', 'show-ref', '--verify', '--quiet', FIXTURE_TAG],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if tag.returncode != 0:
        errors.append(f'{FIXTURE_TAG} is required. Run bash tool/verify_fixture_tags.sh.')
    for error in errors:
        print(f'Verification preflight: {error}', file=sys.stderr)
    return 1 if errors else 0


if __name__ == '__main__':
    raise SystemExit(main())
