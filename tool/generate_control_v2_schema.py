"""Deterministic asset copy used by the existing Dart codec; no behavior generator."""
import argparse
import hashlib
import json
from pathlib import Path

root = Path(__file__).resolve().parents[1]
source = root / 'contracts/campaign-control-v2/schema.json'
target = root / 'lib/community/campaign/control/control_v2_schema.g.dart'
raw = source.read_bytes()
compact = json.dumps(json.loads(raw), ensure_ascii=False, separators=(',', ':'))
assert "'''" not in compact
expected = (
    '// Generated from contracts/campaign-control-v2/schema.json. Do not edit.\n'
    '// Verify source parity in control_v2_codec_test.dart.\n'
    'const controlV2SchemaSha256 = "' + hashlib.sha256(raw).hexdigest() + '";\n'
    "const controlV2SchemaJson = r'''" + compact + "''' ;\n"
)
p = argparse.ArgumentParser()
p.add_argument('--check', action='store_true')
args = p.parse_args()
if args.check:
    assert target.read_text() == expected, 'regenerate Dart schema from the shared asset'
else:
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(expected)
print('PASS generated Dart schema parity' if args.check else 'Generated retained Dart schema')
