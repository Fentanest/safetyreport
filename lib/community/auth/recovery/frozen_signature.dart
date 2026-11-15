// Local frozen signing-key continuity only. This result never authorizes upload,
// recovery approval, a new AuthTicket or rewriting/re-signing an old request.
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';
import '../../campaign/control/control_recovery_types.dart';
import '../../v3/canonical.dart';
import '../../v3/recovery_frozen_snapshot.dart';

enum RecoverySignatureVerdict {
  verified,
  counterMissing,
  keyMissing,
  keyInvalid,
  fingerprintMismatch,
  scopeMismatch,
  counterTooSmall,
  digestMismatch,
  signatureInvalid,
}

BigInt _integer(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

List<int>? _strictBase64(String encoded, int length) {
  if (encoded.length != (length * 8 + 5) ~/ 6 ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(encoded)) {
    return null;
  }
  try {
    final bytes = base64Url.decode(base64Url.normalize(encoded));
    if (bytes.length != length ||
        base64UrlEncode(bytes).replaceAll('=', '') != encoded) {
      return null;
    }
    return bytes;
  } catch (_) {
    return null;
  }
}

/// Consumes the actual UPLOAD reader's immutable original payload. That reader
/// checks raw.body size/hash separately, outside the signature framing. Neither
/// this function nor its primitive creates keys, allocates sequence, signs,
/// opens SQL, makes network requests, or proves the remaining source inventory.
RecoverySignatureVerdict verifyRecoveryFrozenPayload(
  RecoveryFrozenSigningPayload payload,
  ControlRecoverySequenceReply observation,
) => verifyRecoveryFrozenSigningBytes(
  bytes: payload.signingBytes,
  signature: payload.signature,
  requestDigest: payload.requestDigest,
  sequenceScopeHash: payload.sequenceScopeHash,
  sequence: payload.sequence,
  observation: observation,
);

/// Pure cryptographic predicate, deliberately not a source-proof constructor.
/// The production source must also validate the complete original A/F inventory,
/// raw content and references, original pending program and native key stability.
RecoverySignatureVerdict verifyRecoveryFrozenSigningBytes({
  required List<int> bytes,
  required String signature,
  required String requestDigest,
  required String sequenceScopeHash,
  required int sequence,
  required ControlRecoverySequenceReply observation,
}) {
  if (observation is! ExistingRecoverySequence) {
    return RecoverySignatureVerdict.counterMissing;
  }
  if (observation.scopeHash != sequenceScopeHash) {
    return RecoverySignatureVerdict.scopeMismatch;
  }
  if (sequence <= 0 ||
      sequence > 9007199254740991 ||
      observation.current < sequence) {
    return RecoverySignatureVerdict.counterTooSmall;
  }
  final jwk = observation.existingPublicKeyJwk;
  if (observation.keyState != RecoveryKeyState.present || jwk == null) {
    return RecoverySignatureVerdict.keyMissing;
  }
  if (sha256.convert(utf8.encode(canonicalV3(jwk))).toString() !=
      observation.existingKeyId) {
    return RecoverySignatureVerdict.fingerprintMismatch;
  }
  final xBytes = _strictBase64(jwk['x'] as String, 32);
  final yBytes = _strictBase64(jwk['y'] as String, 32);
  if (jwk['kty'] != 'EC' ||
      jwk['crv'] != 'P-256' ||
      xBytes == null ||
      yBytes == null) {
    return RecoverySignatureVerdict.keyInvalid;
  }
  final domain = ECDomainParameters('prime256v1');
  final x = _integer(xBytes), y = _integer(yBytes);
  final prime = BigInt.parse(
    'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
    radix: 16,
  );
  // createPoint does not validate the curve equation in PointyCastle. Check
  // canonical coordinates and the exact P-256 equation before constructing it.
  if (x >= prime ||
      y >= prime ||
      (y * y) % prime !=
          (x * x * x +
                  domain.curve.a!.toBigInteger()! * x +
                  domain.curve.b!.toBigInteger()!) %
              prime) {
    return RecoverySignatureVerdict.keyInvalid;
  }
  if (sha256.convert(bytes).toString() != requestDigest) {
    return RecoverySignatureVerdict.digestMismatch;
  }
  final encoded = _strictBase64(signature, 64);
  if (encoded == null) return RecoverySignatureVerdict.signatureInvalid;
  final r = _integer(encoded.sublist(0, 32)), s = _integer(encoded.sublist(32));
  if (r <= BigInt.zero || s <= BigInt.zero || r >= domain.n || s >= domain.n) {
    return RecoverySignatureVerdict.signatureInvalid;
  }
  try {
    final point = domain.curve.createPoint(x, y);
    if (point.isInfinity) return RecoverySignatureVerdict.keyInvalid;
    final verifier = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter(ECPublicKey(point, domain)));
    return verifier.verifySignature(
          Uint8List.fromList(bytes),
          ECSignature(r, s),
        )
        ? RecoverySignatureVerdict.verified
        : RecoverySignatureVerdict.signatureInvalid;
  } on ArgumentError {
    return RecoverySignatureVerdict.signatureInvalid;
  }
}
