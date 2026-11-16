// optlink-4.9 CREATION-SCOPE §4 (D253): the original bootstrap gateway's FIRST native bind runs only through
// [ActivationFirstBind] — after the OWNER record and SQL receipt are both ACTIVATED (`activateThenFirstBind`).
// `AuthControlBootstrap.firstBind` is required and there is no direct-verify fallback (`tool/release_gate_first_bind.py`).
// The OWNER implementations are FileCreationActivationPort and FileCreationIdentityReader; refusal reasons use the
// port's vocabulary (creation_absent / creation_unreadable / creation_malformed / creation_foreign, plus the
// reader's specific reasons such as creation_binding_mismatch, passed through unchanged).
import '../campaign/control/control_v2_codec.dart';
import '../campaign/control/creation_activation.dart';

/// OWNER's strict read of the CURRENT creation record of the community logical store (closed result). The values
/// are owned by the OWNER record; the gateway never builds a binding from anything else.
sealed class CreationIdentityRead {
  const CreationIdentityRead();
}

final class CreationIdentityPresent extends CreationIdentityRead {
  const CreationIdentityPresent({
    required this.logicalStore,
    required this.creationOperationId,
    required this.dbUuid,
  });

  /// The original managed logical store identity the OWNER guard is acquired for.
  final String logicalStore;
  final String creationOperationId;

  /// The record's D: must equal the UUID the bootstrap I/O just read from the store.
  final String dbUuid;
}

final class CreationIdentityAbsent extends CreationIdentityRead {
  const CreationIdentityAbsent();
}

final class CreationIdentityUnreadable extends CreationIdentityRead {
  const CreationIdentityUnreadable(this.cause);
  final Object cause;
}

final class CreationIdentityMalformed extends CreationIdentityRead {
  const CreationIdentityMalformed(this.reason);
  final String reason;
}

/// Implemented by OWNER (reads its no-backup creation record + SQL receipt v2 strictly; never allocates, repairs
/// or defaults). Declared here so the gateway can require it.
abstract interface class CreationIdentityReader {
  Future<CreationIdentityRead> readCurrent();
}

/// How the gateway sends its first native bind (`bootstrapDbVerified`).
abstract interface class BootstrapFirstBind {
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  });
}

/// §4: OWNER identity (required) → binding from the original native observation → ACTIVATING → SQL activated →
/// external ACTIVATED → only then the first bind. Anything but a present, matching identity is a typed refusal
/// and nothing is sent.
final class ActivationFirstBind implements BootstrapFirstBind {
  const ActivationFirstBind({required this.owner, required this.identity});
  final CreationActivationPort owner;
  final CreationIdentityReader identity;

  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) async {
    // The original native observation decides first. A ledger already bound to THIS D (e.g. Recovering of an
    // existing install) is contract row R1 ExistingVerified: the one verify, no activation, no record needed.
    // Bound to another D is refused. Only a never-bound ledger takes the creation-record activation.
    final status = await nativeStatus();
    ControlV2Contract.instance.validate('observationReply', status);
    final bound = status['boundDbUuid'];
    if (bound != null) {
      if (bound == dbUuid) return verify();
      throw const CreationActivationRefused('native_bound_other_db');
    }
    final read = await identity.readCurrent();
    final present = switch (read) {
      CreationIdentityPresent() => read,
      CreationIdentityAbsent() => throw const CreationActivationRefused(
        'creation_absent',
      ),
      CreationIdentityUnreadable() => throw const CreationActivationRefused(
        'creation_unreadable',
      ),
      CreationIdentityMalformed(:final reason) =>
        throw CreationActivationRefused(reason),
    };
    if (present.dbUuid != dbUuid) {
      throw const CreationActivationRefused('creation_db_mismatch');
    }
    final binding = NeverBoundLedgerBinding.fromNativeStatus(
      status,
      creationOperationId: present.creationOperationId,
      dbUuid: dbUuid,
    );
    return activateThenFirstBind<T>(
      owner: owner,
      logicalStore: present.logicalStore,
      controlBootstrap: capability,
      binding: binding,
      firstBind: (_) => verify(),
    );
  }
}
