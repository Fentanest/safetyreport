// optlink-4.9 CREATION-SCOPE §5 D228 / §5.1 D244 / §5.2 D246 provenance
// judgment on the frozen 14-key intake read set. CONTROL combines readings it
// does not produce:
// - native `status.legacyRow` (native-computed from the immutable first-open
//   fingerprint; Kotlin lane) and the native 4-key nativeIntakeReadSet, where
//   native itself already applies the D244 neutral rule to
//   nativeValidControlRow (catalog native.control_valid_row);
// - OWNER raw 10-key reads, including the raw `meta.db_incarnation` value;
// - F6 transfer/quarantine evidence (engine-orphan lane defines the manifest).
// It never turns a read failure, a missing reader or a caller bool into
// absence, and the wire kind stays legacy_empty_exception_D228 for all three
// routes; D244/D246 differ only in the OWNER record origin and kept D.
import 'control_recovery_types.dart';
import 'control_v2_codec.dart';

/// `status.legacyRow` as native reported it. [none] covers the optional
/// field being absent or null: not eligible for D244/D246.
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

/// OWNER raw readings for the ten OWNER read keys of intakeReadSet, plus the
/// raw canonical UUID value when canonicalUuid is present.
final class OwnerLegacyIntake {
  OwnerLegacyIntake({
    required Map<String, RecoveryIntakeReadStatus> reads,
    required this.incarnation,
  }) : reads = Map.unmodifiable(reads) {
    if (reads.keys.toSet().difference(_ownerKeys).isNotEmpty ||
        _ownerKeys.difference(reads.keys.toSet()).isNotEmpty) {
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
  final String? incarnation;
}

/// F6 inputs for D246 condition (2) and the manifest part of (3). Each is a
/// reading; an unreadable/malformed manifest or transfer probe rejects.
final class LegacyTransferEvidence {
  LegacyTransferEvidence({
    required this.transfer,
    required this.manifests,
    required Set<String> manifestIncarnations,
  }) : manifestIncarnations = Set.unmodifiable(manifestIncarnations) {
    if (manifests != RecoveryIntakeReadStatus.present &&
        manifestIncarnations.isNotEmpty) {
      throw const ControlV2ProtocolError('manifest_values');
    }
  }
  final RecoveryIntakeReadStatus transfer;
  final RecoveryIntakeReadStatus manifests;
  final Set<String> manifestIncarnations;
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

/// Not a D228 input. [source]/[status] use the closed diagnostic enums.
final class LegacyAdoptionRejected extends LegacyAdoptionJudgment {
  const LegacyAdoptionRejected._(this.source, this.status);
  final String source;
  final RecoveryIntakeReadStatus status;
}

LegacyAdoptionJudgment judgeLegacyAdoption({
  required NativeLegacyRow legacyRow,
  required NativeRecoveryIntake native,
  required OwnerLegacyIntake owner,
  required LegacyTransferEvidence transfer,
}) {
  final reads = <String, RecoveryIntakeReadStatus>{
    ...owner.reads,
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
        return LegacyAdoptionRejected._(entry.key, status);
      }
    }
  }
  for (final entry in reads.entries) {
    if (entry.key == 'canonicalUuid') continue;
    if (entry.value == RecoveryIntakeReadStatus.present) {
      return LegacyAdoptionRejected._(entry.key, entry.value);
    }
  }
  final incarnation = owner.incarnation;
  final route = switch ((legacyRow, incarnation)) {
    (NativeLegacyRow.none, null) => LegacyAdoptionRoute.emptyControlFileD228,
    (NativeLegacyRow.v275NeverBound, null) =>
      LegacyAdoptionRoute.neverBoundRowD244,
    (NativeLegacyRow.v275NeverBound, _) =>
      LegacyAdoptionRoute.neverBoundIncarnationD246,
    (NativeLegacyRow.none, _) => null,
  };
  if (route == null) {
    // An incarnation without the D244 native fingerprint is existing use.
    return const LegacyAdoptionRejected._(
      'canonicalUuid',
      RecoveryIntakeReadStatus.present,
    );
  }
  if (route == LegacyAdoptionRoute.neverBoundIncarnationD246) {
    for (final status in [transfer.transfer, transfer.manifests]) {
      if (status == RecoveryIntakeReadStatus.unreadable ||
          status == RecoveryIntakeReadStatus.malformed) {
        return LegacyAdoptionRejected._('canonicalUuid', status);
      }
    }
    if (transfer.transfer == RecoveryIntakeReadStatus.present ||
        transfer.manifestIncarnations.contains(incarnation)) {
      return const LegacyAdoptionRejected._(
        'canonicalUuid',
        RecoveryIntakeReadStatus.present,
      );
    }
  }
  final readSet = {
    'version': 1,
    'reads': {
      for (final key in reads.keys) key: RecoveryIntakeReadStatus.absent.name,
    },
  };
  ControlV2Contract.instance.validate('intakeReadSet', readSet);
  return LegacyAdoptionAccepted._(
    route,
    controlV2Freeze(readSet) as Map<String, Object?>,
    route == LegacyAdoptionRoute.neverBoundIncarnationD246 ? incarnation : null,
  );
}
