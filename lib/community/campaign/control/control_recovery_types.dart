import 'control_v2_codec.dart';

enum ControlRecoveryState { idle, recovering, recovered, fault, deferred }

enum ControlRecoveryPhase {
  none('none'),
  preserving('preserving'),
  candidate('candidate'),
  awaitingSource('awaiting_source'),
  awaitingPending('awaiting_pending'),
  approving('approving'),
  approved('approved'),
  blocked('blocked');

  const ControlRecoveryPhase(this.wire);
  final String wire;
}

enum ControlRecoveryReason {
  none('none'),
  unknownMetadata('unknown_metadata'),
  unsupportedSchema('unsupported_schema'),
  archiveMismatch('archive_mismatch'),
  canonicalInvalid('canonical_invalid'),
  pendingInconsistent('pending_inconsistent'),
  resetTargetUnknown('reset_target_unknown'),
  sequenceUnknown('sequence_unknown'),
  sourceChanged('source_changed'),
  storageIo('storage_io'),
  liveFault('live_fault'),
  unsupportedSource('unsupported_source'),
  authPending('auth_pending'),
  deferredIos('deferred_ios');

  const ControlRecoveryReason(this.wire);
  final String wire;
}

enum ControlRecoveryOrigin {
  none('none'),
  verifiedControlOnly('verified_control_only'),
  originalCreation('original_creation'),
  legacyEmptyException('legacy_empty_exception_D228'),
  deferredIos('deferred_ios');

  const ControlRecoveryOrigin(this.wire);
  final String wire;
}

enum RecoveryProgramKind {
  bootstrapOnly('bootstrap_only'),
  authPending('auth_pending'),
  dbResetExisting('db_reset_existing');

  const RecoveryProgramKind(this.wire);
  final String wire;
}

T _enum<T>(Iterable<T> values, String Function(T) wire, Object? raw) {
  for (final value in values) {
    if (wire(value) == raw) return value;
  }
  throw const ControlV2ProtocolError('recovery_enum');
}

Map<String, Object?> _decode(String definition, Object? raw) {
  ControlV2Contract.instance.validate(definition, raw);
  return controlV2Freeze(raw) as Map<String, Object?>;
}

enum RecoveryIntakeReadStatus { present, absent, unreadable, malformed }

/// Native namespace observation only. Null inspection is not an absent vector;
/// these four readings do not replace the OWNER/UPLOAD source inventory.
final class NativeRecoveryIntake {
  NativeRecoveryIntake._(this._wire);
  factory NativeRecoveryIntake.fromWire(Object? raw) =>
      NativeRecoveryIntake._(_decode('nativeIntakeReadSet', raw));
  final Map<String, Object?> _wire;
  int get version => _wire['version'] as int;
  Map<String, RecoveryIntakeReadStatus> get reads => Map.unmodifiable({
    for (final entry in (_wire['reads'] as Map<String, Object?>).entries)
      entry.key: _enum(
        RecoveryIntakeReadStatus.values,
        (v) => v.name,
        entry.value,
      ),
  });
  Map<String, Object?> toWire() => _wire;
  @override
  String toString() => 'NativeRecoveryIntake(version=$version)';
}

/// Native observation only. Recovered is not consent, an AuthTicket, source
/// proof or permission to send. No constructor/decoder grants an execution.
final class ControlRecoveryReply {
  ControlRecoveryReply._(this._wire);
  factory ControlRecoveryReply.fromWire(Object? raw) =>
      ControlRecoveryReply._(_decode('recoveryReply', raw));
  final Map<String, Object?> _wire;

  ControlRecoveryState get state =>
      _enum(ControlRecoveryState.values, (v) => v.name, _wire['state']);
  ControlRecoveryPhase get phase =>
      _enum(ControlRecoveryPhase.values, (v) => v.wire, _wire['phase']);
  ControlRecoveryReason get reason =>
      _enum(ControlRecoveryReason.values, (v) => v.wire, _wire['reason']);
  ControlRecoveryOrigin get origin =>
      _enum(ControlRecoveryOrigin.values, (v) => v.wire, _wire['origin']);

  Map<String, Object?> get completionSession =>
      _wire['completionSession'] as Map<String, Object?>;
  String get sessionId => completionSession['sessionId'] as String;
  String get engineId => completionSession['engineId'] as String;
  String? get recoveryId => _wire['recoveryId'] as String?;
  String? get candidateEpoch => _wire['candidateEpoch'] as String?;
  String? get challenge => _wire['challenge'] as String?;
  String? get recoveryConsumerOwner =>
      _wire['recoveryConsumerOwner'] as String?;
  String? get sourceCheckId => _wire['sourceCheckId'] as String?;
  NativeRecoveryIntake? get nativeIntake => _wire['nativeIntake'] == null
      ? null
      : NativeRecoveryIntake.fromWire(_wire['nativeIntake']);
  Map<String, Object?> toWire() => _wire;

  @override
  String toString() =>
      'ControlRecoveryReply(${state.name}, ${phase.name}, ${reason.name}, ${origin.name})';
}

/// The program's immutable description, not its authority. Only the original
/// private source can later bind a verified description to a notice/consumer.
/// Parsing a public map cannot issue that private source proof.
final class RecoveryProgram {
  RecoveryProgram._(this._wire);
  factory RecoveryProgram.fromWire(Object? raw) =>
      RecoveryProgram._(_decode('recoveryProgram', raw));
  final Map<String, Object?> _wire;

  RecoveryProgramKind get kind =>
      _enum(RecoveryProgramKind.values, (v) => v.wire, _wire['kind']);
  String get dbUuid => _wire['dbUuid'] as String;
  String? get pendingOperationId => _wire['pendingOperationId'] as String?;
  String? get targetDigest => _wire['targetDigest'] as String?;
  int? get authGeneration => _wire['authGeneration'] as int?;
  String? get targetDbUuid => _wire['targetDbUuid'] as String?;
  Map<String, Object?> toWire() => _wire;

  @override
  String toString() => 'RecoveryProgram(${kind.name})';
}

enum RecoveryKeyState { present, absent }

/// Absent has no current getter; callers cannot accidentally turn it into 0.
/// A native Fault is an error envelope, not a third successful sequence reply.
sealed class ControlRecoverySequenceReply {
  ControlRecoverySequenceReply._(this._wire);
  factory ControlRecoverySequenceReply.fromWire(Object? raw) {
    final wire = _decode('recoverySequenceReply', raw);
    return wire['state'] == 'present'
        ? ExistingRecoverySequence._(wire)
        : MissingRecoverySequence._(wire);
  }
  final Map<String, Object?> _wire;
  String get recoveryId => _wire['recoveryId'] as String;
  String get scopeHash => _wire['scopeHash'] as String;
  RecoveryKeyState get keyState =>
      _enum(RecoveryKeyState.values, (v) => v.name, _wire['keyState']);
  // SHA256(UTF8(canonicalV3(existingPublicKeyJwk))), NOT SPKI hash or the
  // server's frozen body.key_id UUID. Actual ECDSA verification is CONTROL's
  // private consumer responsibility; decoding this DTO grants no approval.
  String? get existingKeyId => _wire['existingKeyId'] as String?;
  Map<String, Object?>? get existingPublicKeyJwk =>
      _wire['existingPublicKeyJwk'] as Map<String, Object?>?;
  Map<String, Object?> toWire() => _wire;
  @override
  String toString() =>
      'ControlRecoverySequenceReply(${_wire['state']}, ${keyState.name})';
}

final class ExistingRecoverySequence extends ControlRecoverySequenceReply {
  ExistingRecoverySequence._(super.wire) : super._();
  int get current => _wire['current'] as int;
}

final class MissingRecoverySequence extends ControlRecoverySequenceReply {
  MissingRecoverySequence._(super.wire) : super._();
}
