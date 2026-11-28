// optlink-4.9 CREATION-SCOPE §5 D228 / §5.1 D244 / §5.2 D246 provenance
// judgment on the frozen 14-key intake read set. CONTROL combines readings it
// does not produce:
// - native's legacy-row observation (E5/D268: labels the OWNER record origin
//   only, never a precondition) and the native 4-key nativeIntakeReadSet, where
//   native itself already applies the D244 neutral rule to
//   nativeValidControlRow (catalog native.control_valid_row);
// - OWNER raw 10-key reads, including the raw `meta.db_incarnation` value;
// - F6 transfer/quarantine evidence (engine-orphan lane defines the manifest).
// It never turns a read failure, a missing reader or a caller bool into
// absence, and the wire kind stays legacy_empty_exception_D228 for all three
// routes; D244/D246 differ only in the OWNER record origin and kept D.
import 'legacy_producer_inventory.dart';
import 'd370_alias_evidence.dart';
import 'legacy_owner_scope.dart';
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';

/// Native's legacy-row observation (`status.legacyRow`, or before approval the observe plan origin).
/// [none] covers the optional field being absent or null. E5 (D268): it only labels the OWNER record
/// origin; it is never an acceptance precondition.
enum NativeLegacyRow {
  none,
  v275NeverBound;

  /// Only from the original native status observation (observationReply).
  static NativeLegacyRow fromNativeStatus(Map<String, Object?> status) {
    ControlV2Contract.instance.validate('observationReply', status);
    return switch (status['legacyRow']) {
      null => NativeLegacyRow.none,
      'v275_never_bound' => NativeLegacyRow.v275NeverBound,
      _ => throw const ControlV2ProtocolError('legacy_row'),
    };
  }
}

// The owner evidence is consumed by the existing recorder in the same operation.
/// OWNER raw readings for the ten OWNER read keys of intakeReadSet, plus the
/// raw canonical UUID value when canonicalUuid is present.
final class OwnerLegacyIntake {
  OwnerLegacyIntake({
    required Map<String, RecoveryIntakeReadStatus> reads,
    required this.incarnation,
    this.sameAndroidOwner,
    this.ownerEvidence,
    this.reconfirmationOnly = false,
    this.producerInventory = unreadableLegacyProducerInventory,
    Map<String, RecoveryIntakeReadStatus>? sameOwnerReads,
  }) : reads = Map.unmodifiable(reads),
       _sameOwnerReads = sameOwnerReads == null
           ? null
           : Map.unmodifiable(sameOwnerReads) {
    if (reads.keys.toSet().difference(_ownerKeys).isNotEmpty ||
        _ownerKeys.difference(reads.keys.toSet()).isNotEmpty ||
        (_sameOwnerReads != null &&
            (_sameOwnerReads.length != _ownerKeys.length ||
                !_ownerKeys.every(_sameOwnerReads.containsKey) ||
                _sameOwnerReads['canonicalUuid'] != reads['canonicalUuid']))) {
      throw const ControlV2ProtocolError('owner_intake_keys');
    }
    final present = reads['canonicalUuid'] == RecoveryIntakeReadStatus.present;
    if (present != (incarnation != null)) {
      throw const ControlV2ProtocolError('owner_incarnation_value');
    }
    if (incarnation != null) {
      ControlV2Contract.instance.validate('uuid', incarnation);
    }
  }
  final Map<String, RecoveryIntakeReadStatus> reads;
  final Map<String, RecoveryIntakeReadStatus>? _sameOwnerReads;

  /// The exact ten OWNER reads used by adoption, publication, and rechecks.
  Map<String, RecoveryIntakeReadStatus> get adoptionReads =>
      reconfirmationOnly ? reads : d370Reads;

  Map<String, RecoveryIntakeReadStatus> get d370Reads =>
      sameAndroidOwner == true ? _sameOwnerReads ?? reads : reads;

  final bool reconfirmationOnly;

  final String? incarnation;

  /// Null retains the original contract outside the Android migration.
  final bool? sameAndroidOwner;
  final LegacyOwnerEvidence? ownerEvidence;
  final LegacyProducerInventory producerInventory;
}

/// F6 (CREATION-SCOPE §6, D245/D247) result as the transfer intake judged it
/// from the native/OWNER `transferEvidence` reading. Only [notTransferred]
/// continues to D228/F3/D244/D246; a transferred-in state is T's own new
/// genesis route, and unresolved stays the existing Fault/recovery row.
enum LegacyTransferJudgment { notTransferred, transferred, unresolved }

/// T3 quarantine manifests that exist on this device. Quarantined content is
/// not retained history (§5 B row / §6 T3), but D246 §5.2(3) still requires
/// that the incarnation appears in no quarantine/backup manifest.
sealed class LegacyQuarantineManifests {
  const LegacyQuarantineManifests();
}

final class NoQuarantineManifest extends LegacyQuarantineManifests {
  const NoQuarantineManifest();
}

/// A move whose manifest is not complete yet: the same quarantine must resume
/// first; nothing is judged meanwhile.
final class QuarantineInProgress extends LegacyQuarantineManifests {
  const QuarantineInProgress();
}

/// Complete manifests and the shared-DB incarnation values they recorded.
/// [incarnationsRead] other than present/absent means the values cannot be
/// compared, which rejects D246 (never assumed different).
final class CompleteQuarantineManifests extends LegacyQuarantineManifests {
  CompleteQuarantineManifests({
    required this.incarnationsRead,
    required Set<String> incarnations,
  }) : incarnations = Set.unmodifiable(incarnations) {
    if (incarnationsRead != RecoveryIntakeReadStatus.present &&
        incarnations.isNotEmpty) {
      throw const ControlV2ProtocolError('manifest_values');
    }
  }
  final RecoveryIntakeReadStatus incarnationsRead;
  final Set<String> incarnations;
}

/// F6 inputs for every route; D246 additionally compares the manifests.
final class LegacyTransferEvidence {
  const LegacyTransferEvidence({
    required this.judgment,
    required this.quarantine,
    this.recheck,
  });
  final LegacyTransferJudgment judgment;
  final LegacyQuarantineManifests quarantine;
  final Future<LegacyTransferEvidence> Function()? recheck;
}

const _ownerKeys = {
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
};

enum LegacyAdoptionRoute {
  emptyControlFileD228('legacy_empty_exception'),
  neverBoundRowD244('legacy_never_bound_row_D244'),
  neverBoundIncarnationD246('legacy_never_bound_incarnation_D246');

  const LegacyAdoptionRoute(this.recordOrigin);

  /// OWNER record origin (CREATION-SCOPE §5 rows); not a wire value.
  final String recordOrigin;
}

sealed class LegacyAdoptionJudgment {
  const LegacyAdoptionJudgment();
}

/// D228 input accepted. [readSet] is the reported intakeReadSet (all absent;
/// D246 reports canonicalUuid absent). [keptDbUuid] is D for D246 only.
final class LegacyAdoptionAccepted extends LegacyAdoptionJudgment {
  const LegacyAdoptionAccepted._(this.route, this.readSet, this.keptDbUuid);
  final LegacyAdoptionRoute route;
  final Map<String, Object?> readSet;
  final String? keptDbUuid;
  ControlRecoveryOrigin get wireOrigin =>
      ControlRecoveryOrigin.legacyEmptyException;
}

/// F6 decides first: transferred-in (T's own genesis), unresolved transfer
/// evidence or an unfinished quarantine is not a D228-family input at all.
enum LegacyAdoptionBlock {
  transferred,
  transferUnresolved,
  quarantineInProgress,
}

final class LegacyAdoptionNotApplicable extends LegacyAdoptionJudgment {
  const LegacyAdoptionNotApplicable._(this.block);
  final LegacyAdoptionBlock block;
}

enum LegacyAdoptionInput { native, owner, quarantine }

/// The input, field and read status that caused a refusal.
final class LegacyAdoptionRejected extends LegacyAdoptionJudgment {
  const LegacyAdoptionRejected._(this.input, this.source, this.status);
  final LegacyAdoptionInput input;
  final String source;
  final RecoveryIntakeReadStatus status;
}

/// The alias evaluation is accepted only from the dedicated Android evidence
/// type. Existing callers of judgeLegacyAdoption always use their own reads.
LegacyAdoptionJudgment judgeD370AliasAdoption({
  required NativeLegacyRow legacyRow,
  required D370AliasEvidence evidence,
  required NativeRecoveryIntake original,
  required OwnerLegacyIntake owner,
  required LegacyTransferEvidence transfer,
}) {
  if (owner.sameAndroidOwner != true ||
      owner.ownerEvidence == null ||
      controlV2Canonical(evidence.original.toWire()) !=
          controlV2Canonical(original.toWire())) {
    return const LegacyAdoptionRejected._(
      LegacyAdoptionInput.owner,
      'personalOwner',
      RecoveryIntakeReadStatus.malformed,
    );
  }
  return judgeLegacyAdoption(
    legacyRow: legacyRow,
    native: evidence.evaluation,
    owner: OwnerLegacyIntake(
      reads: owner.d370Reads,
      incarnation: owner.incarnation,
      sameAndroidOwner: owner.sameAndroidOwner,
      ownerEvidence: owner.ownerEvidence,
      producerInventory: owner.producerInventory,
    ),
    transfer: transfer,
  );
}

LegacyAdoptionJudgment judgeLegacyAdoption({
  required NativeLegacyRow legacyRow,
  required NativeRecoveryIntake native,
  required OwnerLegacyIntake owner,
  required LegacyTransferEvidence transfer,
}) {
  switch (transfer.judgment) {
    case LegacyTransferJudgment.transferred:
      return const LegacyAdoptionNotApplicable._(
        LegacyAdoptionBlock.transferred,
      );
    case LegacyTransferJudgment.unresolved:
      return const LegacyAdoptionNotApplicable._(
        LegacyAdoptionBlock.transferUnresolved,
      );
    case LegacyTransferJudgment.notTransferred:
      break;
  }
  if (transfer.quarantine is QuarantineInProgress) {
    return const LegacyAdoptionNotApplicable._(
      LegacyAdoptionBlock.quarantineInProgress,
    );
  }
  final reads = <String, RecoveryIntakeReadStatus>{
    ...owner.adoptionReads,
    ...native.reads,
  };
  // Any failed read rejects before any positive is considered (catalog
  // aggregation precedence malformed > unreadable > present > absent).
  for (final status in const [
    RecoveryIntakeReadStatus.malformed,
    RecoveryIntakeReadStatus.unreadable,
  ]) {
    for (final entry in reads.entries) {
      if (entry.value == status) {
        return LegacyAdoptionRejected._(
          native.reads.containsKey(entry.key)
              ? LegacyAdoptionInput.native
              : LegacyAdoptionInput.owner,
          entry.key,
          status,
        );
      }
    }
  }
  final sameAndroidOwner = owner.sameAndroidOwner;
  if (sameAndroidOwner == false) {
    return const LegacyAdoptionRejected._(
      LegacyAdoptionInput.owner,
      'personalOwner', RecoveryIntakeReadStatus.present,
    );
  }
  for (final entry in reads.entries) {
    if (entry.key == 'canonicalUuid') continue;
    // A current account transition cannot establish the original DB owner.
    // Other readable history is retained in the D370 proof.
    if (sameAndroidOwner == true &&
        entry.key != 'personalAccountChangePhase' &&
        entry.key != 'personalAccountChangePending') {
      continue;
    }
    if (entry.value == RecoveryIntakeReadStatus.present) {
      return LegacyAdoptionRejected._(
        native.reads.containsKey(entry.key)
            ? LegacyAdoptionInput.native
            : LegacyAdoptionInput.owner,
        entry.key,
        entry.value,
      );
    }
  }
  final incarnation = owner.incarnation;
  // E5 (D268): the route is only the OWNER record origin. A kept incarnation is D246 (keep D); otherwise
  // native's legacy-row observation picks the D244 label. No fingerprint observation is a precondition.
  final route = incarnation != null
      ? LegacyAdoptionRoute.neverBoundIncarnationD246
      : switch (legacyRow) {
          NativeLegacyRow.v275NeverBound => LegacyAdoptionRoute.neverBoundRowD244,
          NativeLegacyRow.none => LegacyAdoptionRoute.emptyControlFileD228,
        };
  final manifests = transfer.quarantine;
  if (route == LegacyAdoptionRoute.neverBoundIncarnationD246 &&
      manifests is CompleteQuarantineManifests) {
    switch (manifests.incarnationsRead) {
      case RecoveryIntakeReadStatus.unreadable:
      case RecoveryIntakeReadStatus.malformed:
        return LegacyAdoptionRejected._(
          LegacyAdoptionInput.quarantine,
          'canonicalUuid',
          manifests.incarnationsRead,
        );
      case RecoveryIntakeReadStatus.present:
      case RecoveryIntakeReadStatus.absent:
        if (manifests.incarnations.contains(incarnation)) {
          return const LegacyAdoptionRejected._(
            LegacyAdoptionInput.quarantine,
            'canonicalUuid',
            RecoveryIntakeReadStatus.present,
          );
        }
    }
  }
  final readSet = {
    'version': sameAndroidOwner == true ? 2 : 1,
    'reads': {
      for (final entry in reads.entries)
        entry.key: sameAndroidOwner == true
            ? entry.value.name
            : RecoveryIntakeReadStatus.absent.name,
    },
  };
  ControlV2Contract.instance.validate('intakeReadSet', readSet);
  return LegacyAdoptionAccepted._(
    route,
    controlV2Freeze(readSet) as Map<String, Object?>,
    route == LegacyAdoptionRoute.neverBoundIncarnationD246 ? incarnation : null,
  );
}
