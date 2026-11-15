// OWNER copy of the CONTROL-owned port declarations (wt-engine-orphan-dart 9f544008,
// lib/community/auth/bootstrap_first_bind.dart). The declaration block below is
// byte-identical; at integration the CONTROL declaration stays and this file keeps
// only an implementation (`implements` the CONTROL types), deleting the duplicates.
// See tool/verify_creation_identity_port.sh for the byte-identity check.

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
