"""Scoped4.9 assets only; never an original-source reader or runtime PASS."""
import hashlib
import json
from pathlib import Path
root=Path(__file__).resolve().parents[1]
f=root/'contracts/campaign-control-v2'
s=json.loads((f/'schema.json').read_text())
c=json.loads((f/'intake-source-coverage.json').read_text())
v=json.loads((f/'creation-scope-fixtures.json').read_text())
a=c['creationScope49']
assert a['revision']==v['revision']=='optlink-4.9'
assert a['decision']=='D241'
assert a['ownerAudit']['commit']=='14f1ff50e4eac4b60182518d7433e685493e916d'
assert hashlib.sha256((f/a['document']).read_bytes()).hexdigest()==a['documentSha256']
assert s['x-sourceEvidenceRules']['coverage']['catalogSha256']==hashlib.sha256((f/'intake-source-coverage.json').read_bytes()).hexdigest()
assert a['publication']['readFormats']==[1,2] and a['publication']['writeFormat']==2
assert a['creationRecord']['storageFormatVersion']==1 and a['creationRecord']['sqlNewReceiptVersion']==2
assert a['creationRecord']['phases']==['PREPARED','SQL_PREPARED','PUBLISHED','ACTIVATING','ACTIVATED']
assert a['remainingGates']  # physical namespace/wiring not falsely claimed implemented
assert len(c['sources'])==68 and len(s['x-sourceEvidenceRules']['readKeys'])==14
assert len(json.loads((f/'golden-transitions.json').read_text())['scenarios'])==60
assert [r['id'] for r in v['cases']]==[f'CS{i:02}' for i in range(1,14)]
assert {r['executor'] for r in v['cases']}=={'dart_native','native_only'}
assert all(r['steps'] and r['expect'] and r['android']=='ACTUAL_REQUIRED_NOT_RUN' for r in v['cases'])
assert len(v['killsMutations'])==10
# Fixed required values must not silently weaken as the assets are handed off.
assert v['cases'][3]['expect']['freshApprovalCount']==0
assert v['cases'][6]['expect']['normalGrantBeforeBothActivatedCount']==0
assert v['cases'][9]['expect']['unfixedPathApprovedD228Count']==0
assert v['cases'][11]['expect']['callMutatingIdOrCheckedReadCount']==0
assert v['cases'][12]['expect']['externalProvenanceImportCount']==0
print('PASS optlink-4.9 creation-scope assets:13 vertical specifications;actual runtime NOT_RUN')
