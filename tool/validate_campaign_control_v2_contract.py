"""Reduced shared asset validation only. Does not execute native/common writers."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import subprocess
import sys
import jsonschema

root = Path(__file__).resolve().parents[1]
folder = root / 'contracts/campaign-control-v2'
schema = json.loads((folder / 'schema.json').read_text())
vectors = json.loads((folder / 'golden-transitions.json').read_text())
jsonschema.Draft202012Validator.check_schema(schema)
validator = jsonschema.Draft202012Validator(schema)
for wire in vectors['wireExamples']:
    validator.validate(wire)
for sample in vectors.get('lifecycleExamples', []):
    jsonschema.Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/' + sample['definition']}).validate(sample['value'])
for case in vectors['scenarios']:
    assert case['executor'] in ['native_only', 'dart_only', 'dart_native']
    assert case['caseId'] > 0
    for platform in ['android', 'ios']:
        policy = case['platforms'][platform]
        steps = policy.get('steps', case['steps'])
        assert steps, (case['name'], platform)
        for step in steps:
            if step['action'] == 'rpc': validator.validate(step['args']['rpc'])
            if case['caseId'] >= 30:
                action = schema['x-barrierFixtureActions'][step['action']]
                assert action['caseId'] == case['caseId']
                jsonschema.Draft202012Validator(action['args']).validate(step['args'])
                assert step['expect'], (case['name'], step['action'])
                assert 'expect' not in step['args']
key = bytes.fromhex(vectors['syntheticHmacKeyHex'])
for case in vectors['codec']:
    value = case.get('core', case.get('value'))
    raw = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode()
    assert raw.decode() == case['canonical'], case['name']
    if 'hmacSha256' in case:
        mac = hmac.new(key, raw, hashlib.sha256).hexdigest()
        assert mac == case['hmacSha256']
        assert case['ticket'] == 'ct2.' + base64.urlsafe_b64encode(raw).decode().rstrip('=') + '.' + mac
    if 'sha256' in case: assert hashlib.sha256(raw).hexdigest() == case['sha256']
assert len(schema['x-businessMethods']) == 24
assert len(schema['$defs']['rpc']['oneOf']) == 11
assert len({c['caseId'] for c in vectors['scenarios']}) == len(vectors['scenarios'])
assert len({c['name'] for c in vectors['scenarios']}) == len(vectors['scenarios'])
assert [c['caseId'] for c in vectors['scenarios']] == list(range(1, 46))
assert schema['contractRevision'] == vectors['contractRevision'] == 'optlink-3'
assert vectors['decisionPending']['automaticControlOnlyColdReconstruction']['status'] == 'USER_DECISION_PENDING_NOT_IMPLEMENTED'
assert schema['x-barrierLifecycle']['legacyMissingOrigin'] == 'unknown'
mutations = {m for c in vectors['scenarios'] for m in c.get('killsMutations', [])}
assert mutations == {'remove_internal_collect', 'remove_normal_confirmed_condition',
    'restore_Fenced_early_return', 'force_reset_Ready', 'classify_internal_by_ownerId',
    'auto_create_existing_UUID', 'allow_normal_before_recovery'}
# Internal origin/confirmation is not a new public proof field. Public replies
# still do not hand an orphan barrier to an arbitrary Dart owner.
for definition in ['payload_acquireStop', 'payload_dbResetObserved', 'result_dbResetObserved']:
    fragment = {'$defs': schema['$defs'], '$ref': '#/$defs/' + definition}
    v = jsonschema.Draft202012Validator(fragment)
    fields = {'payload_acquireStop': {'ownerId': 'db_reset_observed', 'ttlMs': 1000},
        'payload_dbResetObserved': {'handle': vectors['ids']['child'], 'observedDbUuid': None},
        'result_dbResetObserved': {'code': 'Stopped', 'grant': False, 'replayed': False}}[definition]
    v.validate(fields)
    for field, value in [('origin','native_db_reset'), ('actualReleaseConfirmed',True)]:
        assert not v.is_valid({**fields, field: value}), (definition, field)
assert 'barrierId' not in schema['$defs']['result_dbResetObserved']['properties']
# Retired commands and proof/lifecycle endpoints fail the actual strict schema.
example = vectors['wireExamples'][0]
for name in schema['x-retiredBusinessMethods']:
    invalid = json.loads(json.dumps(example))
    invalid['args']['command']['businessMethod'] = name
    assert not validator.is_valid(invalid), name
for name in ['closeRoot','decideBusinessBody','sealResourceScope','resourceSnapshot','unitRetry']:
    assert not validator.is_valid({'method': name, 'args': {'protocol': 2}}), name
assert 'outcomeRequired' not in schema['$defs']['payload_reserveUnit']['properties']
assert not any(p.exists() for p in [folder / 'resource-observation-port.json', folder / 'resource_observation_port.h'])
subprocess.run([sys.executable, str(root / 'tool/generate_control_v2_schema.py'), '--check'], check=True)
print(f"PASS reduced schema/codec/assets: {len(vectors['scenarios'])} normative cases; runtime NOT_RUN")
