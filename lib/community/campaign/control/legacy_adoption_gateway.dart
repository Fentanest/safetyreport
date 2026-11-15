// optlink-4.9 CREATION-SCOPE §5 (D228/D244/D246, D265): adoption of a pre-4.9 community store that has no
// creation record. The judgment (judgeLegacyAdoption) reads only ORIGINAL readings — native status.legacyRow,
// the native 4-key intake from recoverControl observe, OWNER's 10 raw reads and F6 transfer evidence — and all
// of them are read BEFORE any own adoption change (§5 "Keep original intake before own adoption changes"). An
// accepted input goes to OWNER's recorder, which creates the FIRST record slot with the route's origin and the
// SQL v2 adoption receipt and returns D (D246 keeps the incarnation; D228/D244 mint D with the receipt). The
// gateway then activates that record through the ordinary ActivationFirstBind path. Anything else is a typed
// refusal: nothing is recorded, nothing is bound.
//
// CONTROL owns only this ordering. The reads and the recorder are ports implemented by their owners
// (native intake: Kotlin via recoverControl observe; OWNER intake and recorder: OWNER; transfer evidence: F6).
import 'control_recovery_types.dart';
import 'creation_activation.dart';
import 'control_v2_transport.dart';
import 'legacy_adoption.dart';

/// Native 4-key original intake (Kotlin): the immutable first-open audit returned by recoverControl observe.
abstract interface class NativeLegacyIntakeSource {
  /// Throws when native has no original inspection (never reported as absent).
  Future<NativeRecoveryIntake> read();
}

/// OWNER's 10 raw intake reads (incl. the raw meta.db_incarnation value) for [logicalStore].
abstract interface class OwnerLegacyIntakeSource {
  Future<OwnerLegacyIntake> read(String logicalStore);
}

/// F6 transfer judgment and quarantine manifests for [logicalStore].
abstract interface class LegacyTransferEvidenceSource {
  Future<LegacyTransferEvidence> read(String logicalStore);
}

/// OWNER: creates the FIRST creation record slot for [logicalStore] with the route's origin
/// (legacy_empty_exception / legacy_never_bound_row_D244 / legacy_never_bound_incarnation_D246), bound to the
/// reported intake read set, plus the SQL v2 adoption receipt, and returns D (the record's dbUuid, written as
/// meta.db_incarnation in the same transaction; D246 keeps [LegacyAdoptionAccepted.keptDbUuid]).
abstract interface class LegacyAdoptionRecorder {
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
  });
}

/// The refusal reason for a judgment that is not an accepted adoption (port vocabulary; diagnostics allowlist).
String legacyAdoptionRefusalReason(LegacyAdoptionJudgment judgment) =>
    switch (judgment) {
      LegacyAdoptionAccepted() => throw ArgumentError.value(judgment),
      LegacyAdoptionNotApplicable(:final block) => switch (block) {
        LegacyAdoptionBlock.transferred => 'legacy_transferred',
        LegacyAdoptionBlock.transferUnresolved => 'legacy_transfer_unresolved',
        LegacyAdoptionBlock.quarantineInProgress =>
          'legacy_quarantine_in_progress',
      },
      LegacyAdoptionRejected(:final status) => switch (status) {
        RecoveryIntakeReadStatus.present => 'legacy_trace_present',
        RecoveryIntakeReadStatus.unreadable => 'legacy_read_unreadable',
        RecoveryIntakeReadStatus.malformed => 'legacy_read_malformed',
        RecoveryIntakeReadStatus.absent => throw StateError(
          'absent is never a rejection',
        ),
      },
    };

/// Judges the original readings and, only when accepted, records the adoption. Returns D for the first bind.
/// [nativeStatus] is the original native status observation (observationReply) of a never-bound ledger.
Future<String> adoptLegacyStore({
  required Map<String, Object?> nativeStatus,
  required String logicalStore,
  required NativeLegacyIntakeSource native,
  required OwnerLegacyIntakeSource owner,
  required LegacyTransferEvidenceSource transfer,
  required LegacyAdoptionRecorder recorder,
}) async {
  final legacyRow = NativeLegacyRow.fromNativeStatus(nativeStatus);
  if (nativeStatus['boundDbUuid'] != null) {
    // A bound ledger is R1 ExistingVerified, never a legacy adoption.
    throw const CreationActivationRefused('native_already_bound');
  }
  // Every reading is taken before any own adoption change.
  final transferEvidence = await transfer.read(logicalStore);
  final ownerIntake = await owner.read(logicalStore);
  final nativeIntake = await native.read();
  final judgment = judgeLegacyAdoption(
    legacyRow: legacyRow,
    native: nativeIntake,
    owner: ownerIntake,
    transfer: transferEvidence,
  );
  if (judgment is! LegacyAdoptionAccepted) {
    throw CreationActivationRefused(legacyAdoptionRefusalReason(judgment));
  }
  final d = await recorder.recordAdoption(
    logicalStore: logicalStore,
    accepted: judgment,
  );
  final kept = judgment.keptDbUuid;
  if (kept != null && d != kept) {
    // D246 keeps D; a recorder that returns another UUID did not record this adoption.
    throw const CreationActivationRefused('creation_db_mismatch');
  }
  return d;
}

/// [NativeLegacyIntakeSource] from the original native observation: recoverControl observe after status
/// (native returns the immutable first-open audit, Kotlin D265 lane). No original inspection is a typed refusal,
/// never absence.
final class ObservedNativeLegacyIntake implements NativeLegacyIntakeSource {
  const ObservedNativeLegacyIntake(this._transport);
  final ControlV2Transport _transport;
  @override
  Future<NativeRecoveryIntake> read() async =>
      (await _transport.observeRecovery()).nativeIntake ??
      (throw const CreationActivationRefused(
        'legacy_native_intake_unavailable',
      ));
}
