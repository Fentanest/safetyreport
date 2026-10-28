import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';

// Synthetic identifiers; shape follows the stored 193 upload response.
// Never commit the real account/session response used for local reproduction.
Map<String, Object?> response() =>
    (jsonDecode(
              File(
                'test/fixtures/v3/upload-session-null-policy.json',
              ).readAsStringSync(),
            )
            as Map)
        .cast<String, Object?>();

void main() {
  for (final top in [null, '2026-10-21.1']) {
    test(
      'nullable or matching top policy retains authoritative upload scope: $top',
      () {
        final json = response()..['policy_version'] = top;
        final issued = IssuedUploadSession.fromJson(json);
        expect(issued.scope.fields['policy_version'], '2026-10-21.1');
        expect(
          issued.expiresAt.difference(issued.issuedAt),
          const Duration(hours: 1),
        );
        expect(
          issued.renewAfter.difference(issued.issuedAt),
          const Duration(minutes: 50),
        );
        (json['upload_scope'] as Map)['policy_version'] = 'mutated';
        expect(issued.signingScope['policy_version'], '2026-10-21.1');
      },
    );
  }
  for (final invalid in ['other', false, 1, '']) {
    test(
      'conflicting or malformed non-null top policy is rejected: $invalid',
      () {
        expect(
          () => IssuedUploadSession.fromJson(
            response()..['policy_version'] = invalid,
          ),
          throwsFormatException,
        );
      },
    );
  }
  test('required top key still must exist', () {
    expect(
      () => IssuedUploadSession.fromJson(response()..remove('policy_version')),
      throwsFormatException,
    );
  });
  test('top policy cannot replace missing or invalid upload scope policy', () {
    final json = response()..['policy_version'] = '2026-10-21.1';
    (json['upload_scope'] as Map)['policy_version'] = null;
    expect(() => IssuedUploadSession.fromJson(json), throwsFormatException);
  });
  test('nullable top does not weaken account/epoch/time checks', () {
    expect(
      () => IssuedUploadSession.fromJson(
        response()..['account_id'] = '66666666-6666-4666-8666-666666666666',
      ),
      throwsFormatException,
    );
    final epoch = response();
    (epoch['upload_scope'] as Map)['consent_epoch'] = 2.5;
    expect(() => IssuedUploadSession.fromJson(epoch), throwsFormatException);
    expect(
      () => IssuedUploadSession.fromJson(
        response()..['expires_at'] = '2026-10-28T11:00:01.123456Z',
      ),
      throwsFormatException,
    );
  });
  test('consent proof still requires non-null policy and hash', () {
    final upload = response();
    final consent = <String, Object?>{
      'protocol': 3,
      'purpose': 'consent',
      'account_id': upload['account_id'],
      'proof_id': '77777777-7777-4777-8777-777777777777',
      'challenge_id': '88888888-8888-4888-8888-888888888888',
      'key_id': upload['key_id'],
      'policy_version': '2026-10-21.1',
      'policy_sha256': 'b' * 64,
      'issued_at': upload['issued_at'],
      'expires_at': '2026-10-28T10:10:00.123456Z',
    };
    expect(
      IssuedConsentProof.fromJson(consent).fields['policy_version'],
      '2026-10-21.1',
    );
    for (final value in [null, 1, false, '']) {
      expect(
        () =>
            IssuedConsentProof.fromJson({...consent, 'policy_version': value}),
        throwsFormatException,
      );
    }
    expect(
      () => IssuedConsentProof.fromJson({...consent, 'policy_sha256': null}),
      throwsFormatException,
    );
  });
  test('safe actual-response fixture conforms to owner schema', () async {
    final result = await Process.run('python3', [
      '-c',
      "import json,jsonschema;from pathlib import Path;jsonschema.Draft202012Validator(json.loads(Path('contracts/community-ingest-v3/session.schema.json').read_text())).validate(json.loads(Path('test/fixtures/v3/upload-session-null-policy.json').read_text()))",
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }, tags: ['v3-external']);
}
