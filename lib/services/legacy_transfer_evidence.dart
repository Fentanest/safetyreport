// optlink-4.9 CREATION-SCOPE §5 D246 / §6 F6: the actual F6 result as
// `LegacyTransferEvidence` for `judgeLegacyAdoption`.
//
// Pure adapter, no channel or file reads: the caller (the F6 gateway) passes
// the values the T2 decision itself was made from — the decision, the
// evidence, and the recorded incarnations of every complete quarantine
// manifest (`TransferQuarantine.manifestIncarnations` wire shape
// `{state, value, reason}`, read next to the decision, never re-read later).
// A read failure is never folded into absent: `RecoveryIntakeReadStatus`
// keeps present/absent/unreadable/malformed apart. `malformed` comes only
// from this strict Dart parse; a value Kotlin already reported unreadable
// stays unreadable.
import '../community/campaign/control/control_recovery_types.dart';
import '../community/campaign/control/control_v2_codec.dart';
import '../community/campaign/control/legacy_adoption.dart';
import 'transfer_intake.dart';

/// Strict read of one recorded manifest incarnation wire
/// (`{state, value, reason}`). Anything off-shape is malformed — never
/// absent, never guessed.
({RecoveryIntakeReadStatus status, String? value})
_parseManifestIncarnation(Object? wire) {
  if (wire is! Map) {
    return (status: RecoveryIntakeReadStatus.malformed, value: null);
  }
  late final Map<String, Object?> map;
  try {
    map = Map<String, Object?>.from(wire);
  } catch (_) {
    return (status: RecoveryIntakeReadStatus.malformed, value: null);
  }
  if (map.keys.toSet().length != 3 ||
      !map.keys.toSet().containsAll(const {'state', 'value', 'reason'})) {
    return (status: RecoveryIntakeReadStatus.malformed, value: null);
  }
  final state = map['state'];
  final value = map['value'];
  final reason = map['reason'];
  switch (state) {
    case 'present':
      if (value is String && _uuid.hasMatch(value) && reason == 'read') {
        return (status: RecoveryIntakeReadStatus.present, value: value);
      }
    case 'absent':
      if (value == null && (reason == 'read' || reason == 'noSharedDb')) {
        return (status: RecoveryIntakeReadStatus.absent, value: null);
      }
    case 'unreadable':
      if (value == null && reason == 'read') {
        return (status: RecoveryIntakeReadStatus.unreadable, value: null);
      }
    default:
      break;
  }
  return (status: RecoveryIntakeReadStatus.malformed, value: null);
}

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// F6 → `LegacyTransferEvidence`. [manifestIncarnations] are the raw
/// `manifestIncarnations` channel values read next to the decision (one
/// `{state, value, reason}` map per complete manifest); [manifestFailure] is
/// the transport failure of that read, if it failed — the community side
/// stays open (this is legacy-adoption input only, not a T2/T3 fault), but a
/// complete quarantine whose records could not be read cannot be compared, so
/// D246 rejects, with the cause kept on the runner outcome for logs.
///
/// Inconsistent mixes (a decision that cannot come from the given evidence,
/// manifests without a complete quarantine or vice versa) throw
/// `ControlV2ProtocolError`: the caller mixed stale values, never a
/// judgment from them.
LegacyTransferEvidence legacyTransferEvidenceFromF6({
  required TransferDecision decision,
  required TransferEvidence? evidence,
  required List<Object?> manifestIncarnations,
  Object? manifestFailure,
}) {
  final LegacyTransferJudgment judgment = switch (decision) {
    TransferredIn() => LegacyTransferJudgment.transferred,
    TransferUnresolved() => LegacyTransferJudgment.unresolved,
    NotTransferred() || TransferResume() => LegacyTransferJudgment.notTransferred,
  };
  if (decision is TransferResume) {
    if (evidence == null ||
        evidence.quarantine != TransferQuarantineState.inProgress ||
        (evidence.quarantineId != null &&
            evidence.quarantineId != decision.quarantineId)) {
      throw const ControlV2ProtocolError('transfer_quarantine');
    }
    if (manifestIncarnations.isNotEmpty || manifestFailure != null) {
      throw const ControlV2ProtocolError('transfer_manifest');
    }
    return const LegacyTransferEvidence(
      judgment: LegacyTransferJudgment.notTransferred,
      quarantine: QuarantineInProgress(),
    );
  }
  if (evidence == null) {
    // Only TransferredIn/TransferUnresolved remain here; the judge decides
    // those before reading any quarantine, so no value is faked for them.
    // NotTransferred always carries its evidence — without it there is
    // nothing truthful to judge from.
    if (decision is NotTransferred) {
      throw const ControlV2ProtocolError('transfer_evidence');
    }
    if (manifestIncarnations.isNotEmpty || manifestFailure != null) {
      throw const ControlV2ProtocolError('transfer_manifest');
    }
    return LegacyTransferEvidence(
      judgment: judgment,
      quarantine: const NoQuarantineManifest(),
    );
  }
  switch (evidence.quarantine) {
    case TransferQuarantineState.inProgress:
      // decideTransfer resumes an unfinished quarantine first; any other
      // decision next to an in-progress quarantine is a stale mix.
      throw const ControlV2ProtocolError('transfer_quarantine');
    case TransferQuarantineState.none:
      if (manifestIncarnations.isNotEmpty || manifestFailure != null) {
        throw const ControlV2ProtocolError('transfer_manifest');
      }
      return LegacyTransferEvidence(
        judgment: judgment,
        quarantine: const NoQuarantineManifest(),
      );
    case TransferQuarantineState.complete:
      return LegacyTransferEvidence(
        judgment: judgment,
        quarantine: _completeManifests(
          manifestIncarnations,
          manifestFailure,
        ),
      );
  }
}

/// The recorded incarnations of every complete manifest, aggregated with the
/// catalog precedence (malformed > unreadable > present > absent): one
/// unreadable or malformed record rejects D246, never compares as different.
CompleteQuarantineManifests _completeManifests(
  List<Object?> wires,
  Object? failure,
) {
  if (wires.isEmpty && failure == null) {
    // A complete quarantine implies at least one manifest at read time.
    throw const ControlV2ProtocolError('transfer_manifest');
  }
  if (failure != null) {
    return CompleteQuarantineManifests(
      incarnationsRead: RecoveryIntakeReadStatus.unreadable,
      incarnations: {},
    );
  }
  var read = RecoveryIntakeReadStatus.absent;
  final values = <String>{};
  for (final wire in wires) {
    final parsed = _parseManifestIncarnation(wire);
    switch (parsed.status) {
      case RecoveryIntakeReadStatus.malformed:
        return CompleteQuarantineManifests(
          incarnationsRead: RecoveryIntakeReadStatus.malformed,
          incarnations: {},
        );
      case RecoveryIntakeReadStatus.unreadable:
        read = RecoveryIntakeReadStatus.unreadable;
      case RecoveryIntakeReadStatus.present:
        if (read == RecoveryIntakeReadStatus.absent) {
          read = RecoveryIntakeReadStatus.present;
        }
        values.add(parsed.value!);
      case RecoveryIntakeReadStatus.absent:
        break;
    }
  }
  if (read == RecoveryIntakeReadStatus.unreadable) {
    return CompleteQuarantineManifests(
      incarnationsRead: RecoveryIntakeReadStatus.unreadable,
      incarnations: {},
    );
  }
  return CompleteQuarantineManifests(
    incarnationsRead: read,
    incarnations: values,
  );
}
