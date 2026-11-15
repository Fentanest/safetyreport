import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/recovery/frozen_signature.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/wire.dart';

const _recovery = '00000000-0000-4000-8000-000000000003';
Map<String, Object?> _observation(Map input) => {
  'kind': 'controlRecoverySequence',
  'state': input['currentSequence'] == null ? 'absent' : 'present',
  'current': input['currentSequence'],
  'recoveryId': _recovery,
  'scopeHash': input['sessionScopeHash'],
  'keyState': input['publicKeyJwk'] == null ? 'absent' : 'present',
  'existingKeyId': input['existingKeyId'],
  'existingPublicKeyJwk': input['publicKeyJwk'],
};

void main() {
  final asset =
      jsonDecode(
            File(
              'contracts/campaign-control-v2/frozen-key-vectors.json',
            ).readAsStringSync(),
          )
          as Map;
  for (final vector in asset['cases'] as List) {
    test(
      'production frozen verifier uses exact contract vector ${vector['name']}',
      () {
        final input = vector['input'] as Map;
        final body = (input['body'] as Map).cast<String, Object?>();
        final observation = ControlRecoverySequenceReply.fromWire(
          _observation(input),
        );
        final verdict = verifyRecoveryFrozenSigningBytes(
          bytes: signingBytes('POST', '/community-ingest-v3', body),
          signature: body['signature'] as String,
          requestDigest: input['requestDigest'] as String,
          sequenceScopeHash: v3Hash(body['session_id']),
          sequence: body['sequence'] as int,
          observation: observation,
        );
        var rawValid = true;
        try {
          validateV3RawEvents(body);
        } on FormatException {
          rawValid = false;
        }
        expect(
          verdict == RecoverySignatureVerdict.verified && rawValid,
          vector['eligible'],
        );
        if (vector['name'] == 'raw_body_changed_but_original_raw_digest_kept') {
          // raw.body is deliberately outside the signature frame. A valid
          // signature must not conceal the separate raw-content rejection.
          expect(verdict, RecoverySignatureVerdict.verified);
          expect(rawValid, false);
        }
        expect(
          observation.toString(),
          isNot(contains(observation.existingKeyId ?? 'raw-key-canary')),
        );
      },
    );
  }
  test('canonical but off-curve public point cannot become a verified key', () {
    final input = (asset['cases'] as List).first['input'] as Map;
    final body = (input['body'] as Map).cast<String, Object?>();
    final invalid = {'kty': 'EC', 'crv': 'P-256', 'x': 'A' * 43, 'y': 'A' * 43};
    final native = {
      ..._observation(input),
      'existingPublicKeyJwk': invalid,
      'existingKeyId': sha256
          .convert(utf8.encode(canonicalV3(invalid)))
          .toString(),
    };
    final result = verifyRecoveryFrozenSigningBytes(
      bytes: signingBytes('POST', '/community-ingest-v3', body),
      signature: body['signature'] as String,
      requestDigest: input['requestDigest'] as String,
      sequenceScopeHash: v3Hash(body['session_id']),
      sequence: body['sequence'] as int,
      observation: ControlRecoverySequenceReply.fromWire(native),
    );
    expect(result, RecoverySignatureVerdict.keyInvalid);
  });
  test(
    'readonly JWK curve and field shape are strict before cryptographic use',
    () {
      final input = (asset['cases'] as List).first['input'] as Map;
      for (final delta in [
        <String, Object?>{'crv': 'P-384'},
        {'x': '=' * 43},
        {'private': 'forbidden'},
      ]) {
        final key = {...(input['publicKeyJwk'] as Map), ...delta};
        expect(
          () => ControlRecoverySequenceReply.fromWire({
            ..._observation(input),
            'existingPublicKeyJwk': key,
          }),
          throwsA(isA<ControlV2ProtocolError>()),
        );
      }
    },
  );
}
