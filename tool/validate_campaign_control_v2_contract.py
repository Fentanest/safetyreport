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
import re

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
    assert s['contractRevision'] == v['contractRevision'] == 'optlink-4.1'
    assert s['x-reviewStatus'] == 'FROZEN_ASTRA_QA_CORRECTION'
    assert v['recoveryDecision']['pendingIds'] == []

validate_decisions(schema, vectors)
def asset_digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True,
        separators=(',', ':')).encode()).hexdigest()

baseline = schema['x-compatibilityBaseline']
assert baseline['baseCommit'] == '1a92ac902148015dcbf0c17aa4a05c52576b6b8b'
assert baseline['newDefinitionNames'] == sorted(['args_recoverControl','recoveryRpc',
    'recoveryReply','recoverySequenceReply','recoveryProgram', 'intakeReadSet',
    'recoverySourceEvidence','existingPublicKeyJwk','nativeIntakeReadSet'])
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

supplements = vectors['executionSupplements']
assert len({s['id'] for s in supplements}) == len(supplements) == 8
for supplement in supplements:
    assert supplement['executor'] in ['native_only','dart_native']
    assert all(1 <= n <= 60 for n in supplement['caseIds'])
    assert supplement['steps']
    for step in supplement['steps']:
        if step['action'] == 'send_old_completion_from_new_session':
            assert step == vectors['scenarios'][28]['steps'][4]
        else:
            rule = schema['x-supplementActions'][step['action']]
            jsonschema.Draft202012Validator(rule['args']).validate(step['args'])
        assert step['expect'] and 'expect' not in step['args']
assert next(x for x in supplements if x['id']=='barrier-all-roots')['ios'] == 'runtime_required_not_D227_deferred'
assert {x['executor'] for x in supplements if x['id'].startswith('case29-')} == {'native_only','dart_native'}

# New source notices cannot silently accept the old missing-evidence format.
notices = [x for x in vectors['recoveryWireExamples'] if x.get('method')=='recoverControl'
           and x['args']['action'] in ['sourceVerified','pendingResolved']]
for notice in notices:
    old = copy.deepcopy(notice);old['args'].pop('sourceEvidence')
    assert not validator.is_valid(old)
legacy = next(x for x in notices if x['args']['sourceEvidence']['kind']=='legacy_empty_exception_D228')
read_keys = schema['x-sourceEvidenceRules']['readKeys']
assert len(read_keys)==len(set(read_keys))==14
for name in read_keys:
    for fault in ['present','unreadable','malformed','missing']:
        invalid=copy.deepcopy(legacy)
        reads=invalid['args']['sourceEvidence']['intakeReadSet']['reads']
        if fault=='missing':reads.pop(name)
        else:reads[name]=fault
        assert not validator.is_valid(invalid), (name,fault)
for fault in ['extra','version']:
    invalid=copy.deepcopy(legacy);r=invalid['args']['sourceEvidence']['intakeReadSet']
    if fault=='extra':r['reads']['unexpected']='absent'
    else:r['version']=2
    assert not validator.is_valid(invalid)
e=legacy['args']['sourceEvidence']
record={'formatVersion':1,'recoveryId':legacy['args']['recoveryId'],
    'candidateEpoch':legacy['args']['candidateEpoch'],
    **{k:e[k] for k in ['legacyIntakeId','adoptionOperationId','creationScopeId','dbUuid','intakeReadSet']}}
assert asset_digest(record)==e['intakeRecordSha256']

# Independent synthetic cryptographic checks. This is asset evidence, not the
# runtime original-source validator or native keystore implementation.
from cryptography.hazmat.primitives.asymmetric import ec, utils
from cryptography.hazmat.primitives import hashes
from cryptography.exceptions import InvalidSignature
keys = json.loads((folder/'frozen-key-vectors.json').read_text())
def b64(value): return base64.urlsafe_b64decode(value+'='*((-len(value))%4))
def signing_body(body):
    body=copy.deepcopy(body);body.pop('signature',None)
    for event in body['events']:event['raw'].pop('body',None)
    return {'canonical':'community-canonical-v3','method':'POST',
        'route':'/community-ingest-v3','body':body}
def frozen_checks(row):
    b=row['body'];jwk=row['publicKeyJwk'];signature_valid=False
    canonical_bytes=json.dumps(signing_body(b),ensure_ascii=False,sort_keys=True,separators=(',',':')).encode()
    try:
        assert jwk and set(jwk)=={'kty','crv','x','y'} and jwk['kty']=='EC' and jwk['crv']=='P-256'
        assert re.fullmatch(r'[A-Za-z0-9_-]{86}',b['signature'])
        sig=b64(b['signature']);assert len(sig)==64
        assert base64.urlsafe_b64encode(sig).decode().rstrip('=')==b['signature']
        pub=ec.EllipticCurvePublicNumbers(int.from_bytes(b64(jwk['x']),'big'),int.from_bytes(b64(jwk['y']),'big'),ec.SECP256R1()).public_key()
        pub.verify(utils.encode_dss_signature(int.from_bytes(sig[:32],'big'),int.from_bytes(sig[32:],'big')),canonical_bytes,ec.ECDSA(hashes.SHA256()))
        signature_valid=True
    except (AssertionError,ValueError,InvalidSignature,TypeError):pass
    raw_ok=all(len(x['raw']['body'].encode())==x['raw']['size'] and
        hashlib.sha256(x['raw']['body'].encode()).hexdigest()==x['raw']['sha256'] for x in b['events'])
    eligible=signature_valid and raw_ok and jwk is not None and asset_digest(jwk)==row['existingKeyId'] and \
        row['requestDigest']==hashlib.sha256(canonical_bytes).hexdigest() and \
        row['sessionScopeHash']==asset_digest(b['session_id']) and \
        row['currentSequence'] is not None and row['currentSequence']>=b['sequence']
    return eligible,signature_valid
assert keys['canonicalJwkSha256']==asset_digest(keys['publicKeyJwk'])
assert keys['canonicalJwkSha256']!=keys['spkiSha256']
for vector in keys['cases']:
    eligible,verified=frozen_checks(vector['input'])
    assert eligible==vector['eligible'],vector['name']
    if 'signatureValid' in vector: assert verified==vector['signatureValid'],vector['name']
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
