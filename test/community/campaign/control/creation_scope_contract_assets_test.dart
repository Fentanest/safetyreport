import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('D241 scope assets bind actual inventory and preserve unresolved gates', () {
    const prefix = 'contracts/campaign-control-v2/';
    final catalog = jsonDecode(File('${prefix}intake-source-coverage.json').readAsStringSync()) as Map;
    final scope = catalog['creationScope49'] as Map;
    final vectors = jsonDecode(File('${prefix}creation-scope-fixtures.json').readAsStringSync()) as Map;
    expect(scope['revision'], 'optlink-4.9');
    expect(scope['decision'], 'D241');
    expect(sha256.convert(File('$prefix${scope['document']}').readAsBytesSync()).toString(), scope['documentSha256']);
    expect((catalog['sources'] as List).length, 68);
    expect(scope['remainingGates'], isNotEmpty);
    final cases = vectors['cases'] as List;
    expect(cases.map((c) => c['id']).toList(), [for (var i = 1; i <= 34; i++) 'CS${i.toString().padLeft(2, '0')}']);
    expect(cases.every((c) => c['android'] == 'ACTUAL_REQUIRED_NOT_RUN'), isTrue);
    expect(cases[6]['expect']['normalGrantBeforeBothActivatedCount'], 0);
    expect(cases[9]['expect']['unfixedPathApprovedD228Count'], 0);
    expect(cases[11]['expect']['callMutatingIdOrCheckedReadCount'], 0);
    expect(vectors['killsMutations'], hasLength(24));
    expect(vectors['killsMutations'], contains('shared_prefs_keys_reused_after_transfer'));
    expect(vectors['killsMutations'], contains('transferable_store_decides_transfer'));
    // RV-CREATION-SCOPE corrections (F1-F5, F10, 4.8 cross): values fixed, never weakened.
    Map<String, dynamic> e(String id) =>
        (cases.firstWhere((c) => c['id'] == id) as Map)['expect'] as Map<String, dynamic>;
    expect(e('CS14')['freshApprovalCountA'], 0);
    expect(e('CS15')['secondIdAllocatedCount'], 0);
    expect(e('CS16')['permanentFaultCount'], 0);
    expect(e('CS16')['validNeverBoundRowBindingWithoutRecordCount'], 0);
    expect(e('CS16')['v1ReceiptD228AdoptionCount'], 0);
    expect(e('CS15')['idMintedByOtherAllocatorTreatedAsHistoryCount'], 0);
    // D244: strict acceptance of a v2.7.5 never-bound row; any trace/read failure/bound trace rejects.
    expect(e('CS21')['originalRowDeletedOrOverwrittenCount'], 0);
    expect(e('CS22')['acceptedWithAnyTraceCount'], 0);
    expect(e('CS23')['acceptedWithReadFailureCount'], 0);
    expect(e('CS24')['acceptedWithBoundTraceCount'], 0);
    // F6/D245 runtime T: copied shared files are quarantined (never deleted/linked) and never read as input.
    expect(e('CS25')['quarantinedFamilyDeletedCount'], 0);
    expect(e('CS28')['absentFromReadFailureCount'], 0);
    expect(e('CS29')['doubleGenesisCount'], 0);
    expect(e('CS30')['routedTo'], 'D244');
    // optlink-4.9.1 D247: only non-transferable stores decide T2(a); copied native shared prefs are quarantined.
    expect(e('CS25')['transferredInDetectedWithTransferredNativePrefs'], isTrue);
    expect(e('CS25')['transferredNativePrefsQuarantinedThenReset'], isTrue);
    final boundary = scope['transferBoundary'] as Map;
    expect(boundary['decision'], 'D247+D248');
    // D248: transferred shared prefs keys are new-install content; the key list is generated from the catalog.
    // D249: generated from the full-scan classification table (shared class), not only catalog prefs: sources.
    final table = File('${prefix}prefs-key-classification.json');
    expect(sha256.convert(table.readAsBytesSync()).toString(), (boundary['prefsClassification'] as Map)['sha256']);
    final classified = jsonDecode(table.readAsStringSync()) as Map;
    final derived = [
      for (final e in classified['flutterKeys'] as List)
        if (e['class'] == 'shared') {'key': e['key'], 'match': e['match']},
    ];
    expect((boundary['sharedPrefsKeys'] as Map)['keys'], derived);
    expect(derived.map((e) => e['key']), containsAll(['sharing_selected_v1', 'sharing_had_valid_consent_v1', 'community_processing_identity_v1']));
    // D250: gate markers judged by value; use values, unknown values and read failures stay traces.
    final values = scope['intakeValueRules'] as Map;
    expect((values['gateCache'] as Map)['neutralStates'], ['mode_unselected', 'kakao_required', 'demo_mode']);
    expect((values['denial'] as Map)['neutralValues'], ['kakao_required']);
    expect(e('CS21')['acceptedWithOnlyGateMarkers'], isTrue);
    expect(e('CS31')['acceptedWithOnlyGateMarkers'], isTrue);
    expect(e('CS22')['acceptedWithUseGateValueCount'], 0);
    expect(e('CS32')['acceptedWithUnknownGateValueCount'], 0);
    expect(e('CS34')['acceptedWithGateMarkerReadFailureCount'], 0);
    // D251: native app-start work judged by value; an executed run or unknown task stays a trace.
    final native = values['nativeWork'] as Map;
    expect(native['traceRunOutcomes'], ['executed']);
    expect(native['workdbUniqueNames'], ['community-status-check-v3', 'community-diagnostics-periodic-v1', 'community-diagnostics-v1']);
    expect(e('CS21')['acceptedWithOnlyAppStartNativeWork'], isTrue);
    expect(e('CS22')['acceptedWithExecutedRunCount'], 0);
    expect(e('CS32')['acceptedWithUnknownNativeTaskCount'], 0);
    expect((boundary['prefsClassification'] as Map)['decisionNeeded'], isEmpty);
    // Q1/Q3: no context row is a trace; this installation's own login/consent writes are expected transitions.
    expect('${(values['context'] as Map)['noRow']}', startsWith('TRACE'));
    expect(e('CS21')['ownAdoptionWritesReadAsTraceCount'], 0);
    expect(e('CS32')['acceptedAfterRevokeWithoutContextRowCount'], 0);
    // D252: consented-not-linked accepted strictly; link/upload/revoke/unknown/read failure still rejected.
    final consented = values['consentedNotLinked'] as Map;
    expect(consented['decision'], 'D252');
    expect(consented['traceLink'], contains('secure:community_connection_v1'));
    expect(e('CS21')['acceptedConsentedNotLinked'], isTrue);
    expect(e('CS22')['acceptedWithLinkTraceCount'], 0);
    expect(e('CS32')['acceptedWithUploadTraceCount'], 0);
    expect(e('CS34')['acceptedWithConsentHistoryReadFailureCount'], 0);
    // D257: a native binding alone is never a link trace; on the bound (R1) row D252 decides only consented-not-linked.
    expect(consented['appliesTo'], contains('R1'));
    expect((consented['traceLink'] as List).any((x) => '$x'.contains('boundDbUuid')), isFalse);
    expect(e('CS11')['connectionInferredFromBindingCount'], 0);
    expect(e('CS11')['consentedNotLinkedRulesConsultedOnBoundRowCount'], 0);
    // S2 round 2: the measured login residue is neutral only paired/exact; first consent on this phone is not included.
    final residue = consented['loginResidue'] as Map;
    expect('${residue['condition']}', contains('ONLY under the consentedNotLinked condition'));
    expect('${(residue['controlRows'] as Map)['with']}', contains('BOUND'));
    expect('${(consented['firstConsentOnThisPhone'] as Map)['decision']}', startsWith('NOT included'));
    expect(e('CS21')['acceptedWithMeasuredLoginResidue'], isTrue);
    expect(e('CS22')['acceptedWithNonLoginAuthorityCount'], 0);
    expect(e('CS32')['acceptedWithFirstConsentAttestationCount'], 0);
    // Review 8: control rows cleared by a v2.7.5 restart keep the bound user consented-not-linked (R8-1); the
    // consumer is the existing first-link flow with no already-sharing notice (R8-3); S1 needs a user action (R8-2).
    expect('${(residue['controlRows'] as Map)['exact']}', contains('either ABSENT'));
    // R9-1: on a bound row the path follows the stored connection alone.
    expect(e('CS11')['boundNoStoredConnectionFirstLinkAfterRestart'], isTrue);
    expect(e('CS11')['boundOtherTraceWithoutStoredConnectionFirstLinkFlow'], isTrue);
    expect(e('CS11')['boundStoredConnectionExistingPath'], isTrue);
    expect(e('CS11')['alreadySharingNoticeWithoutStoredConnectionCount'], 0);
    expect('${consented['serverOnlyConnection']}', contains('never by app start or a periodic check'));
    expect(e('CS21')['takeoverAtAppStartOrPeriodicCheckCount'], 0);
    expect((consented['neverBoundRow'] as Map)['status'], 'NOT_RUN');
    expect(e('CS26')['fileQuarantineCount'], 0);
    expect(e('CS26')['sharedPrefsKeysQuarantinedThenReset'], isTrue);
    expect(e('CS26')['personalPrefsKeysChangedCount'], 0);
    expect(e('CS26')['oldProcessingIdentityReusedCount'], 0);
    for (final item in boundary['decisive'] as List) {
      expect(item['storage'], 'noBackup');
      expect((item['paths'] as List).every((p) => '$p'.startsWith('no_backup/')), isTrue, reason: '${item['name']}');
    }
    final moved = {for (final item in boundary['transferredSharedNative'] as List) ...(item['paths'] as List)};
    expect(moved, containsAll(['shared_prefs/community_native_work.xml', 'shared_prefs/attestation_spike.xml']));
    // D246: only the v2.7.5-written incarnation is excluded; any trace/other origin/read failure rejects.
    expect(e('CS21')['nativeApprovalNoticePasses'], isTrue);
    expect(e('CS31')['newUuidMintedCount'], 0);
    expect(e('CS32')['acceptedWithAnyTraceCount'], 0);
    expect(e('CS33')['acceptedOtherOriginCount'], 0);
    expect(e('CS34')['acceptedWithReadFailureCount'], 0);
    expect(e('CS17')['firstBindCount'], 0);
    expect(e('CS18')['bindingRewrittenCount'], 0);
    expect(e('CS19')['programRefReplacedCount'], 0);
    expect(e('CS20')['successorWithoutAuthorityCount'], 0);
    expect((scope['remainingGates'] as List).any((g) => '$g'.contains('D2D')), isTrue);
  });
}
