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
import sqlite3

parser = argparse.ArgumentParser()
parser.add_argument('--require-frozen', action='store_true')
options = parser.parse_args()

root = Path(__file__).resolve().parents[1]
folder = root / 'contracts/campaign-control-v2'
# Issue #170: every catalog a shipped release recorded must stay accepted by the native allow-list.
subprocess.run([sys.executable, str(root / 'tool/check_shipped_control_catalogs.py')], check=True)
schema = json.loads((folder / 'schema.json').read_text())
vectors = json.loads((folder / 'golden-transitions.json').read_text())
jsonschema.Draft202012Validator.check_schema(schema)
validator = jsonschema.Draft202012Validator(schema)
for wire in vectors['wireExamples'] + vectors.get('recoveryWireExamples', []) + vectors.get('ticketCancellationWireExamples', []) + vectors.get('completionProgressWireExamples', []) + vectors.get('engineOrphanWireExamples', []):
    validator.validate(wire)
for sample in vectors.get('lifecycleExamples', []):
    jsonschema.Draft202012Validator({'$defs': schema['$defs'], '$ref': '#/$defs/' + sample['definition']}).validate(sample['value'])


# Wire-only asset checks: bind exact cached result to original canonical packet.
for binding in vectors['terminalResultBindings']:
    packet, event = binding['packet'], binding['event']
    jsonschema.Draft202012Validator({'$defs':schema['$defs'], '$ref':'#/$defs/'+binding['packetDefinition']}).validate(packet)
    canonical = json.dumps(packet,ensure_ascii=False,sort_keys=True,separators=(',',':'))
    assert hashlib.sha256(canonical.encode()).hexdigest() == event['terminalResult']['packetDigest']
    completion = packet.get('completion', packet)
    assert event['sessionId'] == completion['sessionId'] == event['terminalResult']['reply']['sessionId']
    assert completion['completionId'] == event['terminalResult']['reply']['completionId']
    invalid = copy.deepcopy(event)
    invalid['terminalResult']['reply']['grant'] = True
    assert not validator.is_valid(invalid), 'terminal copy must not manufacture grant'
    invalid = copy.deepcopy(event)
    invalid['terminalResult']['packetDigest'] = 'invalid'
    assert not validator.is_valid(invalid)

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
    assert s['contractRevision'] == v['contractRevision'] == 'optlink-4.9'
    assert s['x-reviewStatus'] == 'FROZEN_OPTLINK_4_9_1_TRANSFER_BOUNDARY_D247_D257_E9'
    assert v['recoveryDecision']['pendingIds'] == []

validate_decisions(schema, vectors)
def asset_digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False, sort_keys=True,
        separators=(',', ':')).encode()).hexdigest()

baseline = schema['x-compatibilityBaseline']
assert baseline['baseCommit'] == '1a92ac902148015dcbf0c17aa4a05c52576b6b8b'
assert baseline['newDefinitionNames'] == sorted(['args_recoverControl','recoveryRpc',
    'recoveryReply','recoverySequenceReply','recoveryProgram', 'intakeReadSet',
    'recoverySourceEvidence','existingPublicKeyJwk','nativeIntakeReadSet',
    'completionProgressEvent','completionProgressAck',
    'args_awaitBootstrapAvailability','bootstrapAvailabilityRpc','bootstrapAvailabilityReply','intentPurpose',
    'd370AliasIntake','d370AliasReceipt','d370AliasReply','d370ProducerReply'])
old_defs = {k:copy.deepcopy(v) for k,v in schema['$defs'].items()
    if k not in baseline['newDefinitionNames']}
# optlink-4.9 D240: the ONLY change to old ticket-shaped definitions is an optional
# properties.purpose -> intentPurpose. Strip exactly that and the old digests must hold.
def strip_purpose(o, found):
    if isinstance(o, dict):
        props = o.get('properties')
        if isinstance(props, dict) and 'intentNonce' in props and 'purpose' in props:
            assert props['purpose'] == {'$ref': '#/$defs/intentPurpose'}, props['purpose']
            assert 'purpose' not in o.get('required', []), 'purpose must stay optional'
            del props['purpose']; found.append(1)
        for value in o.values(): strip_purpose(value, found)
    elif isinstance(o, list):
        for value in o: strip_purpose(value, found)
purpose_defs = []
for name, value in old_defs.items():
    hits = []
    strip_purpose(value, hits)
    if hits: purpose_defs.append(name)
assert sorted(purpose_defs) == schema['x-engineOrphan']['ticketPurpose']['changedDefinitions'], purpose_defs
for name in purpose_defs:
    if name != 'args_cancelUnaccepted':
        assert asset_digest(old_defs[name]) == baseline['changedDefinitions'][name]['originalSha256'], name
# optlink-4.9 D244: observationReply gains only an optional native-computed legacyRow.
legacy_row = old_defs['observationReply']['properties'].pop('legacyRow')
assert legacy_row['anyOf'] == [{'const': 'v275_never_bound'}, {'type': 'null'}]
assert 'legacyRow' not in old_defs['observationReply']['required']
assert asset_digest(old_defs['observationReply']) == baseline['changedDefinitions']['observationReply']['originalSha256']
# optlink-4.9: the error enum gains only 'Busy' (awaitBootstrapAvailability W3 fence) and, by correction E6,
# 'BootstrapRequired' (native's ordinary-get refusal while a never-bound/recovery-pending family waits for observe).
codes = old_defs['error']['properties']['code']['enum']
assert codes[-2:] == ['Busy', 'BootstrapRequired'] and codes.count('Busy') == 1 and codes.count('BootstrapRequired') == 1
assert schema['x-errors'] == codes
codes.pop()
codes.pop()
assert asset_digest(old_defs['error']) == baseline['changedDefinitions']['error']['originalSha256']
assert validator.is_valid({'code': 'Busy', 'accepted': None, 'retryable': False})
assert validator.is_valid({'code': 'BootstrapRequired', 'accepted': None, 'retryable': False})
# E8 (D271): a D228 adoption's final source phase is the PUBLISHED adoption record; original_creation stays activated.
legacy_evidence = next(b for b in schema['$defs']['recoverySourceEvidence']['oneOf']
                       if b['properties']['kind'].get('const') == 'legacy_empty_exception_D228')
assert legacy_evidence['properties']['phase']['enum'] == ['eligible_input', 'published']
pending = next(b for b in schema['$defs']['args_recoverControl']['oneOf']
               if b['properties']['action'].get('const') == 'pendingResolved')
final_rules = {r['if']['properties']['kind']['const']: r['then']['properties']['phase']['const']
               for r in pending['properties']['sourceEvidence']['allOf'][1:]}
assert final_rules == {'original_creation': 'activated', 'legacy_empty_exception_D228': 'published'}, final_rules
assert schema['x-engineOrphan']['waiter']['busyRetryable'] is False  # B1: re-observe own slot, never timer-retry
assert schema['x-engineOrphan']['d244']['wireKind'] == schema['x-engineOrphan']['d246']['wireKind'] == 'legacy_empty_exception_D228'
# optlink-4.4 authorizes exactly one old definition extension. Restore its exact
# original handle branch before the unchanged-core compatibility digest.
cancel_args = old_defs['args_cancelUnaccepted']
assert len(cancel_args['oneOf']) == 2
old_defs['args_cancelUnaccepted'] = cancel_args['oneOf'][0]
assert asset_digest(old_defs['args_cancelUnaccepted']) == baseline['changedDefinitions']['args_cancelUnaccepted']['originalSha256']
assert asset_digest(old_defs) == baseline['oldDefinitionsSha256']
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
publication = next(s for s in supplements if s['id'] == 'Q2-publication')
assert schema['x-publicationContract']['androidControl']['strategy'] == 'owner_locked_rename'
assert publication['steps'][1]['args']['cuts'] == [
    'rename_before_after', 'target_dir_fsync_before_after',
    'target_durable_commit_before_after', 'published_commit_before_after',
]
assert len({s['id'] for s in supplements}) == len(supplements) == 16  # E9: +case57-receipt-sources, E9-5: +case61-native-genesis-record
for supplement in supplements:
    assert supplement['executor'] in ['native_only','dart_native']
    assert all(1 <= n <= 61 for n in supplement['caseIds'])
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

# Coverage is fixed, not a caller-selected list of current SQL tables/scopes.
from control_intake_coverage import check_catalog, aggregate, legacy_eligible
coverage = json.loads((folder/'intake-source-coverage.json').read_text())
coverage_rules = schema['x-sourceEvidenceRules']['coverage']
assert hashlib.sha256((folder/'intake-source-coverage.json').read_bytes()).hexdigest() == coverage_rules['catalogSha256']
read_keys = schema['x-sourceEvidenceRules']['readKeys']
source_ids = check_catalog(coverage, read_keys)
assert coverage_rules['byReadKey'] == {key: [
    {'id':s['id'],'locator':s['locator']} for s in coverage['sources']
    if s['readKey']==key] for key in read_keys}
fixtures = json.loads((folder/'intake-coverage-fixtures.json').read_text())['cases']
assert [f['sourceId'] for f in fixtures] == source_ids
baseline_reads = {i:'absent' for i in source_ids}
assert legacy_eligible(aggregate(coverage,baseline_reads,read_keys))
for fixture in fixtures:
    sid=fixture['sourceId']
    for name in ['singleton','readFailure']:
        reads={**baseline_reads,sid:fixture[name]['sourceStatus']}
        assert legacy_eligible(aggregate(coverage,reads,read_keys)) == fixture[name]['expectedLegacyApproval'], (sid,name)
        # Reference mutation: skip this read AND falsely report absent. The
        # singleton/error fixture must distinguish that lie from the required
        # rejecting outcome (actual reader mutations are the runtime owner's job).
        assert legacy_eligible(aggregate(coverage,baseline_reads,read_keys)) != fixture[name]['expectedLegacyApproval']
    # Mutation: remove this mandatory raw reader. No absent default may save it.
    missing=dict(baseline_reads);missing.pop(sid)
    assert not legacy_eligible(aggregate(coverage,missing,read_keys)),sid
    for control in ['retainedCursorSingleton','emptySchemaNoCursor','personalRetrySingleton']:
        if control in fixture:
            vector=fixture[control]
            reads={**baseline_reads,sid:vector['sourceStatus']}
            assert legacy_eligible(aggregate(coverage,reads,read_keys)) == vector['expectedLegacyApproval']
    damaged=copy.deepcopy(coverage)
    damaged['sources']=[s for s in damaged['sources'] if s['id']!=sid]
    try: check_catalog(damaged,read_keys)
    except AssertionError: pass
    else: raise AssertionError(f'coverage mutation removed {sid}')
# Locator correction: three OWNER rows share actual inventory, not fictional stores.
owner_rows = {x['id']:x for x in coverage['sources'] if x['id'] in ['owner.creation','owner.activation','owner.current_generation']}
assert len(owner_rows)==3
assert coverage['ownerCreatorInventory47']['auditedCommit']=='59077fb8d7d2b972da83efab47a78503e19a53ee'
assert coverage['ownerCreatorInventory47']['publication']['format']==1
assert coverage['ownerCreatorInventory47']['unsupportedUntilOwnerFixes']
for sid in ['owner.activation','owner.current_generation']:
    assert owner_rows[sid]['conservativeDuplicateOf']=='owner.creation'
for f in fixtures:
    if f['sourceId'] not in owner_rows: continue
    assert f['artifactLocator']==owner_rows[f['sourceId']]['locator']
    assert len(f['owner47Variants'])==6
    for v in f['owner47Variants']:
        reads={**baseline_reads,f['sourceId']:v['sourceStatus']}
        assert not legacy_eligible(aggregate(coverage,reads,read_keys)),v['name']
for state in ['unsupported','invalid','unknown',None]:
    assert not legacy_eligible(aggregate(coverage,{**baseline_reads,source_ids[0]:state},read_keys))
assert schema['$defs']['intakeReadSet']['properties']['version']['enum']==[1,2]
assert len(read_keys)==14  # mapping correction, no required-wire/version2 change
new_cancel = vectors['ticketCancellationWireExamples'][0]
assert validator.is_valid(new_cancel)
for fault in ['missing_phase','unknown_phase','mixed_handle','extra_payload']:
    bad=copy.deepcopy(new_cancel)
    if fault=='missing_phase':bad['args'].pop('unassignedPhase')
    elif fault=='unknown_phase':bad['args']['unassignedPhase']='force'
    elif fault=='mixed_handle':bad['args']['handle']=vectors['wireExamples'][1]['args']['handle']
    else:bad['args']['command']={}
    assert not validator.is_valid(bad),fault
# Concrete minimum counterexamples using isolated SQL/raw secure fixtures. These
# are contract reference readers, NOT claims about runtime OWNER/UPLOAD adapters.
by_fixture = {f['sourceId']:f for f in fixtures}
seed = by_fixture['sql.auth_preparation']['seedRaw']
with sqlite3.connect(':memory:') as database:
    database.execute('CREATE TABLE auth_transition_preparation(id INTEGER,producer_version INTEGER,db_incarnation TEXT,auth_generation INTEGER,operation_id TEXT,descriptor TEXT)')
    database.execute('INSERT INTO auth_transition_preparation VALUES(?,?,?,?,?,?)',tuple(seed['row'].values()))
    actual = 'present' if database.execute('SELECT COUNT(*) FROM auth_transition_preparation').fetchone()[0] else 'absent'
    assert not legacy_eligible(aggregate(coverage,{**baseline_reads,'sql.auth_preparation':actual},read_keys))
seed = by_fixture['secure.consent_history']['seedRaw']
raw_secure = {seed['key']:json.dumps(seed['value'])}
assert any(k.startswith('community_consent_history_v1:') for k in raw_secure)
assert not legacy_eligible(aggregate(coverage,{**baseline_reads,'secure.consent_history':'present'},read_keys))
seed = by_fixture['secure.attestation_pending']['seedRaw']
slot = json.loads(json.dumps(seed['value']))
assert set(slot)=={'scope','value'} and slot['scope']!='current-scope'
assert slot['value']['request_id'] and raw_secure  # no scope-match/discard inspection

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
    else:r['version']=3
    assert not validator.is_valid(invalid)
d370=copy.deepcopy(legacy)
d370_reads=d370['args']['sourceEvidence']['intakeReadSet']
d370_reads['version']=2
for key in ('sharedJournal','sharedReceipt','sharedAccessEvidence','activationTrace'):
    d370_reads['reads'][key]='present'
assert validator.is_valid(d370)
for key,value in [('sharedJournal','unreadable'),('canonicalUuid','malformed'),('personalAccountChangePending','present')]:
    invalid=copy.deepcopy(d370)
    invalid['args']['sourceEvidence']['intakeReadSet']['reads'][key]=value
    assert not validator.is_valid(invalid),(key,value)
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
# D240: a purpose-bearing core is a NEW vector; old codec/HMAC vectors are untouched and the
# absent-purpose core is byte-identical to the old canonical core.
for case in vectors['purposeCodec']:
    raw = json.dumps(case['core'], ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode()
    assert raw.decode() == case['canonical']
    mac = hmac.new(bytes.fromhex(vectors['syntheticHmacKeyHex']), raw, hashlib.sha256).hexdigest()
    assert mac == case['hmacSha256'] and case['ticket'] == 'ct2.' + base64.urlsafe_b64encode(raw).decode().rstrip('=') + '.' + mac
    old = next(c for c in vectors['codec'] if c['name'] == case['absentEquals'])
    stripped = {k: x for k, x in case['core'].items() if k != 'purpose'}
    assert stripped == old['core'] and json.dumps(stripped, ensure_ascii=False, sort_keys=True, separators=(',', ':')) == old['canonical']
    assert case['hmacSha256'] != old['hmacSha256'], 'purpose must be inside the signed core'
issue_with_purpose = next(w for w in vectors['engineOrphanWireExamples'] if w.get('method') == 'issueIntentTicket')
assert issue_with_purpose['args']['purpose'] == 'bootstrap'
for bad in ['other', '', None, True]:
    probe = copy.deepcopy(issue_with_purpose); probe['args']['purpose'] = bad
    assert not validator.is_valid(probe), bad
assert validator.is_valid({'method': 'issueIntentTicket', 'args': {k: x for k, x in issue_with_purpose['args'].items() if k != 'purpose'}})
assert not validator.is_valid({'method': 'awaitBootstrapAvailability', 'args': {'protocol': 2}})
assert not validator.is_valid({'disposition': 'BootstrapAvailable', 'grant': False})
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
assert [c['caseId'] for c in vectors['scenarios']] == list(range(1, 62))  # E9: case61
assert vectors['recoveryDecision']['decision'] == 'D221'
assert schema['x-iosDeferredRecoveryCases'] == [*range(46,54), *range(55,60), 61]  # E9: case61 follows D227
assert schema['x-platformPolicies']['ios']['controlRecovery']['releaseBlockerCases'] == schema['x-iosDeferredRecoveryCases']
assert [c['caseId'] for c in vectors['scenarios'] if c['platforms']['ios'].get('mode') == 'DEFERRED_IOS'] == schema['x-iosDeferredRecoveryCases']
assert vectors['scenarios'][53]['platforms']['ios']['mode'] == 'runtime_deferred_surface'
assert vectors['scenarios'][59]['platforms']['ios']['mode'] == 'runtime'
# E9 (D274/D303/D305): user-confirmed sharing restart. Existing expectations are reassigned, never changed.
_by_id = {c['caseId']: c for c in vectors['scenarios']}
_c61 = _by_id[61]
assert _c61['name'] == 'sharing_restart_user_confirmed_quarantine_then_relink' and _c61['executor'] == 'dart_native'
assert _c61['platforms']['android'] == {'mode': 'runtime'} and _c61['platforms']['ios']['mode'] == 'DEFERRED_IOS'
assert {a for a, r in schema['x-recoveryFixtureActions'].items() if r['caseId'] == 61} == {st['action'] for st in _c61['steps']}
_e61 = {st['action']: st['expect'] for st in _c61['steps']}
assert all(_e61['restart_offer_matrix_before_user_confirmation'][k] == 0 for k in ['offeredNotEligibleCount',
    'requestRecordWriteBeforeConfirmCount', 'movedBeforeConfirmCount', 'freshLedgerBeforeConfirmCount', 'automaticRestartCount'])
assert _e61['restart_user_confirms_then_same_process']['sameProcessMovedCount'] == 0
assert _e61['restart_relink_takeover_and_reconcile']['firstUploadAcceptedWithSameKeyFingerprint'] is True  # E9-3
assert _e61['restart_user_confirms_then_same_process']['failedStartsAtConfirm'] == 0  # E9-3 request key 9
_rf = _e61['restart_not_applied_and_unreadable_request']
assert _rf['failedStartsAfterTwoFailedStarts'] == 2 and _rf['stateWhileStartsFail'] == 'requested'
assert _rf['reopenNoticeFromSecondFailedStartCount'] == 0 and _rf['repeatedFailureNoticeShown'] is True and _rf['repeatedFailureNoticeWhenCountUnwritable'] is True
_q = _e61['restart_next_cold_start_quarantine_matrix']
assert _q['appliedOnFirstColdStartCount'] == _q['nativeFreshLedgerCount'] == _q['sharedGenesisCount'] == _q['testedVariantCount']
assert _q['quarantineByteMismatchCount'] == _q['transferredInAfterRestartCount'] == _q['claimRefusedCount'] == 0
# The restart targets of CREATION-SCOPE F7 never include I/O, format-mixed or progress-error reasons.
_offer = next(st for st in _c61['steps'] if st['action'] == 'restart_offer_matrix_before_user_confirmation')['args']
assert not set(_offer['offeredStates']) & set(_offer['notOfferedStates'])
assert {'probe_io_failed', 'probe_changed_while_reading', 'source_fact_unreadable', 'source_fact_malformed',
        'auth_fact_unreadable', 'recovery_progress_error', 'recovery_plan_not_awaiting_source'} <= set(_offer['notOfferedStates'])
assert {'source_mismatch_community_absent', 'source_mismatch_uuid_absent', 'source_mismatch_auth_scope_inconsistent',
        'source_mismatch_bound_incarnation'} == {x for x in _offer['offeredStates'] if x.startswith('source_mismatch_')}
assert 'rejudge_before_claim' in _c61['killsRecoveryMutations']
assert {'recovery_pending_no_plan', 'archive_orphan', 'control_family_lost', 'quarantine_manifest_invalid'} <= set(_offer['notOfferedStates'])  # E9-5
assert {'control_quarantine_orphan_sidecars', 'damaged_after_recovery_quarantine_orphan_sidecars'} <= set(_offer['offeredStates'])  # E9-5 decision D
_g61 = next(x for x in supplements if x['id'] == 'case61-native-genesis-record')
assert _g61['executor'] == 'native_only' and _g61['caseIds'] == [61]
assert _g61['steps'][0]['expect'] == {'nativeGenesisPerCut': 1, 'noneRecoveryPlanCount': 0, 'adoptionEntryCount': 0, 'secondGenesisCount': 0, 'freshAfterConsumedWithFamilyAndPinRemovedCount': 0}
assert not (folder/'sharing-restart-request-fixtures.json').exists()  # the shared request fixture lives in app_file_storage (O4)
# Cases 42/45/47/57 keep fresh 0: they measure the state without user confirmation.
for _cid in [42, 45, 47, 57]:
    assert not any(st['expect'].get('freshLedgerCount', 0) for st in _by_id[_cid]['steps']), _cid
# case50 step 2: expected values unchanged; Android assignment says no original exchange workflow (D274).
assert _by_id[50]['steps'][1]['expect'] == {'originalExchangeOperationChanged': False, 'originalExchangeTargetChanged': False}
_note = _by_id[50]['platforms']['android']['stepAssignments']
assert [(n['step'], n['action'], n['android']) for n in _note] == [(2, 'recovery_run_supported_original_exchange_source', 'no_original_exchange_workflow_D274')]
# case57: nine faults and their expected values unchanged; four receipt-sourced faults run on dart_native.
_s57 = _by_id[57]['steps'][0]
_r57 = next(x for x in supplements if x['id'] == 'case57-receipt-sources')
assert _r57['executor'] == 'dart_native' and _r57['caseIds'] == [57] and _by_id[57]['executor'] == 'native_only'
assert _s57['args']['faults'] + _r57['steps'][0]['args']['faults'] == ['control_metadata_unreadable', 'unpaired_archive',
    'family_part_missing', 'manifest_invalid', 'unsupported_format', 'sql_receipt_only_restored',
    'external_receipt_only_restored', 'foreign_install_receipt', 'old_prepared_backup_vs_activated']
assert _r57['steps'][0]['expect'] == _s57['expect'] == {'freshLedgerCount': 0, 'approvalCount': 0, 'originalFamilyPreserved': True}
assert {x['id'] for x in schema['x-stepExecutorSupplements'] if x.get('caseId') == 57} == {'case57-native-inventory', 'case57-receipt-sources', 'case57-completion'}
# D315: the two known-defect variants stay in the supplement with unchanged expectations (counted apart, never PASS).
assert {'external_receipt_only_restored', 'old_prepared_backup_vs_activated'} <= set(_r57['steps'][0]['args']['faults'])
assert '(D315) 2.7.6 known defects' in (folder/'EXECUTORS.md').read_text() and '[D315:' in (folder/'RECOVERY-QA.md').read_text()
# E9-4d: case54 measurement notes; the case name and its expected keys stay unchanged.
_c54 = _by_id[54]
assert _c54['name'] == 'recovery_typed_ui_and_personal_unselected_separation'
assert {'recoveringBeforeChecks', 'recoveredAfterBothCommits', 'fakeRecoveryButtonCount'} <= set(_c54['steps'][1]['expect'])
assert 'is a STATIC measurement' in (folder/'EXECUTORS.md').read_text() and '[E9-4d: case54' in (folder/'RECOVERY-QA.md').read_text()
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
# optlink-4.9 ENGINE-ORPHAN: no control wire; storage-lease binding; L1 resolved in the doc.
orphan = schema['x-engineOrphan']
assert orphan['controlWireChange'] is True and orphan['iosDeferred'] is False
assert orphan['lifecycleMethodsAdded'] == ['awaitBootstrapAvailability']
assert len(schema['$defs']['rpc']['oneOf']) == 11  # business transport unchanged; waiter is a separate lifecycle def
for bad in [{'protocol': 2, 'waiterId': '00000000-0000-4000-8000-0000000000a1', 'generation': 1, 'capability': '00000000-0000-4000-8000-000000000000'}, {'protocol': 1, 'waiterId': '00000000-0000-4000-8000-0000000000a1', 'generation': 1}, {'protocol': 2, 'waiterId': '00000000-0000-4000-8000-0000000000a1'}, {'protocol': 2, 'waiterId': '00000000-0000-4000-8000-0000000000a1', 'generation': 0}, {}]:
    assert not validator.is_valid({'method': 'awaitBootstrapAvailability', 'args': bad}), bad
assert not validator.is_valid({'disposition': 'BootstrapAvailable', 'grant': True, 'waiterId': '00000000-0000-4000-8000-0000000000a1', 'generation': 1})
assert not validator.is_valid({'disposition': 'BootstrapAvailable', 'grant': False, 'waiterId': '00000000-0000-4000-8000-0000000000a1'})
assert not validator.is_valid({'disposition': 'BootstrapAvailable', 'grant': False, 'waiterId': '00000000-0000-4000-8000-0000000000a1', 'generation': 1, 'capability': 'x'})
assert orphan['storageBridge']['admissionProof'] == 'same_engine_binarymessenger_identity'
assert orphan['openDecisions'] == [] and orphan['ticketPurpose']['decision'] == 'D240'
assert orphan['ticketPurpose']['absent'] == 'UNKNOWN' and orphan['ticketPurpose']['stageAllowed'] == ['beginBootstrap', 'bootstrapDbVerified', 'bootstrapActualEnd']
assert orphan['waiter']['identity'] == 'waiterId' and orphan['waiter']['lossRecovery'] == 'reobserve_retained_outcome'
assert orphan['waiter']['generationFence'] == 'single_monotone_per_session' and orphan['waiter']['retiredOnLowerGeneration'] == 'Retired'
assert orphan['ticketPurpose']['rootSummary'] == ['nonBootstrapUse', 'retiredUnknownLatch']
assert orphan['coverageWaiting'] == 'INCOMPLETE_release_blocking'
assert {'open_reservation_cancelled', 'open_reservation_reused', 'caller_supplied_rid'} <= set(orphan['notRelease'])
assert orphan['helperScope']['method'] == 'srSettleScope' and 'quiescent' in orphan['helperScope']['states']
assert orphan['bootstrapIoStates'] == ['ReservedNoIo', 'ActiveIo', 'IoDrained']
assert 'DetachedBootstrapDrained' in orphan['terminalTransitions']
assert orphan['storageBridge']['argument'] == 'controlBootstrap' and orphan['storageBridge']['family'] == 'community.db'
assert {'engine_detach', 'timeout', 'other_engine_beginBootstrap'} <= set(orphan['notRelease'])
assert not set(orphan['admissibleRelease']) & set(orphan['notRelease'])
assert orphan['sourceLostDisposition']['neverRecordedAs'] == 'Acked'
assert orphan['sourceLostDisposition']['neverSets'] == ['originalCloseConfirmed', 'originalEndConfirmed']
assert 'skip_recovery_source_registration' in orphan['requiredMutations']
assert len(set(orphan['requiredMutations'])) == 9
doc = (folder / orphan['document']).read_text()
for anchor in ['DetachedBootstrapDrained', 'controlBootstrap', 'source_lost', 'ReservedNoIo', 'onTaskStopped', 'recoveryId', 'same actual native engine attachment', 'Seal and last release both atomically reevaluate', 'Absence of current resource rows is necessary, not', 'controlRecoverySource', 'awaitBootstrapAvailability', 'narrowing of', 'Absent = UNKNOWN', 'Exactly', 'Every issued recovery-source phase obtains its owner', 'R1 coverage', 'One waiterId identifies one wait generation', 'Retired fence', 'Transport retry trigger', 'Busy is retryable:false', 'INCOMPLETE and a release-blocking', 'read-only result fenced/discarded', 'retiredUnknownLatch', 'only on evidence covering ALL actual', 'STILL that\n  original transaction', 'Rollback does not require proving engine death']:
    assert anchor in doc, anchor
assert 'ENGINE-ORPHAN.md' in (folder / 'README.md').read_text()
assert 'L1 is UNRESOLVED' not in (folder / 'UNASSIGNED-CANCEL.md').read_text()
# optlink-4.9.1: L1 is resolved by ENGINE-ORPHAN §5 (D236/D240); no machine-read marker may still call it open.
for _section in ['x-unassignedTicketCancellation','x-originalCleanupConfirmation']:
    assert schema[_section]['L1'].startswith('RESOLVED by ENGINE-ORPHAN.md §5'), _section
_schema_text=json.dumps(schema,ensure_ascii=False)
assert 'L1 unresolved' not in _schema_text and 'L1 stays unresolved' not in _schema_text
# L1 resolution covers ONLY bootstrap-only roots; completion/result-delivery roots keep their obligation.
for _text in [schema['x-completionProgress']['termination'], schema['x-completionProgress']['terminalResultDelivery']['retention']]:
    assert 'ONLY positively covered bootstrap-only roots' in _text and 'keeps its pending obligation' in _text
rpc_methods = {o['properties']['method']['const'] for o in schema['$defs']['rpc']['oneOf']}
assert not rpc_methods & {'bootstrapIoStart', 'bootstrapIoEnd', 'engineGone', 'orphanClaim'}
for name in ['bootstrapIoStart', 'engineGone']:
    assert not validator.is_valid({'method': name, 'args': {'protocol': 2}}), name  # no caller IO bool
subprocess.run([sys.executable, str(root / 'tool/generate_control_v2_schema.py'), '--check'], check=True)
print(f"PASS reduced schema/codec/assets: {len(vectors['scenarios'])} normative cases; runtime NOT_RUN")
