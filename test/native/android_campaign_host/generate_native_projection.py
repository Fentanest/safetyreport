"""Copy the frozen shared definitions into Kotlin; no contract or validator behavior edits."""
import argparse
import json
from pathlib import Path
ROOT = Path(__file__).resolve().parents[3]
target = ROOT / 'packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignControlV2Input.kt'
schema = json.loads((ROOT / 'contracts/campaign-control-v2/schema.json').read_text())
source = target.read_text()
start = source.index('internal val controlV2Schemas:')
end = source.index('internal val controlV2BusinessLanes=')
lines = ['internal val controlV2Schemas:JSONObject by lazy {JSONObject().apply {']
for name, value in sorted(schema['$defs'].items()):
    raw = json.dumps(value, ensure_ascii=False, separators=(',', ':'))
    assert '"""' not in raw
    raw = raw.replace('$', "${'$'}")
    lines.append('    put(' + json.dumps(name) + ',JSONObject("""' + raw + '"""))')
lines.append('}}')
lines.append('internal const val controlV2ContractRevision = ' + json.dumps(schema['contractRevision']))
rules = json.dumps(schema['x-sourceEvidenceRules'], ensure_ascii=False, separators=(',', ':')).replace('$', "${'$'}")
lines.append('internal val controlV2SourceEvidenceRules:JSONObject by lazy {JSONObject(\"\"\"' + rules + '\"\"\")}\n')
result = source[:start] + '\n'.join(lines) + source[end:]
parser = argparse.ArgumentParser();parser.add_argument('--check', action='store_true');args = parser.parse_args()
if args.check:
    assert result == source, 'regenerate native contract projection'
else:
    target.write_text(result)
print('PASS native projection parity' if args.check else 'Generated frozen native projection')
