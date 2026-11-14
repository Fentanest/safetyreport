import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';
import 'package:safetyreport/community/v3/canonical.dart';

import '../../../support/control_v2_golden_driver.dart';

BigInt _integer(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

bool _signatureValid(Map row) {
  try {
    final jwk = row['publicKeyJwk'] as Map;
    final body = (row['body'] as Map).cast<String, Object?>();
    final encoded = body['signature'] as String;
    if (!RegExp(r'^[A-Za-z0-9_-]{86}$').hasMatch(encoded)) return false;
    final domain = ECDomainParameters('prime256v1');
    final point = domain.curve.createPoint(
      _integer(base64Url.decode(base64Url.normalize(jwk['x'] as String))),
      _integer(base64Url.decode(base64Url.normalize(jwk['y'] as String))),
    );
    final signature = base64Url.decode(
      base64Url.normalize(body['signature'] as String),
    );
    if (signature.length != 64) return false;
    if (base64UrlEncode(signature).replaceAll('=', '') != encoded) return false;
    final r = _integer(signature.sublist(0, 32));
    final s = _integer(signature.sublist(32));
    if (r <= BigInt.zero ||
        s <= BigInt.zero ||
        r >= domain.n ||
        s >= domain.n) {
      return false;
    }
    final verifier = ECDSASigner(SHA256Digest())
      ..init(false, PublicKeyParameter(ECPublicKey(point, domain)));
    return verifier.verifySignature(
      Uint8List.fromList(signingBytes('POST', '/community-ingest-v3', body)),
      ECSignature(r, s),
    );
  } catch (_) {
    return false;
  }
}

void main() {
  // Contract-vector interoperability only, not the not-yet-built source/keystore.
  final asset = loadControlV2Asset('frozen-key-vectors.json');
  test(
    'key fingerprint is canonical JWK SHA, distinct from SPKI and server UUID',
    () {
      final jwk = asset['publicKeyJwk'];
      expect(canonicalV3(jwk), asset['canonicalJwk']);
      expect(
        sha256.convert(utf8.encode(canonicalV3(jwk))).toString(),
        asset['canonicalJwkSha256'],
      );
      expect(asset['canonicalJwkSha256'], isNot(asset['spkiSha256']));
      final row = (asset['cases'] as List).first['input'] as Map;
      expect(row['existingKeyId'], isNot(row['body']['key_id']));
      expect(
        utf8.decode(
          signingBytes(
            'POST',
            '/community-ingest-v3',
            (row['body'] as Map).cast<String, Object?>(),
          ),
        ),
        asset['signingBytesUtf8'],
      );
    },
  );

  for (final vector in asset['cases'] as List) {
    test('frozen signature asset: ${vector['name']}', () {
      final row = vector['input'] as Map;
      final body = row['body'] as Map;
      final verified = _signatureValid(row);
      if (vector.containsKey('signatureValid')) {
        expect(verified, vector['signatureValid']);
      }
      final rawValid = (body['events'] as List).every((event) {
        final raw = event['raw'] as Map;
        final bytes = utf8.encode(raw['body'] as String);
        return bytes.length == raw['size'] &&
            sha256.convert(bytes).toString() == raw['sha256'];
      });
      final jwk = row['publicKeyJwk'];
      final eligible =
          verified &&
          rawValid &&
          jwk != null &&
          sha256.convert(utf8.encode(canonicalV3(jwk))).toString() ==
              row['existingKeyId'] &&
          sha256
                  .convert(
                    signingBytes(
                      'POST',
                      '/community-ingest-v3',
                      body.cast<String, Object?>(),
                    ),
                  )
                  .toString() ==
              row['requestDigest'] &&
          sha256
                  .convert(utf8.encode(canonicalV3(body['session_id'])))
                  .toString() ==
              row['sessionScopeHash'] &&
          row['currentSequence'] != null &&
          (row['currentSequence'] as int) >= (body['sequence'] as int);
      expect(eligible, vector['eligible']);
    });
  }
}
