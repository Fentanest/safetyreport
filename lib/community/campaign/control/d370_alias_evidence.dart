import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'control_recovery_types.dart';
import 'control_v2_codec.dart';

const d370AliasKind = 'android_d370_alias_recheck_v1';
const d370AliasIntakeFormat = 'legacy-adoption-intake-v3';

String d370Digest(Object value) =>
    sha256.convert(utf8.encode(controlV2Canonical(value))).toString();

/// The native proposal carries the unchanged original read set and the
/// separately verified evaluation. It authorizes no OWNER writes.
sealed class D370AliasEvidence {
  const D370AliasEvidence(this.original, this.evaluation);

  final NativeRecoveryIntake original;
  final NativeRecoveryIntake evaluation;

  static D370AliasEvidence fromWire(Map<String, Object?> value) {
    ControlV2Contract.instance.validate('d370AliasReply', value);
    if (value['sealed'] case final Map raw) {
      final receipt = Map<String, Object?>.from(raw);
      final digest = value['receiptDigest'] as String;
      if (d370Digest(receipt) != digest) {
        throw const ControlV2ProtocolError('d370_receipt_digest');
      }
      return D370AliasSealed._(
        NativeRecoveryIntake.fromWire(receipt['originalNativeRead']),
        NativeRecoveryIntake.fromWire(receipt['evaluationNativeRead']),
        digest,
        controlV2Freeze(receipt) as Map<String, Object?>,
      );
    }
    return D370AliasProposal._(
      NativeRecoveryIntake.fromWire(value['originalNativeRead']),
      NativeRecoveryIntake.fromWire(value['evaluationNativeRead']),
      value['challenge'] as String,
    );
  }
}

final class D370AliasProposal extends D370AliasEvidence {
  const D370AliasProposal._(super.original, super.evaluation, this.challenge);
  final String challenge;
}

final class D370AliasSealed extends D370AliasEvidence {
  const D370AliasSealed._(
    super.original,
    super.evaluation,
    this.digest,
    this.receipt,
  );

  final String digest;
  final Map<String, Object?> receipt;

  Map<String, Object?> get intake => receipt['intake'] as Map<String, Object?>;
  String get operationId => receipt['operationId'] as String;
  String get dbUuid => receipt['dbUuid'] as String;
  String get installationId => receipt['installationId'] as String;
  String get logicalStore => receipt['logicalStore'] as String;
  String get ownerDigest => receipt['ownerDigest'] as String;

  String get ownerEnvelope => controlV2Canonical({
    ...intake,
    'receiptDigest': digest,
    'pinSha256': receipt['pinSha256'],
    'originalNativeRead': original.toWire(),
    'evaluationNativeRead': evaluation.toWire(),
    'androidOwnerEvidence': {'version': 2, 'digest': ownerDigest},
  });
}

Map<String, Object?> decodeD370OwnerEnvelope(Object? value) {
  if (value is! Map) throw const ControlV2ProtocolError('d370_envelope');
  final fields = Map<String, Object?>.from(value);
  final intake = Map<String, Object?>.from(fields);
  for (final key in ['receiptDigest', 'pinSha256']) {
    final hash = intake.remove(key);
    if (hash is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      throw const ControlV2ProtocolError('d370_envelope');
    }
  }
  final original = NativeRecoveryIntake.fromWire(
    intake.remove('originalNativeRead'),
  );
  final evaluation = NativeRecoveryIntake.fromWire(
    intake.remove('evaluationNativeRead'),
  );
  final marker = intake.remove('androidOwnerEvidence');
  ControlV2Contract.instance.validate('d370AliasIntake', intake);
  final owner = intake['owner'] as Map;
  final readSet = intake['readSet'] as Map;
  final reads = readSet['reads'] as Map;
  if (marker is! Map ||
      marker.length != 2 ||
      marker['version'] != 2 ||
      marker['digest'] != owner['digest'] ||
      readSet['version'] != 2 ||
      reads['personalAccountChangePhase'] != 'absent' ||
      reads['personalAccountChangePending'] != 'absent' ||
      reads.values.any((status) => status != 'present' && status != 'absent') ||
      (reads['canonicalUuid'] == 'present') != (owner['incarnation'] != null) ||
      (owner['incarnation'] != null &&
          owner['incarnation'] != fields['dbUuid'])) {
    throw const ControlV2ProtocolError('d370_envelope');
  }
  for (final entry in original.reads.entries) {
    final checked = evaluation.reads[entry.key];
    if (reads[entry.key] != checked?.name ||
        (entry.key == 'activationTrace'
            ? entry.value != RecoveryIntakeReadStatus.malformed ||
                  checked != RecoveryIntakeReadStatus.present
            : checked != entry.value)) {
      throw const ControlV2ProtocolError('d370_envelope');
    }
  }
  return fields;
}
