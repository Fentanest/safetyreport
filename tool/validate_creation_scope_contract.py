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
# The legacy intake catalog pins the original document. The D251 V4 F7
# extension is covered independently and does not revise any pinned source catalog.
document = (f/a['document']).read_bytes()
start_marker = b'<!-- D251 V4 F7 BEGIN -->\n'
end_marker = b'<!-- D251 V4 F7 END -->\n\n'
assert document.count(start_marker) == document.count(end_marker) == 1
prefix, extension_tail = document.split(start_marker)
extension, suffix = extension_tail.split(end_marker)
assert hashlib.sha256(prefix + suffix).hexdigest() == a['documentSha256']
history_golden = json.loads((f/'sharing-restart-history-golden.json').read_text())
assert hashlib.sha256(start_marker + extension + end_marker[:-1]).hexdigest() == history_golden['f7ExtensionSha256']
assert history_golden['id'] == 'F7-D251-V4'
assert history_golden['platforms'] == {'android': 'runtime', 'ios': 'DEFERRED_IOS'}
history_cases = {case['source']: case for case in history_golden['cases']}
for source in ['lost_family_with_product_counter', 'none_planned_with_matching_pin']:
    case = history_cases[source]
    assert (case['ordinaryOffer'], case['setupOffer'], case['requestsBeforeConfirmation'],
            case['movesBeforeColdStart'], case['genesis']) == (0, 1, 0, 0, 1)
for source in ['changed_source_before_begin', 'outstanding_upload_before_begin', 'unreadable_obligation']:
    assert history_cases[source]['moves'] == 0
assert history_cases['complete_then_response_lost']['secondManifest'] == 0
assert history_cases['complete_then_response_lost']['secondGenesis'] == 0
assert s['x-sourceEvidenceRules']['coverage']['catalogSha256']==hashlib.sha256((f/'intake-source-coverage.json').read_bytes()).hexdigest()
assert a['publication']['readFormats']==[1,2] and a['publication']['writeFormat']==2
assert a['creationRecord']['storageFormatVersion']==1 and a['creationRecord']['sqlNewReceiptVersion']==2
assert a['creationRecord']['phases']==['PREPARED','SQL_PREPARED','PUBLISHED','ACTIVATING','ACTIVATED']
assert a['remainingGates']  # physical namespace/wiring not falsely claimed implemented
assert len(c['sources'])==68 and len(s['x-sourceEvidenceRules']['readKeys'])==14
# Retained-writer additions keep the existing aggregate wire keys and old pins.
w = a['retainedWriterAudit']
assert w['history'] == 'b0a0df6c..d0cf88cf'
assert (root / w['grammar']).is_file()
writer_vectors = json.loads((root / w['vectors']).read_text())
expected_writer_keys = {
    'neutral': {'last_status_work_at'},
    'sharedJournal': {'v3_activation:<owner>/<dataset>', 'ccjobx:*', 'ccpass:*', 'ccpassk:*', 'ccjobp:*', 'ccrate:*'},
    'sharedReceipt': {'official_account_change_receipt:<operationId>', 'official_account_change_reconfirmation_v1'},
    'sharedAccessEvidence': {'kakao_unlink_asked', 'kakao_unlink_retry_at', 'community_kakao_unlink_probe_v1', 'community_writer_registration_block_v1'},
    'recoveryHistory': {'community_auth_generation', 'v3_challenge_queue', 'auth_refresh'},
    'personalAccountChangePending': {'community_auth_transition_pending', 'capture_preparation_failure_v1', 'v3_challenge_queue:receivedPending/responsePending'},
}
assert {key: set(values) for key, values in w['readKeys'].items()} == expected_writer_keys
assert w['reconfirmation']['key'] in expected_writer_keys['sharedReceipt']
assert w['reconfirmation']['requiresRetainedOriginalText'] is True
assert w['reconfirmation']['ordinaryPending'] == 'unchanged'
assert writer_vectors['reconfirmation']['key'] == w['reconfirmation']['key']
assert writer_vectors['reconfirmation']['partial'] == {'v': 1}
assert hashlib.sha256((f/'d370-alias-origin-pins.json').read_bytes()).hexdigest() == '89ab1d6c3dd2e98a10d8c5405362f56489126f8a2bf20c5034c19dc43cd32f67'
assert 'PRIMARY KEY(scope,challenge_id)' in writer_vectors['challengeDdl']
assert set(writer_vectors['pending']) == expected_writer_keys['personalAccountChangePending'] - {'v3_challenge_queue:receivedPending/responsePending'}
assert set(writer_vectors['secure']) <= expected_writer_keys['sharedAccessEvidence']
assert writer_vectors['lease']['name'] == 'auth_refresh'
assert 'Retained writer history and same-owner intake' in (f / a['document']).read_text()
assert len(json.loads((f/'golden-transitions.json').read_text())['scenarios'])==61
assert [r['id'] for r in v['cases']]==[f'CS{i:02}' for i in range(1,35)]
assert {r['executor'] for r in v['cases']}=={'dart_native','native_only'}
assert all(r['steps'] and r['expect'] and r['android']=='ACTUAL_REQUIRED_NOT_RUN' for r in v['cases'])
assert len(v['killsMutations'])==24 and {'diagnostics_next_counted_as_trace','completed_schedule_row_treated_neutral'}<=set(v['killsMutations']) and {'consent_record_counted_as_trace_with_zero_link','link_trace_neutral_under_d252'}<=set(v['killsMutations']) and {'own_adoption_writes_read_as_traces','missing_context_row_treated_absent'}<=set(v['killsMutations']) and {'transferable_store_decides_transfer','shared_prefs_keys_reused_after_transfer','gate_marker_value_counted_as_trace','unknown_gate_value_treated_neutral','app_start_native_work_counted_as_trace','unknown_native_task_treated_neutral'}<=set(v['killsMutations'])
# Fixed required values must not silently weaken as the assets are handed off.
assert v['cases'][3]['expect']['freshApprovalCount']==0
assert v['cases'][6]['expect']['normalGrantBeforeBothActivatedCount']==0
assert v['cases'][9]['expect']['unfixedPathApprovedD228Count']==0
assert v['cases'][11]['expect']['callMutatingIdOrCheckedReadCount']==0
assert v['cases'][12]['expect']['externalProvenanceImportCount']==0
# optlink-4.9 review corrections (RV-CREATION-SCOPE F1-F10): values fixed, not weakened.
cs={r['id']:r['expect'] for r in v['cases']}
assert cs['CS14']['freshApprovalCountA']==0 and cs['CS14']['provenanceFromIdPresenceCount']==0
assert cs['CS15']['secondIdAllocatedCount']==0 and cs['CS16']['permanentFaultCount']==0 and cs['CS16']['retroactiveCreationReceiptCount']==0
assert cs['CS17']['firstBindCount']==0 and cs['CS18']['bindingRewrittenCount']==0 and cs['CS19']['programRefReplacedCount']==0
assert cs['CS20']['successorWithoutAuthorityCount']==0
assert cs['CS15']['idMintedByOtherAllocatorTreatedAsHistoryCount']==0 and cs['CS15']['presentIdReusedAtBoundary'] is True
assert cs['CS16']['validNeverBoundRowBindingWithoutRecordCount']==0 and cs['CS16']['v1ReceiptD228AdoptionCount']==0
assert cs['CS16']['validNeverBoundRowRoutedToD244'] is True
assert cs['CS21']['originalRowDeletedOrOverwrittenCount']==0 and cs['CS22']['acceptedWithAnyTraceCount']==0
assert cs['CS23']['acceptedWithReadFailureCount']==0 and cs['CS24']['acceptedWithBoundTraceCount']==0 and cs['CS24']['acceptedWithNativeRowTraceCount']==0 and 'acceptedWithoutFingerprintCount' not in cs['CS24']
assert cs['CS25']['quarantinedFamilyDeletedCount']==0 and cs['CS25']['faultCount']==0 and cs['CS25']['autoLinkCount']==0
assert cs['CS27']['transferredInDetected'] is False and cs['CS28']['absentFromReadFailureCount']==0
assert cs['CS29']['doubleGenesisCount']==0 and cs['CS29']['quarantinedFilesReadAsInputCount']==0 and cs['CS30']['routedTo']=='D244'
assert any(g.startswith('F6/D245 runtime T') for g in a['remainingGates']) and any(g.startswith('Real device') for g in a['remainingGates'])
assert any(g.startswith('D244:') for g in a['remainingGates']) and any(g.startswith('D246:') for g in a['remainingGates'])
# E5 (D268): no fingerprint proof is an acceptance precondition; status legacyRow is not observable before approval.
assert cs['CS21']['acceptedWithoutStatusLegacyRow'] is True and not any('without a D244 fingerprint' in x for r in v['cases'] if r['id']=='CS33' for x in r['steps'])
assert cs['CS21']['nativeApprovalNoticePasses'] is True and cs['CS24']['acceptedWithBootstrapVerifiedCount']==0
assert cs['CS25']['transferredInDetectedWithNeutralNoBackupEntries'] is True
assert cs['CS31']['newUuidMintedCount']==0 and cs['CS32']['acceptedWithAnyTraceCount']==0
assert cs['CS33']['acceptedOtherOriginCount']==0 and cs['CS34']['acceptedWithReadFailureCount']==0
assert 'decision pending' not in a['releaseBlocking']
srcs={x['id']:x for x in c['sources']}
assert 'D244' in srcs['native.control_valid_row']['neutral'] and 'D246' in srcs['sql.uuid']['neutral'] and not any('USER DECISION PENDING (R1)' in g for g in a['remainingGates'])
d=(f/a['document']).read_text()
for anchor in ['Allocation or presence of an ID is never provenance','D228 order:','Capability, sessionId, current checkId and BootstrapIoOwner are per-attempt admission',
               'ExistingVerified only when the native ledger is ALREADY bound','Pre-4.9 DB','(R1, D244)','legacyRowFingerprint','never inferred as never-bound','(E5, D268 — replaces the earlier fingerprint-proof conditions)','No separate fingerprint proof is required','(E5, D268) The fingerprint is not an adoption precondition','(E6) While a never-bound or recovery-pending control family waits for adoption approval','(E7, D270) For the `legacy_empty_exception_D228` source evidence, `legacyIntakeId` = `adoptionOperationId` =','(E8, D271) The D228 adoption order is: OWNER\'s adoption record PUBLISHED → recoverControl','reused if present, whoever allocated it','Transferred-in shared files = new install','not "retained secure/exchange/history"','NEXT release (D245)','D244 boundary','(D2) The shape is evaluated after removing','### 5.2 D246','Residual limit','DECISIVE set','(T-b)','(T-c)','release-blocking','IS the 4.8 §3.2 bound record lease']:
    assert anchor in d, anchor
# E9 (D274/D303/D305): user-confirmed sharing restart F7; fixed I0 names must stay written as-is.
for anchor in ['(F7, correction E9','Automatic restart is zero','`reset_without_workflow`','`unbound_damage`','`damaged_after_recovery` (D303)',
               '`control_row_unreadable` (D305)','`source_mismatch_during_recovery`','`bound_incarnation_mismatch`','RE-COMPUTED FROM FILES',
               'Never derived from a refusal reason string','`main_absent_with_sidecars`','`changed_while_reading`',
               '<noBackupFilesDir>/sharing-restart/request.json','claim the cold owner FIRST',
               'Re-judge before claim is a defect','route `userRestart`, reason `user_confirmed_restart`','no_backup/transfer-quarantine/<restartId>/',
               'control\n    lineage → pin → creation records → shared family','`freshGenesisAllowed`','`completeUserRestart`',
               '`transferRestartEligibility`','`planBound`','`transferRestartBegin`','`RESTART_CLAIM_REFUSED`','`userRestart` = {`state`',
               'NOT the control wire','`communityRows`','substr(key,1,17)=\'deletion_pending:\'','`Cursor.getType`','size alone is not enough','packages/app_file_storage/test/fixtures/community_rows_envelope_v1.json','its OWN reading, not a copy of','exactly four new methods','`creationReceipt`','NO `cRowMismatch` and NO `personalAccountChange` key','`creationRecordFamily`','(E9-2, review RV-F6-CROW; branches restated by E9-4c) Dart judges in this order.','(3a) ID Present — two reads only (the receipt and the current ID); the creation record is NOT\n  read','no `creation_receipt` row → `absent` (pre-4.9 DB, the D244 boundary below)','(E9-3) A v1 (legacy)\n  receipt','`creation_receipt_legacy`): no mismatch can be proven from it','(E9-4, decision on review RV-CROW-CHOICE1)','`installationId` differs from the receipt\'s; `absent` when all these identity values are equal','record without an installation ID included','(2) Current installation ID, strictly read: unreadable, or unavailable','`installationId` is null or not a UUID','(3b) ID read Absent —\n  three reads','or a `.tmp`/`.bak` without the\n  main record → `unreadable` (never Absent)','receipt ID ≠ current ID → `present` (F1); equal → `absent` (with or without a local record','[E9-4: true at this\n  audit commit only','`phase`, `revision` and `activation` are NOT compared','SAME key\n    fingerprint','Exactly nine keys (E9-3):','`failedStarts` (integer ≥ 0','Native (community_attestation) never reads this\n    record directly','`TransferQuarantine.restartRequestPending(context): Boolean`','a read\n    failure or a format violation → true','`packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json`','OWNER judges the whole\n    nine-key format','`not_eligible:recovery_pending`','`not_eligible:control_family_lost`','`not_eligible:archive_orphan`','`unreadable:quarantine_manifest_invalid`','`blocked_orphan_sidecars` → the same as probe `main_absent_with_sidecars`','(`recoveryInstance`)','One restart, one native genesis — the OWNER genesis record.','**An interrupted genesis continues only under\n    `started`**','(no stage publication:','it is NOT a fresh genesis','(E9-7) the closed list is `android_metadata_only_business_tables_zero`','`zero_bytes` and `literal_catalog_tables_zero` (both\n    constructed, not cut','`TransferQuarantine.restartGenesisState(context, id): RestartGenesis`','`no_backup/transfer-quarantine/<restartId>/genesis.json`','so it is not an available mode','`RecoveryFileIo.sweepAtomicStaging()`','none is there to move','(E9-6) That rule also fixes: `formatVersion` is the JSON integer 1 only','a leading UTF-8 BOM and bytes that do not decode as UTF-8 are\n    format violations','is a read failure and is never followed','a leading BOM is invalid','violation of the genesis record throws — it is never folded into "absent"','`started` moves only to `consumed`','`completeUserRestart` is the\n    GENESIS PERMISSION','is HISTORY (a complete `userRestart` manifest — still true after\n    `consumed`)','must fail the D228 empty-shape adoption test','must fail the second-genesis test','its id\'s genesis record is not `consumed`','The verdict port (`eligibility`) does not use this query.','`CommunityRestartRepeatedFailure`','v2.0.0–v2.7.5 (29 tags) contain no code that\n  writes `creation_receipt`','evidence v3 carries no `personalAccountChange` value','`port_reply_malformed`','`transferSweepTemporaryCopies`','were withdrawn and do not exist','(E9, D274) Exception: a completed user-confirmed sharing restart','makes (a) false','design §7 Q9']:
    assert anchor in d, anchor
assert 'nativeSourceRefusal' not in d  # removed in design v4.3 (F-4)
assert 'AWAITING' not in d  # E9-4: every pending C-row value is decided
assert any('D2D' in g for g in a['remainingGates']) and any('successor-op' in g for g in a['remainingGates'])
# optlink-4.9.1 D247: the T2(a) DECISIVE set holds only stores a device transfer never moves.
tb=a['transferBoundary']
assert tb['revision']=='optlink-4.9.1' and tb['decision']=='D247+D248'
NON_TRANSFERABLE=('no_backup/',)
for item in tb['decisive']:
    assert item['storage']=='noBackup' and item['paths'] and item['sources'], item['name']
    assert all(path.startswith(NON_TRANSFERABLE) for path in item['paths']), item
decisive_paths={x for item in tb['decisive'] for x in item['paths']}
transferable_paths={x for item in tb['transferredSharedNative'] for x in item['paths']}
assert not decisive_paths & transferable_paths
assert 'shared_prefs/community_native_work.xml' in transferable_paths and 'shared_prefs/attestation_spike.xml' in transferable_paths
# Every transferable part declared on a catalog source is in the transferred family, never decisive.
for x in c['sources']:
    for part in x.get('storageParts',[]):
        if part['storage']=='transferable':
            assert set(part['paths'])<=transferable_paths, (x['id'],part)
            assert f"{x['id']}#{part['part']}" not in {sid for item in tb['decisive'] for sid in item['sources']}
        else:
            assert part['storage']=='noBackup' and all(p.startswith(NON_TRANSFERABLE) for p in part['paths'])
assert any('#workdb' in sid for item in tb['decisive'] for sid in item['sources'])
assert 'WorkManager DB existence is not shared use' in [i for i in tb['decisive'] if '#workdb' in i['sources'][0]][0]['judgment']
assert cs['CS25']['transferredInDetectedWithTransferredNativePrefs'] is True and cs['CS25']['transferredNativePrefsQuarantinedThenReset'] is True
assert '(D247, optlink-4.9.1) The DECISIVE' in d and 'set holds ONLY stores a device transfer never moves' in d
# D248: the shared prefs key list is GENERATED from the catalog prefs: sources, never hand-picked.
spk=tb['sharedPrefsKeys']
# D249: the D248 list is generated from the full-scan classification table, not from catalog prefs: sources.
pk=json.loads((f/'prefs-key-classification.json').read_text())
assert hashlib.sha256((f/'prefs-key-classification.json').read_bytes()).hexdigest()==tb['prefsClassification']['sha256']
historical_tickets = {
    'local_owner_import_ticket_v1', 'local_owner_import_ticket_owner_v1',
    'local_owner_import_ticket_gen_v1',
}
assert {entry['key'] for entry in pk['flutterKeys'] if entry['class'] == 'personal'} >= historical_tickets
assert not any(entry['key'] == 'community_auth_transition_pending' for entry in pk['flutterKeys'])

derived=[{'key':e['key'],'match':e['match']} for e in pk['flutterKeys'] if e['class']=='shared']
assert spk['decision']=='D248' and spk['keys']==derived
names={e['key'] for e in pk['flutterKeys'] if e['class']=='shared'}
assert {'community_processing_identity_v1','sharing_selected_v1','sharing_had_valid_consent_v1','attestation_issue_v3:','setup_progress.last','community_bootstrap_failure'}<=names
assert all(e['class'] in pk['classes'] for e in pk['flutterKeys']+pk['unresolvedSites']+[x for x in pk['nativePrefsFiles'] if x['class']])
assert all(e['reason'] and e['sites'] for e in pk['flutterKeys']+pk['unresolvedSites']+pk['nativePrefsFiles'])
assert sorted(tb['prefsClassification']['decisionNeeded'])==sorted([e['key'] for e in pk['flutterKeys'] if e['class']=='decision_needed']+[x['file'] for x in pk['nativePrefsFiles'] if x['class']=='decision_needed'])
# Unclassified 0: re-scan THIS working tree; every key/pattern, unresolved call site and native prefs file must be listed.
import sys as _sys
_sys.path.insert(0,str(root/'tool'))
from prefs_key_inventory import scan_sources, worktree_sources, unclassified
inv=scan_sources(worktree_sources(root))
_missing=unclassified(inv,pk)
assert not any(_missing.values()), ('unclassified prefs inventory', _missing)
# Q2: this branch's lib/ is not the release code; the release HEAD scan is a release-blocking gate.
assert any(g.startswith('Release HEAD prefs scan (Q2, release-blocking)') for g in a['remainingGates'])
# Q1/Q3.
_iv=a['intakeValueRules']
assert 'TRACE' in _iv['context']['noRow'] and 'soft_reset.dart:282' in _iv['context']['noRow']
assert 'BEFORE this installation' in _iv['intakeTiming']['rule'] and 'sharing_had_valid_consent_v1' in _iv['intakeTiming']['ownWrites']
assert cs['CS21']['ownAdoptionWritesReadAsTraceCount']==0 and cs['CS31']['ownAdoptionWritesReadAsTraceCount']==0
assert cs['CS21']['firstLinkByActualFlow'] is True and cs['CS31']['firstLinkByActualFlow'] is True
assert cs['CS22']['acceptedAfterRevokeWithoutContextRowCount']==0 and cs['CS32']['acceptedAfterRevokeWithoutContextRowCount']==0
assert '(Q3) The D228/D244/D246 initial intake snapshot is taken at the first selection BEFORE' in d and '(Q1) No context row is a TRACE' in d
# D252: consented-not-linked is neutral ONLY with every link/upload/revoke trace absent; those traces stay traces.
cn=_iv['consentedNotLinked']
assert cn['decision']=='D252' and 'ONLY while every link, upload and revoke trace' in cn['condition']
assert 'connection_registered' in ' '.join(cn['traceLink']) and 'secure:community_connection_v1' in cn['traceLink'] and any('processing_identity' in x for x in cn['traceLink'])
assert any('no context row' in x for x in cn['traceRevoke']) and any('v3_corr' in x for x in cn['traceUpload'])
assert 'connection_registered' not in cn['setupProgressStages'] and set(cn['consentHistory']['traceKeys'])=={'g1_seeded','reset_completed_at'}
assert 'revoked' in cn['consentHistory']['consentStateNot'] and cn['consentHistory']['local_revoke'] is False and cn['consentHistory']['suspended'] is False
assert not any(r.startswith('writer:') and r.split(':',1)[1] in ('writer_conflict','official_account_taken','official_account_mismatch') for r in cn['contextInactiveReasons'])
assert 'consent_revoked' not in cn['denials'] and 'revoke_pending' not in cn['denials']
assert all(x.startswith('V275:') for x in cn['v275Sources']) and 'No server change' in ' '.join(cn['serverRelation'].split())
assert cs['CS21']['acceptedConsentedNotLinked'] is True and cs['CS31']['acceptedConsentedNotLinked'] is True
for k in ['CS22','CS32']:
    for f in ['acceptedWithLinkTraceCount','acceptedWithUploadTraceCount','acceptedWithConsentSeedResetOrRevokeCount','acceptedWithUnknownConsentKeyCount']: assert cs[k][f]==0,(k,f)
    assert not any('last_g1 or' in s for s in [r for r in v['cases'] if r['id']==k][0]['steps'])
assert cs['CS23']['acceptedWithConsentHistoryReadFailureCount']==0 and cs['CS34']['acceptedWithConsentHistoryReadFailureCount']==0
assert '(D252, user decision)' in d and 'Server relation (206, from code reading only' in d
# S1 (R8-2): server-only connection → accepted, taken over only by an explicit user action on this device (confirmation or claim), never at app start/periodic check.
assert 'explicit user action on this device' in cn['serverOnlyConnection'] and 'never by app start or a periodic check' in cn['serverOnlyConnection'] and '(S1) A v2.7.5 install whose server registration succeeded' in d
for k in ['CS21','CS31']: assert cs[k]['serverOnlyConnectionLinkedByWriterConflictConfirmation'] is True and cs[k]['serverOnlyConnectionLinkedByClaimAfterUserLoginOrConsent'] is True and cs[k]['takeoverAtAppStartOrPeriodicCheckCount']==0
assert not any('user-only' in g for g in a['remainingGates'])
# S2 round 1 (S20 measured): app-start values that are not traces; executed/completed stays a trace.
assert any(p.startswith('community-diagnostics-next-v2:') for p in _iv['nativeWork']['workdbUniqueNamePatterns'])
nw = _iv['nativeWork']
assert nw['workLogs']['traceResults'] == ['completed', 'request_failed']
assert not set(nw['workLogs']['traceResults']) & set(nw['workLogs']['neutralResults'])
personal_work = nw['personalStartupWork']
notification = 'com.fentanest.mysafetyreport.NotificationWork'
community = 'com.fentanest.community_attestation.CommunityBackgroundWorker'
login = 'standaloneDailyLoginCheck'
assert personal_work['workdb']['rows'] == [
    dict(name=name, workerClass=notification, tags=[notification], inputData={})
    for name in ['notification-processing', 'notification-processing-recovery']
] + [
    dict(name='standalone-daily-login-check', workerClass=community,
         tags=[f'community-task:{login}', community], inputData={'task': login})
]
prefs = personal_work['prefs']
assert prefs['definition:standalone-daily-login-check'] == f'fixed-entry-v1|{login}|86400000|21600000|true'
assert type(prefs['schema:standalone-daily-login-check']) is int and prefs['schema:standalone-daily-login-check'] == 1
last_login = prefs[f'last:{login}']
assert last_login['fields'] == ['task', 'run_id', 'outcome', 'at_ms'] and last_login['task'] == login
assert last_login['run_id'] == 'nonempty string' and last_login['at_ms'] == 'nonnegative integer'
assert last_login['outcomes'] == nw['neutralRunOutcomes'] + ['executed']
assert last_login['registrationFailure'] == nw['neutralRegistrationFailure']
assert nw['traceRunOutcomes'] == ['executed']
assert _iv['pendingLogin']['key']=='secure:community_pending_login_v1'
for k in ['CS21','CS31']: assert cs[k]['acceptedWithMeasuredAppStartValues'] is True
for k in ['CS22','CS32']: assert cs[k]['acceptedWithCompletedScheduleRowCount']==0
assert 'written by every v2.7.5 status run' not in d and 'never writes it' in d
assert any(g.startswith('Real device (release-blocking, D252)') for g in a['remainingGates'])
# D257: bound alone is never a link trace; D252 applies to the bound (R1) row and decides only consented-not-linked there.
assert 'R1' in cn['appliesTo'] and not any('boundDbUuid' in x or 'bootstrapVerified' in x for x in cn['traceLink'])
assert cn['boundRow']['decision']=='D257' and 'ALONE is never a link trace' in cn['boundRow']['rule'] and 'path follows the stored connection alone' in cn['boundRow']['rule'] and 'not consulted on a bound row' in cn['boundRow']['rule'] and 'ordinary existing-user path' not in cn['boundRow']['rule']
assert '(D257, orchestrator decision; S20 measured) D252 is not limited to the never-bound rows' in d and '- Still TRACES: link — a bound native row' not in d
assert cs['CS11']['boundStoredConnectionExistingPath'] is True and cs['CS11']['boundNoStoredConnectionFirstLinkFlow'] is True and cs['CS11']['boundOtherTraceWithoutStoredConnectionFirstLinkFlow'] is True and cs['CS11']['connectionInferredFromBindingCount']==0 and cs['CS11']['consentedNotLinkedRulesConsultedOnBoundRowCount']==0
# S2 round 2: login residue is neutral ONLY paired and exact; first consent on this phone stays a trace until measured.
lr=cn['loginResidue']
assert 'ONLY under the consentedNotLinked condition' in lr['condition'] and all(lr[k]['with'] for k in ['authAuthority','authPreparation','ingestStatus','ownershipUpload','diagnosticsRetry','workLogOwner','controlRows'])
assert 'last_completed_descriptor {kind login' in lr['authAuthority']['exact'] and 'logout' in lr['authAuthority']['trace']
assert lr['ownershipUpload']['exact']['ownership_upload:<hex64>'].startswith('{state allowed') and 'blocked' in lr['ownershipUpload']['trace']
assert 'BOUND' in lr['controlRows']['with'] and 'personal_destructive' in lr['controlRows']['trace']
assert 'community-diagnostics-retry-v2 is neutral ONLY under' in _iv['nativeWork']['rule']
assert lr['v275Sources'] and all(x.startswith('V275:') for x in lr['v275Sources'])
assert cn['firstConsentOnThisPhone']['status'].startswith('NOT_RUN') and cn['firstConsentOnThisPhone']['decision'].startswith('NOT included')
assert _iv['consumedCallback']['key']=='secure:community_consumed_callback_v1' and 'deleted when the Kakao callback is consumed' in _iv['pendingLogin']['measured']
_src={x['id']:x for x in c['sources']}
assert 'ownership_upload:<hex64>' in _src['meta.access']['locator'] and 'loginResidue.authAuthority' in _src['sql.auth_authority']['neutral']
assert 'loginResidue.ingestStatus' in _src['meta.capture_processing']['neutral'] and 'BOUND (R1) ledger only' in _src['native.original_control_rows']['neutral']
assert 'EMPTY community_attestation directory' in _src['native.sequence_inventory']['neutral'] and 'intakeValueRules.consumedCallback' in _src['secure.consumed_callback']['neutral']
for k in ['CS21','CS31']: assert cs[k]['acceptedWithMeasuredLoginResidue'] is True
for k in ['CS22','CS32']:
    for f in ['acceptedWithNonLoginAuthorityCount','acceptedWithOwnershipControlNotInitialCount','acceptedWithUnpairedLoginResidueCount','acceptedWithFirstConsentAttestationCount']: assert cs[k][f]==0,(k,f)
assert '(S2 round 2, S20 measured after Kakao login' in d and 'NOT_RUN and NOT included: a consent submitted on THIS phone' in d
# Review 8: R8-1 restart-cleared control rows, R8-3 consumer, R8-4b never-bound NOT_RUN, R8-5 setup_progress shape, first-consent criteria.
assert 'either ABSENT' in lr['controlRows']['exact'] and 'CampaignLedger.kt:66' in lr['controlRows']['exact'] and 'barrierGeneration >= the barrier row count' in lr['controlRows']['exact']
assert 'ready(), CampaignLedger.kt:369' in lr['controlRows']['note'] and not any(x.endswith('CampaignLedger.kt:442') for x in lr['v275Sources'])
assert 'No new reader' in cn['boundRow']['consumer'] and 'by the stored connection alone' in cn['boundRow']['consumer'] and 'first-link flow' in cn['boundRow']['consumer'] and 'No new user-facing text' in cn['boundRow']['consumer'] and 'No runtime reader consults consentedNotLinked' in cn['boundRow']['effectThisRelease']
assert cs['CS11']['boundNoStoredConnectionFirstLinkAfterRestart'] is True and cs['CS11']['alreadySharingNoticeWithoutStoredConnectionCount']==0 and cs['CS11']['connectionReusedWithoutStoredConnectionCount']==0
assert cn['neverBoundRow']['status']=='NOT_RUN' and '(R8-4b) D252 values on a never-bound' in d
assert 'exactly four items [stage, reason, mode, client]' in cn['setupProgressShape']['last'] and '(R8-5) whose value is exactly the four-item array' in d
assert len([x for x in cn['firstConsentOnThisPhone']['admissionCriteria'] if x[0].isdigit()])==5 and 'Admission rules fixed now (never-bound only' in d and cn['firstConsentOnThisPhone']['values'] is None and 'never-bound only' in cn['firstConsentOnThisPhone']['status'] and '(R9-1) On a bound' in d
# D249 intake: prefs.shared_access reads exactly the shared keys whose trace axis is positive/positive_owner/value.
pa=srcs['prefs.shared_access']['locator']
tokens={t.strip().split(' ')[0].rstrip('*') for part in pa.replace('prefs:','').replace('(D249)','').split(';') for t in part.split(',') if t.strip()}
traced={e['key'] for e in pk['flutterKeys'] if e['class']=='shared' and e.get('intakeTrace') in ('positive','positive_owner','value')}
assert tokens==traced, (sorted(tokens^traced))
assert all(e.get('intakeTrace') in ('positive','positive_owner','value','neutral') for e in pk['flutterKeys'] if e['class']=='shared')
assert 'sharing_selected_v1' not in tokens and 'community_bootstrap_failure' not in tokens  # own first selection / own bootstrap: neutral
# D250: gate markers judged by value; only cited v2.7.5 values are neutral.
iv=a['intakeValueRules']
assert iv['decision']=='D250+D251+D252' and set(iv['appliesTo'])=={'D228','D244','D246'}
assert iv['gateCache']['neutralStates']==['mode_unselected','kakao_required','demo_mode'] and iv['gateCache']['owner'] is None and iv['gateCache']['last_success_at'] is None
assert iv['denial']['neutralValues']==['kakao_required'] and 'same decimal integer' in iv['denial']['pair']
assert iv['context']['neutralInactiveReasons']==['mode_unselected','demo_mode','gate:kakao_required'] and len(iv['context']['identityColumns'])==10
assert all(x.startswith('U:lib/') for k in ['gateCache','denial','context'] for x in iv[k]['v275Sources'])
for e in pk['flutterKeys']:
    if e['key'] in ('community_gate_cache_v1','community_access_revision_v1'): assert e['intakeTrace']=='value'
assert cs['CS21']['acceptedWithOnlyGateMarkers'] is True and cs['CS31']['acceptedWithOnlyGateMarkers'] is True
for k in ['CS22','CS32']:
    assert cs[k]['acceptedWithUseGateValueCount']==0 and cs[k]['acceptedWithUnknownGateValueCount']==0 and cs[k]['acceptedWithRevisionPairMismatchCount']==0
assert cs['CS23']['acceptedWithGateMarkerReadFailureCount']==0 and cs['CS34']['acceptedWithGateMarkerReadFailureCount']==0
assert '### 5.0 D250' in d and 'bound ≠ linked/uploaded' in d and 'two independent axes' in d and 'STILL NOT RUN' in d
assert any('community_install.id.creation.json' in e['locator'] and '.unacknowledged-*' in e['reason'] for e in c['exclusions'])
# D251 (1): no undecided prefs entry remains; each user-action key decided shared with regeneration evidence (file:line@rev).
assert tb['prefsClassification']['decisionNeeded']==[] and not any(e['class']=='decision_needed' for e in pk['flutterKeys']+pk['nativePrefsFiles']+pk['unresolvedSites'])
for e in pk['flutterKeys']:
    if e['key'].startswith('user_action') or e['key']=='work_log_writer_failure':
        assert e['class']=='shared' and 'D251' in e['reason'] and '@30ad44d6' in e['reason'] or e['key']=='user_action_alert', e['key']
assert [x for x in pk['nativePrefsFiles'] if x['file']=='UserActionPublication'][0]['class']=='shared'
# D251 (2): native app-start work judged by value; executed runs, other tasks, unknown values and read failures stay traces.
nw=iv['nativeWork']
assert nw['decision']=='D251' and nw['workdbUniqueNames']==['community-status-check-v3','community-diagnostics-periodic-v1','community-diagnostics-v1']
assert nw['traceRunOutcomes']==['executed'] and 'executed' not in nw['neutralRunOutcomes']
assert nw['neutralExact']['definition:community-status-check-v3']=='fixed-entry-v1|community-status-check-v3|900000|0|false'
assert all(x.startswith('V275:') for x in nw['v275Sources']) and any('CommunityBackgroundWorker.kt:133' in x for x in nw['v275Sources'])
assert 'D251' in srcs['native.shared_work']['positive'] and 'D251' in srcs['native.shared_work']['neutral']
assert any(e['locator'].startswith('community.meta:last_status_work_at') for e in c['exclusions'])
assert cs['CS21']['acceptedWithOnlyAppStartNativeWork'] is True and cs['CS31']['acceptedWithOnlyAppStartNativeWork'] is True
for k in ['CS22','CS32']:
    assert cs[k]['acceptedWithExecutedRunCount']==0 and cs[k]['acceptedWithUnknownNativeTaskCount']==0
assert cs['CS23']['acceptedWithNativeWorkReadFailureCount']==0 and cs['CS34']['acceptedWithNativeWorkReadFailureCount']==0
assert '(D251) The same value rule applies to native shared work state' in d
assert spk['file']=='shared_prefs/FlutterSharedPreferences.xml' and spk['storedKeyPrefix']=='flutter.'
e26=cs['CS26']
assert e26['fileQuarantineCount']==0 and e26['sharedPrefsKeysQuarantinedThenReset'] is True
assert e26['personalPrefsKeysChangedCount']==0 and e26['oldProcessingIdentityReusedCount']==0 and 'quarantineCount' not in e26
assert 'D248' in [r for r in v['cases'] if r['id']=='CS26'][0]['correction']
assert '(D248, optlink-4.9.1)' in d and 'personal prefs keys are never counted, quarantined or reset' in d and 'the earlier expectation' in d
print('PASS optlink-4.9 creation-scope assets:34 vertical specifications;actual runtime NOT_RUN')
