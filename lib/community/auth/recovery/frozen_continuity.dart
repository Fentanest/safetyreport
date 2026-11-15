// F-only continuity evidence, NOT a native recovery/source approval. The
// original coordinator must separately verify authority/program/source inventory.
import 'package:sqflite/sqflite.dart';
import '../auth_commit_fence.dart';
import '../../campaign/control/control_recovery_types.dart';
import '../../v3/recovery_frozen_snapshot.dart';
import '../../v3/wire.dart' show v3Hash;
import 'frozen_signature.dart';

enum FrozenContinuityKind { empty, referencesOnly, signaturesVerified, blocked }

enum FrozenContinuityReason {
  none,
  invalidSnapshot,
  unsupportedSnapshot,
  unreadableSnapshot,
  inconsistentInventory,
  unresolvedPending,
  nativeUnavailable,
  nativeBinding,
  signatureRejected,
  keyChanged,
  counterChanged,
  sourceChanged,
  payloadUnreadable,
}

final class FrozenContinuity {
  const FrozenContinuity._(
    this.kind,
    this.reason,
    this.snapshot,
    this.signatures,
  );
  final FrozenContinuityKind kind;
  final FrozenContinuityReason reason;
  final RecoveryFrozenSnapshot snapshot;
  final int signatures;
  int get observedUseTraceRows => snapshot.observedUseTraceRows;
  @override
  String toString() => 'FrozenContinuity(${kind.name}, ${reason.name})';
}

/// Every native read occurs outside SQL. No normal loader/cleanup, migration,
/// signer/ensureKey/counter allocator/network or approval notice is used here.
Future<FrozenContinuity> inspectRecoveryFrozenContinuity({
  required Database database,
  required RecoveryFrozenSnapshot snapshot,
  required String recoveryId,
  required Future<ControlRecoverySequenceReply> Function(String scopeHash)
  inspectExistingSequence,
}) async {
  AuthCommitFence.requireOutsideSql();
  FrozenContinuity blocked(FrozenContinuityReason reason) =>
      FrozenContinuity._(FrozenContinuityKind.blocked, reason, snapshot, 0);
  switch (snapshot.disposition) {
    case RecoveryFrozenDisposition.invalid:
      return blocked(FrozenContinuityReason.invalidSnapshot);
    case RecoveryFrozenDisposition.unsupported:
      return blocked(FrozenContinuityReason.unsupportedSnapshot);
    case RecoveryFrozenDisposition.unreadable:
      return blocked(FrozenContinuityReason.unreadableSnapshot);
    case RecoveryFrozenDisposition.empty:
    case RecoveryFrozenDisposition.coherent:
    case RecoveryFrozenDisposition.remoteUnknown:
      break;
  }
  if (snapshot.disposition == RecoveryFrozenDisposition.empty &&
      (snapshot.frozenRequestCount != 0 ||
          snapshot.remoteUnknownCount != 0 ||
          snapshot.referenceIds.isNotEmpty ||
          snapshot.observedUseTraceRows != 0)) {
    return blocked(FrozenContinuityReason.inconsistentInventory);
  }
  if (snapshot.disposition == RecoveryFrozenDisposition.remoteUnknown &&
      snapshot.frozenRequestCount == 0) {
    return blocked(FrozenContinuityReason.unresolvedPending);
  }
  final observations = <String, ExistingRecoverySequence>{};
  var count = 0;
  try {
    await for (final payload in readRecoveryFrozenSigningPayloads(
      database,
      snapshot,
    )) {
      final bound = snapshot.scopeSequenceBounds[payload.sequenceScopeHash];
      if (bound == null ||
          bound.serverKeyId != payload.serverKeyId ||
          payload.sequence > bound.maxSequence) {
        return blocked(FrozenContinuityReason.inconsistentInventory);
      }
      var observation = observations[payload.sequenceScopeHash];
      if (observation == null) {
        AuthCommitFence.requireOutsideSql();
        late ControlRecoverySequenceReply native;
        try {
          native = await inspectExistingSequence(payload.sequenceScopeHash);
        } on Error {
          rethrow;
        } catch (_) {
          return blocked(FrozenContinuityReason.nativeUnavailable);
        }
        if (native.recoveryId != recoveryId ||
            native.scopeHash != payload.sequenceScopeHash) {
          return blocked(FrozenContinuityReason.nativeBinding);
        }
        if (native is! ExistingRecoverySequence) {
          return blocked(FrozenContinuityReason.signatureRejected);
        }
        observation = native;
        observations[payload.sequenceScopeHash] = native;
      }
      // The actual UPLOAD stream rechecks original row digest and raw content
      // before yield. CONTROL alone performs real ECDSA verification here.
      if (verifyRecoveryFrozenPayload(payload, observation) !=
          RecoverySignatureVerdict.verified) {
        return blocked(FrozenContinuityReason.signatureRejected);
      }
      count++;
    }
  } on Error {
    rethrow;
  } catch (_) {
    return blocked(FrozenContinuityReason.payloadUnreadable);
  }
  if (count != snapshot.frozenRequestCount ||
      (snapshot.disposition == RecoveryFrozenDisposition.remoteUnknown &&
          count == 0)) {
    return blocked(FrozenContinuityReason.inconsistentInventory);
  }
  try {
    for (final entry in observations.entries) {
      AuthCommitFence.requireOutsideSql();
      final current = await inspectExistingSequence(entry.key);
      if (current.recoveryId != recoveryId || current.scopeHash != entry.key) {
        return blocked(FrozenContinuityReason.nativeBinding);
      }
      if (current is! ExistingRecoverySequence ||
          current.current < entry.value.current) {
        return blocked(FrozenContinuityReason.counterChanged);
      }
      if (current.keyState != RecoveryKeyState.present ||
          current.existingKeyId != entry.value.existingKeyId ||
          v3Hash(current.existingPublicKeyJwk) != current.existingKeyId) {
        return blocked(FrozenContinuityReason.keyChanged);
      }
    }
  } on Error {
    rethrow;
  } catch (_) {
    return blocked(FrozenContinuityReason.nativeUnavailable);
  }
  try {
    if (await recheckRecoveryFrozenSnapshot(database, snapshot) !=
        RecoveryFrozenRecheck.unchanged) {
      return blocked(FrozenContinuityReason.sourceChanged);
    }
  } on Error {
    rethrow;
  } catch (_) {
    return blocked(FrozenContinuityReason.sourceChanged);
  }
  final kind = count > 0
      ? FrozenContinuityKind.signaturesVerified
      : snapshot.disposition == RecoveryFrozenDisposition.empty
      ? FrozenContinuityKind.empty
      : FrozenContinuityKind.referencesOnly;
  return FrozenContinuity._(kind, FrozenContinuityReason.none, snapshot, count);
}
