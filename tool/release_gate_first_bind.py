"""Release gate (CREATION-SCOPE §4, review F6 P2): the original bootstrap's first native bind must go through
`activateThenFirstBind` with the OWNER identity reader. Run before every release; exit 1 means RELEASE BLOCKED.

It fails while the preparation default is still in the product code:
- `DirectFirstBind` exists anywhere under lib/ (it must be deleted at integration), or
- `AuthControlBootstrap.firstBind` is not a required parameter (no silent default).
CI runs it in .github/workflows/verify.yml (every PR and the release's verify job) and in production.yml's
build-aab job right before the AAB build; `test/tool/release_gate_workflow_test.dart` keeps both steps in place.
`test/tool/release_gate_first_bind_test.dart` checks the gate itself on fixture trees.

Usage: python3 tool/release_gate_first_bind.py [repo_root]
"""
import re
import sys
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
problems = []
for f in sorted((ROOT / 'lib').rglob('*.dart')):
    text = f.read_text()
    if 'DirectFirstBind' in text:
        problems.append(f'{f.relative_to(ROOT)}: DirectFirstBind still present')
gateway = (ROOT / 'lib/community/auth/auth_control_bootstrap.dart').read_text()
if not re.search(r'required\s+this\.firstBind', gateway):
    problems.append('lib/community/auth/auth_control_bootstrap.dart: firstBind is not required')
if problems:
    print('RELEASE BLOCKED (CREATION-SCOPE §4 first bind not through creation activation):')
    for p in problems:
        print('  - ' + p)
    sys.exit(1)
print('PASS release gate: first bind goes through creation activation only')
