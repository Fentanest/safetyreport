// optlink-4.9 CREATION-SCOPE §4 / §7 "CONTROL Dart": ACTIVATING → SQL activated
// → external ACTIVATED → native first bind, with the original OWNER record
// frozen across the first bind and released afterward.
//
// CONTROL owns ORDER only. Every record/SQL read and transition is performed by
// the OWNER private port below; CONTROL never writes a record, a receipt or a
// phase, never mints a binding ID, and never accepts a caller bool or a public
// sourceEvidence summary as activation. The OWNER implementation of
// [CreationActivationPort] is NOT in this tree yet (OWNER lane, release-blocking
// gate: CREATION-SCOPE.md §7 "private native-port composition/activation lease
// registration/release"). Until it exists no product path can obtain a
// [FirstBindActivation].
import 'control_v2_codec.dart';

/// Native-held activation binding persisted in the record at ACTIVATING
/// (§3 F4). Built only from the ORIGINAL native observation; Dart never
/// synthesizes the candidate. Capability/session/checkId are per-attempt
/// leases and are deliberately NOT part of it.
sealed class CreationActivationBinding {
  const CreationActivationBinding();
  String get creationOperationId;
  String get dbUuid;
  Map<String, Object?> toRecordValue();
  @override
  bool operator ==(Object other) =>
      other is CreationActivationBinding &&
      controlV2Canonical(other.toRecordValue()) ==
          controlV2Canonical(toRecordValue());
  @override
  int get hashCode => controlV2Canonical(toRecordValue()).hashCode;
}

/// First binding of a healthy never-bound ledger: candidate = its ledgerEpoch.
final class NeverBoundLedgerBinding extends CreationActivationBinding {
  const NeverBoundLedgerBinding._(
    this.ledgerEpoch,
    this.creationOperationId,
    this.dbUuid,
  );

  /// [status] is the original native `status` observation (observationReply).
  /// A ledger that already names a bound D is not never-bound: that is
  /// ExistingVerified/recovery, never a first activation.
  factory NeverBoundLedgerBinding.fromNativeStatus(
    Map<String, Object?> status, {
    required String creationOperationId,
    required String dbUuid,
  }) {
    ControlV2Contract.instance.validate('observationReply', status);
    ControlV2Contract.instance.validate('uuid', creationOperationId);
    ControlV2Contract.instance.validate('uuid', dbUuid);
    if (status['boundDbUuid'] != null) {
      throw const CreationActivationRefused('native_already_bound');
    }
    return NeverBoundLedgerBinding._(
      status['ledgerEpoch'] as String,
      creationOperationId,
      dbUuid,
    );
  }

  /// The binding persisted in the OWNER record at ACTIVATING, read back. Not a
  /// candidate from Dart: the value was pinned from the original native
  /// observation ([fromNativeStatus]) and only that exact shape is accepted —
  /// kind never_bound_ledger, exactly these four keys, three contract UUIDs.
  /// Anything else is `creation_malformed` (never a partial binding).
  factory NeverBoundLedgerBinding.fromRecordValue(Object? value) {
    if (value is! Map ||
        value.length != 4 ||
        value['kind'] != 'never_bound_ledger') {
      throw const CreationActivationRefused('creation_malformed');
    }
    final epoch = value['ledgerEpoch'];
    final op = value['creationOperationId'];
    final db = value['dbUuid'];
    if (epoch is! String || op is! String || db is! String) {
      throw const CreationActivationRefused('creation_malformed');
    }
    try {
      for (final uuid in [epoch, op, db]) {
        ControlV2Contract.instance.validate('uuid', uuid);
      }
    } on ControlV2ProtocolError {
      throw const CreationActivationRefused('creation_malformed');
    }
    return NeverBoundLedgerBinding._(epoch, op, db);
  }
  final String ledgerEpoch;
  @override
  final String creationOperationId;
  @override
  final String dbUuid;
  @override
  Map<String, Object?> toRecordValue() => {
    'kind': 'never_bound_ledger',
    'ledgerEpoch': ledgerEpoch,
    'creationOperationId': creationOperationId,
    'dbUuid': dbUuid,
  };
}

/// External record phases (§3). Earlier phases are creation, not activation.
enum CreationRecordPhase {
  prepared,
  sqlPrepared,
  published,
  activating,
  activated,
}

/// SQL `meta.creation_receipt` phase relevant to activation.
enum CreationSqlPhase { beforeActivated, activated }

/// What the OWNER guard actually read under its original target/source lock.
/// [binding] is null exactly while the record phase precedes ACTIVATING.
final class CreationRecordObservation {
  const CreationRecordObservation({
    required this.phase,
    required this.sqlPhase,
    required this.binding,
    required this.creationOperationId,
    required this.dbUuid,
  });
  final CreationRecordPhase phase;
  final CreationSqlPhase sqlPhase;
  final CreationActivationBinding? binding;
  final String creationOperationId;
  final String dbUuid;
}

/// OWNER private port (implementation: OWNER lane only). [acquire] takes the
/// original target/source guard for [logicalStore] bound to the 4.8 §3.2
/// record lease named by [controlBootstrap]; it freezes source enrollment and
/// record updates until [OwnerCreationGuard.release]. Unreadable, unknown,
/// partial or foreign state throws; absence is never success.
abstract interface class CreationActivationPort {
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  });
}

/// Every transition persists (fsync/read-back where §4 says so) and returns
/// the observation read back afterward. A transition that cannot be confirmed
/// throws; it is never reported as done.
abstract interface class OwnerCreationGuard {
  Future<CreationRecordObservation> observe();
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding binding,
  );
  Future<CreationRecordObservation> commitSqlActivated();
  Future<CreationRecordObservation> persistExternalActivated();
  Future<void> release();
}

final class CreationActivationRefused implements Exception {
  const CreationActivationRefused(this.reason);
  final String reason;
  @override
  String toString() => 'CreationActivationRefused($reason)';
}

/// Exists only inside [activateThenFirstBind]'s callback, after BOTH the SQL
/// receipt and the external record read back as activated with [binding].
final class FirstBindActivation {
  FirstBindActivation._(this.binding);
  final CreationActivationBinding binding;
  bool _open = true;

  /// The first-bind sender checks this immediately before issuing the native
  /// bind; it is false once the frozen guard has been released.
  bool get frozen => _open;
}

/// Orders activation and holds the OWNER freeze across the native first bind.
/// [firstBind] runs at most once per call and only after both activations;
/// its result/error is returned unchanged. The guard is released afterward in
/// every case (§4 "release afterward").
Future<T> activateThenFirstBind<T>({
  required CreationActivationPort owner,
  required String logicalStore,
  required String controlBootstrap,
  required CreationActivationBinding binding,
  required Future<T> Function(FirstBindActivation activation) firstBind,
}) async {
  final guard = await owner.acquire(
    logicalStore: logicalStore,
    controlBootstrap: controlBootstrap,
  );
  FirstBindActivation? activation;
  try {
    var seen = await guard.observe();
    _sameOperation(seen, binding);
    switch (seen.phase) {
      case CreationRecordPhase.prepared:
      case CreationRecordPhase.sqlPrepared:
        throw const CreationActivationRefused('creation_not_published');
      case CreationRecordPhase.published:
        if (seen.binding != null ||
            seen.sqlPhase == CreationSqlPhase.activated) {
          // SQL activated without ACTIVATING is not a forward step of this
          // record: unknown order, grant 0.
          throw const CreationActivationRefused('activation_order_unknown');
        }
        seen = await guard.pinActivating(binding);
        _expect(seen, CreationRecordPhase.activating, binding);
      case CreationRecordPhase.activating:
      case CreationRecordPhase.activated:
        if (seen.binding != binding) {
          // Other candidate/op/D: never rebind; verified recovery or Fault.
          throw const CreationActivationRefused('activation_binding_changed');
        }
    }
    if (seen.phase == CreationRecordPhase.activating &&
        seen.sqlPhase != CreationSqlPhase.activated) {
      seen = await guard.commitSqlActivated();
      _expect(seen, CreationRecordPhase.activating, binding);
      if (seen.sqlPhase != CreationSqlPhase.activated) {
        throw const CreationActivationRefused('sql_activation_unconfirmed');
      }
    }
    if (seen.phase == CreationRecordPhase.activated &&
        seen.sqlPhase != CreationSqlPhase.activated) {
      // External ahead of SQL is not a state this order can produce.
      throw const CreationActivationRefused('activation_order_unknown');
    }
    if (seen.phase == CreationRecordPhase.activating) {
      seen = await guard.persistExternalActivated();
      _expect(seen, CreationRecordPhase.activated, binding);
    }
    if (seen.sqlPhase != CreationSqlPhase.activated) {
      throw const CreationActivationRefused('sql_activation_unconfirmed');
    }
    activation = FirstBindActivation._(binding);
    return await firstBind(activation);
  } finally {
    activation?._open = false;
    await guard.release();
  }
}

void _sameOperation(
  CreationRecordObservation seen,
  CreationActivationBinding binding,
) {
  if (seen.creationOperationId != binding.creationOperationId ||
      seen.dbUuid != binding.dbUuid) {
    throw const CreationActivationRefused('creation_operation_changed');
  }
}

void _expect(
  CreationRecordObservation seen,
  CreationRecordPhase phase,
  CreationActivationBinding binding,
) {
  _sameOperation(seen, binding);
  if (seen.phase != phase || seen.binding != binding) {
    throw const CreationActivationRefused('activation_unconfirmed');
  }
}
