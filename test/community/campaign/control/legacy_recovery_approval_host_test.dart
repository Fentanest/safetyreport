// D265 native approval of a legacy adoption on the actual Android-channel host (real CampaignControl plugin,
// Kotlin legacy-adoption lane b47a0763). An empty control file is the D228 input: native refuses ordinary use
// with BootstrapRequired until recoverControl sourceVerified(eligible_input) → pendingResolved(published, E8)
// approves it (observe plans it directly). These tests prove the Dart client sends exactly what native verifies (ids passed through, the
// intake record digest native recomputes, the same identity across steps) and that a refusal stays a refusal.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/legacy_recovery_approval.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

import '../../../support/auth_product_host_fixture.dart';

const _intakeKeys = [
  'canonicalUuid',
  'personalAccountChangePhase',
  'personalAccountChangePending',
  'sharedJournal',
  'sharedReceipt',
  'sharedContext',
  'sharedAuthAuthority',
  'sharedAccessEvidence',
  'exchangeHistory',
  'recoveryHistory',
  'creatorReceipt',
  'activationTrace',
  'currentGenerationTrace',
  'nativeValidControlRow',
];

Map<String, Object?> _absentReadSet() => {
  'version': 1,
  'reads': {for (final key in _intakeKeys) key: 'absent'},
};

LegacyRecoverySource _source({String? dbUuid, String? adoptionOperationId}) =>
    LegacyRecoverySource(
      legacyIntakeId: controlV2NewNonce(),
      adoptionOperationId: adoptionOperationId ?? controlV2NewNonce(),
      creationScopeId: controlV2NewNonce(),
      dbUuid: dbUuid ?? controlV2NewNonce(),
      intakeReadSet: _absentReadSet(),
      sourceRevision: controlV2NewNonce(),
    );

void main() {
  setUp(OwnershipBroker.resetEngineForTest);
  // A fresh host process per case, booted outside the case's 30 s window (see PrebootedAndroidChannelHosts).
  final hosts = PrebootedAndroidChannelHosts.register();

  /// A host whose noBackupFilesDir holds a 0-byte campaign_control_v1.db before the first native call.
  Future<AuthProductHostFixture> emptyControlFileHost() async {
    final fixture = await hosts.take();
    addTearDown(fixture.dispose);
    File(
      '${fixture.host.directory.path}/campaign_control_v1.db',
    ).writeAsBytesSync(const []);
    return fixture;
  }

  /// observe plans the empty control file directly (Kotlin table: observe → sourceVerified → pendingResolved).
  Future<ControlRecoveryReply> planned(ControlV2Transport transport) async {
    final observation = await transport.observeRecovery();
    expect(observation.state, ControlRecoveryState.recovering);
    expect(observation.phase, ControlRecoveryPhase.awaitingSource);
    expect(observation.nativeIntake!.reads.values.toSet(), {
      RecoveryIntakeReadStatus.absent,
    });
    return observation;
  }

  test(
    'empty control file: observe → sourceVerified → pendingResolved approves, then ordinary status opens',
    () async {
      final fixture = await emptyControlFileHost();
      final transport = fixture.client.transport;
      final observed = await planned(transport);
      final source = _source();
      final verified = await transport.resolveLegacyRecovery(
        LegacyRecoveryStep.sourceVerified,
        latest: observed,
        source: source,
      );
      expect(verified.state, ControlRecoveryState.recovering);
      expect(verified.phase, ControlRecoveryPhase.awaitingPending);
      expect(verified.origin, ControlRecoveryOrigin.legacyEmptyException);
      expect(verified.recoveryId, observed.recoveryId);
      expect(verified.candidateEpoch, observed.candidateEpoch);
      final resolved = await transport.resolveLegacyRecovery(
        LegacyRecoveryStep.pendingResolved,
        latest: verified,
        source: source,
      );
      expect(resolved.state, ControlRecoveryState.recovered);
      expect(resolved.phase, ControlRecoveryPhase.approved);
      final status = await transport.status();
      expect(status['boundDbUuid'], isNull, reason: 'approved, not yet bound');
    },
  );

  test(
    'a changed adoption identity at pendingResolved is refused and nothing is approved',
    () async {
      final fixture = await emptyControlFileHost();
      final transport = fixture.client.transport;
      final observed = await planned(transport);
      final source = _source();
      final verified = await transport.resolveLegacyRecovery(
        LegacyRecoveryStep.sourceVerified,
        latest: observed,
        source: source,
      );
      final changed = LegacyRecoverySource(
        legacyIntakeId: source.legacyIntakeId,
        adoptionOperationId: controlV2NewNonce(),
        creationScopeId: source.creationScopeId,
        dbUuid: source.dbUuid,
        intakeReadSet: source.intakeReadSet,
        sourceRevision: source.sourceRevision,
      );
      await expectLater(
        transport.resolveLegacyRecovery(
          LegacyRecoveryStep.pendingResolved,
          latest: verified,
          source: changed,
        ),
        throwsA(
          isA<ControlV2NativeError>().having(
            (e) => e.code,
            'code',
            'CompletionMismatch',
          ),
        ),
      );
      final still = await transport.observeRecovery();
      expect(still.state, ControlRecoveryState.recovering);
      expect(
        still.phase,
        ControlRecoveryPhase.awaitingPending,
        reason: 'a refused step never approves',
      );
    },
  );

  test(
    'a step that does not answer the native phase is never sent',
    () async {
      final fixture = await emptyControlFileHost();
      final transport = fixture.client.transport;
      final observed = await planned(transport);
      final sent = <String>[];
      fixture.beforeCall = (method, args) => sent.add(method);
      await expectLater(
        transport.resolveLegacyRecovery(
          LegacyRecoveryStep.pendingResolved,
          latest: observed,
          source: _source(),
        ),
        throwsArgumentError,
      );
      expect(sent, isEmpty);
    },
  );
}
