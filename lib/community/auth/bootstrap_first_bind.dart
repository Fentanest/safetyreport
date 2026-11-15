// optlink-4.9 CREATION-SCOPE §4 (Opus-dart `activateThenFirstBind`, integration ecbce26e): the original bootstrap
// gateway's FIRST native bind runs only after the OWNER record and SQL receipt are both ACTIVATED.
//
// Integration plan (preparation commit; the product path is unchanged until then):
// - `AuthControlBootstrap.firstBind` becomes REQUIRED and the product wiring passes [ActivationFirstBind] with the
//   OWNER implementations of [CreationActivationPort] and [CreationIdentityReader]; [DirectFirstBind] (today's
//   direct `bootstrapDbVerified`) is deleted in the same change. There is no runtime fallback between the two.
// - The port types are the CONTROL declarations in `campaign/control/creation_activation.dart`. OWNER's
//   `lib/community/creation_activation_port.dart` (feat/optlink-owner 8cb283fc:154-170) declares the same names and
//   signatures for [CreationActivationPort], [OwnerCreationGuard] and [CreationActivationRefused] only; at integration
//   OWNER keeps only its implementation (`implements` the CONTROL declarations) and its duplicate declarations are
//   removed — this file then needs no import change.
// - [CreationIdentityReader] (below) is a NEW interface with no OWNER counterpart yet: OWNER has to implement it
//   (strict read of its creation record + SQL receipt v2). Until it exists, [ActivationFirstBind] cannot be wired.
// - RELEASE BLOCKED until that wiring: `tool/release_gate_first_bind.py` exits 1 while [DirectFirstBind] exists in
//   lib/ or `firstBind` is optional. CS07/CS09/CS18 stay INCOMPLETE until the OWNER implementation runs on the
//   actual adapter.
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

/// Today's product behaviour (direct verify). Deleted at integration together with making firstBind required.
final class DirectFirstBind implements BootstrapFirstBind {
  const DirectFirstBind();
  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) => verify();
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
    final read = await identity.readCurrent();
    final present = switch (read) {
      CreationIdentityPresent() => read,
      CreationIdentityAbsent() => throw const CreationActivationRefused(
        'creation_record_absent',
      ),
      CreationIdentityUnreadable() => throw const CreationActivationRefused(
        'creation_record_unreadable',
      ),
      CreationIdentityMalformed() => throw const CreationActivationRefused(
        'creation_record_malformed',
      ),
    };
    if (present.dbUuid != dbUuid) {
      throw const CreationActivationRefused('creation_db_mismatch');
    }
    final binding = NeverBoundLedgerBinding.fromNativeStatus(
      await nativeStatus(),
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
