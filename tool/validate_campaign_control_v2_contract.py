"""Reduced shared asset validation only. Does not execute native/common writers."""
import base64
import hashlib
import hmac
import json
from pathlib import Path
import subprocess
import sys
import jsonschema
import argparse
import copy

parser = argparse.ArgumentParser()
parser.add_argument('--require-frozen', action='store_true')
options = parser.parse_args()

root = Path(__file__).resolve().parents[1]
folder = root / 'contracts/campaign-control-v2'
schema = json.loads((folder / 'schema.json').read_text())
vectors = json.loads((folder / 'golden-transitions.json').read_text())
jsonschema.Draft202012Validator.check_schema(schema)
validator = jsonschema.Draft202012Validator(schema)
for wire in vectors['wireExamples'] + vectors.get('recoveryWireExamples', []):
    validator.validate(wire)
for sample in vectors.get('lifecycleExamples', []):
    jsonschema.Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/' + sample['definition']}).validate(sample['value'])

def validate_decisions(s, v):
    decisions = v['policyDecisions']
    assert s['x-policyDecisions'] == decisions, 'schema/golden decisions disagree'
    expected = {'legacyUnprovenEmpty': ('first_binding_exception','D228'),
                'iosRecoveryTiming': ('defer_ios','D227')}
    assert set(decisions) == set(expected)
    for name, (choice, decision) in expected.items():
        policy = decisions[name]
        assert policy['selected'] == choice and choice in policy['choices'], (name, policy['selected'])
        assert policy['status'] == 'SELECTED' and policy['decision'] == decision
    assert s['contractRevision'] == v['contractRevision'] == 'optlink-4'
    assert s['x-reviewStatus'] == 'FROZEN_SELECTED_PROFILES'
    assert v['recoveryDecision']['pendingIds'] == []

validate_decisions(schema, vectors)
def asset_digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True,
        separators=(',', ':')).encode()).hexdigest()

baseline = schema['x-compatibilityBaseline']
assert baseline['baseCommit'] == '1a92ac902148015dcbf0c17aa4a05c52576b6b8b'
assert baseline['newDefinitionNames'] == sorted(['args_recoverControl','recoveryRpc',
    'recoveryReply','recoverySequenceReply','recoveryProgram'])
assert asset_digest({k:v for k,v in schema['$defs'].items()
    if k not in baseline['newDefinitionNames']}) == baseline['oldDefinitionsSha256']
assert asset_digest(vectors['wireExamples']) == baseline['oldWireExamplesSha256']
assert asset_digest(vectors['scenarios'][:45]) == baseline['original45Sha256']
# A missing/unknown/mismatched policy must fail the actual profile validator.
for fault in ['missing','null','invalid','disagree']:
    ss, vv = copy.deepcopy(schema), copy.deepcopy(vectors)
    if fault == 'missing': vv['policyDecisions'].pop('legacyUnprovenEmpty')
    elif fault == 'null':
        ss['x-policyDecisions']['legacyUnprovenEmpty']['selected'] = None
        vv['policyDecisions']['legacyUnprovenEmpty']['selected'] = None
    elif fault == 'invalid':
        ss['x-policyDecisions']['legacyUnprovenEmpty']['selected'] = 'invented'
        vv['policyDecisions']['legacyUnprovenEmpty']['selected'] = 'invented'
    else: vv['policyDecisions']['iosRecoveryTiming']['selected'] = 'together'
    try: validate_decisions(ss, vv)
    except (AssertionError,KeyError): pass
    else: raise AssertionError(f'profile validator accepted {fault}')

def validate_steps(case, steps):
    assert steps, case['name']
    for step in steps:
        if step['action'] == 'rpc': validator.validate(step['args']['rpc'])
        if case['caseId'] >= 30:
            action = schema['x-recoveryFixtureActions' if case['caseId'] >= 46 else 'x-barrierFixtureActions'][step['action']]
            assert action['caseId'] == case['caseId']
            jsonschema.Draft202012Validator(action['args']).validate(step['args'])
            assert step['expect'], (case['name'], step['action'])
            assert 'expect' not in step['args']

for case in vectors['scenarios']:
    assert case['executor'] in ['native_only', 'dart_only', 'dart_native']
    assert case['caseId'] > 0
    base_steps = case.get('commonSteps', case['steps'])
    validate_steps(case, base_steps)
    for decision in case.get('decisionBranches', []):
        selected = vectors['policyDecisions'][decision['decisionId']]['selected']
        assert decision['selected'] == selected
        assert set(decision['variants']) == set(vectors['policyDecisions'][decision['decisionId']]['choices'])
        assert case['steps'] == case['commonSteps'] + decision['variants'][selected]['steps']
        assert decision['inactiveVariants'] == [k for k in decision['variants'] if k != selected]
        validate_steps(case, case['steps'])
    for platform in ['android', 'ios']:
        policy = case['platforms'][platform]
        assert policy.get('mode') != 'decision_pending', 'unresolved runtime profile'
        if policy.get('mode') == 'DEFERRED_IOS':
            assert platform == 'ios' and case['caseId'] in schema['x-iosDeferredRecoveryCases']
            assert policy['releaseBlocker'] and policy['requiredBeforeIosRelease']
            assert policy['selected'] == vectors['policyDecisions']['iosRecoveryTiming']['selected']
            assert policy['steps'] == []
        else: validate_steps(case, policy.get('steps', base_steps))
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
assert [c['caseId'] for c in vectors['scenarios']] == list(range(1, 61))
assert vectors['recoveryDecision']['decision'] == 'D221'
assert schema['x-iosDeferredRecoveryCases'] == [*range(46,54), *range(55,60)]
assert [c['caseId'] for c in vectors['scenarios'] if c['platforms']['ios'].get('mode') == 'DEFERRED_IOS'] == schema['x-iosDeferredRecoveryCases']
assert vectors['scenarios'][53]['platforms']['ios']['mode'] == 'runtime_deferred_surface'
assert vectors['scenarios'][59]['platforms']['ios']['mode'] == 'runtime'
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
