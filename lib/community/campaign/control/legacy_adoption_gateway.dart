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
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart' show DatabaseStorage;

import '../../auth/bootstrap_first_bind.dart';
import '../../creation_scope_record.dart';
import '../../diagnostics/runtime_diagnostics.dart';
import 'control_recovery_types.dart';
import 'creation_activation.dart';
import 'control_v2_codec.dart';
import 'control_v2_transport.dart';
import 'legacy_adoption.dart';
import 'legacy_recovery_approval.dart';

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
/// intake digest of the original readings (legacyRow, native 4 keys, OWNER 10 keys + incarnation, F6 evidence)
/// and the reported read set, plus the SQL v2 adoption receipt, and returns D (the record's dbUuid, written as
/// meta.db_incarnation in the same transaction; D246 keeps [LegacyAdoptionAccepted.keptDbUuid]).
/// [legacyRow], [native], [owner] and [transfer] are exactly the values the judgment was made from (never
/// re-read); E5 (D268): [legacyRow] is native's observation as given, `none` included.
abstract interface class LegacyAdoptionRecorder {
  Future<String> recordAdoption({
    required String logicalStore,
    required LegacyAdoptionAccepted accepted,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake native,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
  });
}

abstract interface class GuardedLegacyPublication {
  Future<void> finishGuardedPublication({
    required String logicalStore,
    required OwnerLegacyIntakeSource owner,
    required LegacyTransferEvidenceSource transfer,
  });
}

abstract interface class GuardedD370AliasPublication {
  Future<bool> hasPendingD370Alias(String logicalStore);

  Future<String> recordD370Alias({
    required String logicalStore,
    required NativeLegacyRow legacyRow,
    required NativeRecoveryIntake original,
    required OwnerLegacyIntake owner,
    required LegacyTransferEvidence transfer,
    required ControlV2Transport transport,
  });
}

Future<void> _finishGuardedPublication(
  LegacyAdoptionRecorder recorder,
  String logicalStore,
  OwnerLegacyIntakeSource owner,
  LegacyTransferEvidenceSource transfer,
) async {
  if (recorder is GuardedLegacyPublication) {
    await (recorder as GuardedLegacyPublication).finishGuardedPublication(
      logicalStore: logicalStore,
      owner: owner,
      transfer: transfer,
    );
  }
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
/// [opening] is native's first answer for this store ([openNativeLedger], status → observe). E5 (D268): the
/// never-bound condition is native's own current answer — an opened ledger without `boundDbUuid`, or the
/// BootstrapRequired refusal with a plan awaiting the source — never a fingerprint proof read by Dart; native's
/// legacy-row observation only labels the OWNER record origin.
Future<String> adoptLegacyStore({
  required NativeOpening opening,
  required String logicalStore,
  required NativeLegacyIntakeSource native,
  required OwnerLegacyIntakeSource owner,
  required LegacyTransferEvidenceSource transfer,
  required LegacyAdoptionRecorder recorder,
}) async {
  if (Platform.isAndroid) {
    logicalStore = await CreationScopeRecord.canonicalizeOwnerDb(logicalStore);
  }
  final NativeLegacyRow legacyRow;
  switch (opening) {
    case NativeLedgerOpened(:final status):
      final row = NativeLegacyRow.fromNativeStatus(status);
      if (status['boundDbUuid'] != null) {
        // A bound ledger is R1 ExistingVerified, never a legacy adoption.
        throw const CreationActivationRefused('native_already_bound');
      }
      legacyRow = row;
    case NativeAdoptionRequired(:final observation):
      if (observation.phase != ControlRecoveryPhase.awaitingSource) {
        // With no OWNER record yet, native can only be waiting for the first source step.
        throw const CreationActivationRefused('legacy_recovery_out_of_phase');
      }
      legacyRow =
          observation.origin == ControlRecoveryOrigin.legacyEmptyException
          ? NativeLegacyRow.v275NeverBound
          : NativeLegacyRow.none;
    case NativeControlRecoveryRequired():
      // A damaged control-only family keeps its bound continuity: it is never a legacy adoption (D221 §2.3).
      throw const CreationActivationRefused('legacy_recovery_control_only');
  }
  // Every reading is taken before any own adoption change.
  final originalTransfer = await transfer.read(logicalStore);
  final ownerIntake = await owner.read(logicalStore);
  final transferEvidence = ownerIntake.ownerEvidence == null
      ? originalTransfer
      : LegacyTransferEvidence(
          judgment: originalTransfer.judgment,
          quarantine: originalTransfer.quarantine,
          recheck: () => transfer.read(logicalStore),
        );
  final nativeIntake = await native.read();
  final observedSource = native is ObservedNativeLegacyIntake ? native : null;
  final guarded = recorder is GuardedD370AliasPublication
      ? recorder as GuardedD370AliasPublication
      : null;
  final activeOwner =
      (!Platform.isIOS && DatabaseStorage.platform.coordinated) &&
      ownerIntake.sameAndroidOwner == true &&
      ownerIntake.ownerEvidence != null;
  if (ownerIntake.reconfirmationOnly) {
    if (observedSource == null || guarded == null || !activeOwner ||
        transferEvidence.judgment != LegacyTransferJudgment.notTransferred ||
        transferEvidence.quarantine is! NoQuarantineManifest ||
        nativeIntake.version != 1 ||
        nativeIntake.reads['activationTrace'] != RecoveryIntakeReadStatus.malformed ||
        nativeIntake.reads.entries.any((entry) => entry.key != 'activationTrace' &&
            entry.value != RecoveryIntakeReadStatus.absent)) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    return guarded.recordD370Alias(
      logicalStore: logicalStore, legacyRow: legacyRow, original: nativeIntake,
      owner: ownerIntake, transfer: transferEvidence,
      transport: observedSource._transport,
    );
  }
  final producer = activeOwner
      ? await observedSource?._transport.readPinnedD370ProducerIntake()
      : null;
  final effective = producer ?? nativeIntake;
  final judgment = judgeLegacyAdoption(
    legacyRow: legacyRow,
    native: effective,
    owner: ownerIntake,
    transfer: transferEvidence,
  );
  if (observedSource != null &&
      guarded != null &&
      activeOwner &&
      transferEvidence.judgment == LegacyTransferJudgment.notTransferred &&
      transferEvidence.quarantine is! QuarantineInProgress &&
      (await guarded.hasPendingD370Alias(logicalStore) ||
          (producer == null &&
              judgment is LegacyAdoptionRejected &&
              judgment.source == 'activationTrace' &&
              judgment.status == RecoveryIntakeReadStatus.malformed))) {
    return guarded.recordD370Alias(
      logicalStore: logicalStore,
      legacyRow: legacyRow,
      original: nativeIntake,
      owner: ownerIntake,
      transfer: transferEvidence,
      transport: observedSource._transport,
    );
  }
  if (judgment is! LegacyAdoptionAccepted) {
    if (judgment is LegacyAdoptionRejected &&
        judgment.status == RecoveryIntakeReadStatus.malformed) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: 'legacy_adoption_input_malformed',
        target: 'legacy_input_${judgment.input.name}',
        phase: judgment.source,
      );
    }
    throw CreationActivationRefused(legacyAdoptionRefusalReason(judgment));
  }
  final d = await recorder.recordAdoption(
    logicalStore: logicalStore,
    accepted: judgment,
    legacyRow: legacyRow,
    native: effective,
    owner: ownerIntake,
    transfer: transferEvidence,
  );
  final kept = judgment.keptDbUuid;
  if (kept != null && d != kept) {
    // D246 keeps D; a recorder that returns another UUID did not record this adoption.
    throw const CreationActivationRefused('creation_db_mismatch');
  }
  return d;
}

/// The first native observation of a store (Kotlin D265 table, gateway order status → observe).
sealed class NativeOpening {
  const NativeOpening();
}

/// Native opened the ledger: ordinary status (new install, bound ledger, or an adoption native already
/// approved).
final class NativeLedgerOpened extends NativeOpening {
  const NativeLedgerOpened(this.status);
  final Map<String, Object?> status;
}

/// Native refused ordinary use with BootstrapRequired: a never-bound legacy control family whose adoption is
/// not approved yet. [observation] is the recoverControl observe taken right after, carrying the retained plan
/// (awaiting_source / awaiting_pending) and the pinned original intake.
final class NativeAdoptionRequired extends NativeOpening {
  const NativeAdoptionRequired(this.observation);
  final ControlRecoveryReply observation;
}

/// D221 (RECOVERY-PLAN v2 §1.1, §7.5): native refused ordinary use with BootstrapRequired because the control
/// family is damaged but its continuity row is readable (control-only). [observation] is the observe reply
/// whose plan has origin `verified_control_only`; only the Dart private source may answer it, never the
/// legacy adoption judgment.
final class NativeControlRecoveryRequired extends NativeOpening {
  NativeControlRecoveryRequired(this.observation) {
    if (observation.state != ControlRecoveryState.recovering ||
        observation.origin != ControlRecoveryOrigin.verifiedControlOnly) {
      throw ArgumentError.value(observation, 'observation');
    }
  }
  final ControlRecoveryReply observation;
}

/// The opening for a recovering observation, by the plan's native origin (D221 §2.3 router):
/// `legacy_empty_exception_D228` and `none` (the D228 empty family before its first source) stay the legacy
/// adoption exactly as before; `verified_control_only` goes to the control-only source; an origin no Android
/// Dart workflow answers (`original_creation`, `deferred_ios`) is a typed refusal — nothing is judged, recorded
/// or notified. A non-recovering observation after BootstrapRequired is a protocol error.
NativeOpening nativeOpeningForObservation(ControlRecoveryReply observation) {
  if (observation.state != ControlRecoveryState.recovering) {
    throw const ControlV2ProtocolError('bootstrap_required_without_plan');
  }
  return switch (observation.origin) {
    ControlRecoveryOrigin.none ||
    ControlRecoveryOrigin.legacyEmptyException => NativeAdoptionRequired(
      observation,
    ),
    ControlRecoveryOrigin.verifiedControlOnly =>
      NativeControlRecoveryRequired(observation),
    ControlRecoveryOrigin.originalCreation ||
    ControlRecoveryOrigin.deferredIos => throw const CreationActivationRefused(
      'recovery_origin_unsupported',
    ),
  };
}

/// Status first; BootstrapRequired is native's routing answer for a never-bound legacy family or a damaged
/// control-only family, not a failure, so the gateway turns to observe and routes by the plan's origin
/// ([nativeOpeningForObservation]). Every other native error propagates unchanged. Native that refuses with
/// BootstrapRequired must report the plan it is waiting on; an observation without one is a protocol error.
Future<NativeOpening> openNativeLedger(ControlV2Transport transport) async {
  try {
    return NativeLedgerOpened(await transport.status());
  } on ControlV2NativeError catch (error) {
    if (error.code != 'BootstrapRequired') rethrow;
  }
  return nativeOpeningForObservation(await transport.observeRecovery());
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

/// Native approval of a recorded adoption (E8, D271): sourceVerified(eligible_input) while native awaits the
/// source, then pendingResolved(published). A resumed plan already past the source step continues with
/// pendingResolved. Native verifies every value; anything but recovered/approved is not an approval.
Future<void> approveLegacyAdoption({
  required ControlV2Transport transport,
  required ControlRecoveryReply observation,
  required LegacyRecoverySource source,
}) async {
  var latest = observation;
  if (latest.phase == ControlRecoveryPhase.awaitingSource) {
    latest = await transport.resolveLegacyRecovery(
      LegacyRecoveryStep.sourceVerified,
      latest: latest,
      source: source,
    );
  }
  if (latest.state != ControlRecoveryState.recovering ||
      latest.phase != ControlRecoveryPhase.awaitingPending) {
    throw const ControlV2ProtocolError('legacy_recovery_unexpected_phase');
  }
  final done = await transport.resolveLegacyRecovery(
    LegacyRecoveryStep.pendingResolved,
    latest: latest,
    source: source,
  );
  if (done.state != ControlRecoveryState.recovered ||
      done.phase != ControlRecoveryPhase.approved) {
    throw const ControlV2ProtocolError('legacy_recovery_not_approved');
  }
}

Future<bool> _hasPendingD370Alias(
  LegacyAdoptionRecorder recorder,
  String logicalStore,
) async =>
    recorder is GuardedD370AliasPublication &&
    await (recorder as GuardedD370AliasPublication).hasPendingD370Alias(
      logicalStore,
    );

/// An interrupted adoption: the record slot exists but its SQL receipt is not committed yet. The recorder
/// resumes that same slot; a committed adoption is never re-judged (its own writes would change the readings).
bool _adoptionPending(CreationIdentityRead current) =>
    current is CreationIdentityAbsent ||
    (current is CreationIdentityMalformed &&
        current.reason == 'creation_receipt_absent');

/// The ordinary bootstrap's store step for a never-bound ledger that native opened ([nativeStatus], the status
/// read before the bootstrap): a store with no creation record (a pre-4.9 DB) is adopted first (judgment →
/// OWNER record PUBLISHED, D written as meta.db_incarnation), so the bootstrap reads that D and
/// [ActivationFirstBind] activates the record. A store with a creation record (genesis or an approved adoption)
/// needs nothing here.
Future<void> adoptUnrecordedStore({
  required Map<String, Object?> nativeStatus,
  required String logicalStore,
  required CreationIdentityReader identity,
  required NativeLegacyIntakeSource native,
  required OwnerLegacyIntakeSource owner,
  required LegacyTransferEvidenceSource transfer,
  required LegacyAdoptionRecorder recorder,
}) async {
  if (Platform.isAndroid) {
    logicalStore = await CreationScopeRecord.canonicalizeOwnerDb(logicalStore);
  }
  if (nativeStatus['boundDbUuid'] == null) {
    await _finishGuardedPublication(recorder, logicalStore, owner, transfer);
  }
  if (!_adoptionPending(await identity.readCurrent()) &&
      !await _hasPendingD370Alias(recorder, logicalStore)) {
    return;
  }
  await adoptLegacyStore(
    opening: NativeLedgerOpened(nativeStatus),
    logicalStore: logicalStore,
    native: native,
    owner: owner,
    transfer: transfer,
    recorder: recorder,
  );
}

/// Native refused ordinary status with BootstrapRequired: a never-bound legacy family waits for adoption
/// approval (Kotlin D265 table). The store is adopted if it is not recorded yet, then the recorded adoption is
/// approved (sourceVerified → pendingResolved(published), E8). Native then opens ordinary use, and the ordinary
/// bootstrap activates the record and makes the first bind. [observation] is the observe reply the caller
/// already routed with [nativeOpeningForObservation] (D221 §2.3); without it this observes once itself.
Future<void> approveHeldLegacyStore({
  ControlRecoveryReply? observation,
  required ControlV2Transport transport,
  required String logicalStore,
  required String? scopeRoot,
  required CreationIdentityReader identity,
  required NativeLegacyIntakeSource native,
  required OwnerLegacyIntakeSource owner,
  required LegacyTransferEvidenceSource transfer,
  required LegacyAdoptionRecorder recorder,
  required String Function() newId,
}) async {
  if (Platform.isAndroid) {
    logicalStore = await CreationScopeRecord.canonicalizeOwnerDb(logicalStore);
  }
  final opening = nativeOpeningForObservation(
    observation ?? await transport.observeRecovery(),
  );
  if (opening is! NativeAdoptionRequired) {
    // D221 §2.3: the caller routes a control-only plan to its source; it never reaches the adoption.
    throw const CreationActivationRefused('legacy_recovery_control_only');
  }
  await _finishGuardedPublication(recorder, logicalStore, owner, transfer);
  final current = await identity.readCurrent();
  if (_adoptionPending(current) ||
      await _hasPendingD370Alias(recorder, logicalStore)) {
    await adoptLegacyStore(
      opening: opening,
      logicalStore: logicalStore,
      native: native,
      owner: owner,
      transfer: transfer,
      recorder: recorder,
    );
  } else if (current is CreationIdentityMalformed) {
    throw CreationActivationRefused(current.reason);
  } else if (current is CreationIdentityUnreadable) {
    throw const CreationActivationRefused('creation_unreadable');
  }
  final source = await readLegacyRecoverySource(
    logicalStore: logicalStore,
    scopeRoot: scopeRoot,
    sourceRevision: newId(),
  );
  Future<void> approve() => approveLegacyAdoption(
    transport: transport,
    observation: opening.observation,
    source: source,
  );
  if (source.aliasOwnerDigest case final digest?) {
    final current = await owner.read(logicalStore);
    final evidence = current.ownerEvidence;
    if (evidence == null ||
        current.sameAndroidOwner != true ||
        evidence.digest != digest ||
        current.incarnation != source.dbUuid) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
    await evidence.protect(() async {
      await evidence.verify();
      final f6 = await transfer.read(logicalStore);
      if (f6.judgment != LegacyTransferJudgment.notTransferred ||
          f6.quarantine is QuarantineInProgress) {
        throw const CreationActivationRefused('creation_binding_mismatch');
      }
      await approve();
    });
  } else {
    await approve();
  }
}
