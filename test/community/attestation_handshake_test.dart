import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:community_attestation/community_attestation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import '../../contracts/community-ingest-v3/runtime/canonical.dart';

class Provider implements AttestationProvider {
  int tokens = 0;
  final jwk = {'kty': 'EC', 'crv': 'P-256', 'x': 'A' * 43, 'y': 'B' * 43};
  @override
  Future<Map<String, Object?>> key() async => {'public_key_jwk': jwk};
  @override
  Future<Uint8List> sign(Uint8List b) async => b;
  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) async => 'synthetic-${++tokens}';
}

class Pending implements AttestationPendingStore {
  Map<String, Object?>? request;
  @override
  Future<Map<String, Object?>?> load(String s) async => request;
  @override
  Future<void> save(String s, Map<String, Object?> r) async {
    request = Map.from(r);
  }

  @override
  Future<void> clear(String s) async {
    request = null;
  }
}

class Transport implements AttestationTransport {
  Transport(this.provider, this.failure);
  final Provider provider;
  final AttestationRetryMode failure;
  bool loseResponse = false;
  void Function()? onResponse;
  int nonces = 0;
  final sent = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> r) async => {
    'protocol': 3,
    'challenge_id':
        '22222222-2222-4222-8222-${(++nonces).toString().padLeft(12, '0')}',
    'key_id': '33333333-3333-4333-8333-333333333333',
    'request_hash': 'A' * 43,
    'key_fingerprint': sha256
        .convert(utf8.encode(canonicalV3(provider.jwk)))
        .toString(),
  };
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> r) async {
    sent.add(Map.from(r));
    if (sent.length == 1 && loseResponse) {
      throw TimeoutException('synthetic response loss');
    }
    if (sent.length == 1) {
      throw AttestationExchangeFailure(
        'attestation_unavailable',
        retryable: true,
        mode: failure,
        retryAfter: Duration.zero,
      );
    }
    onResponse?.call();
    return {
      'protocol': 3,
      'purpose': 'consent',
      'account_id': '11111111-1111-4111-8111-111111111111',
      'challenge_id': r['challenge_id'],
      'key_id': '33333333-3333-4333-8333-333333333333',
      'policy_version': 'synthetic',
      'policy_sha256': 'a' * 64,
      'proof_id': '44444444-4444-4444-8444-444444444444',
      'issued_at': '2026-10-27T00:00:00Z',
      'expires_at': '2026-10-27T00:10:00Z',
    };
  }
}

void main() {
  for (final mode in AttestationRetryMode.values) {
    test(
      'retry mode ${mode.name} preserves or replaces the complete request',
      () async {
        final provider = Provider(), pending = Pending();
        final transport = Transport(provider, mode);
        await AttestationHandshake(
          provider: provider,
          transport: transport,
          pending: pending,
          current: () async => true,
          delay: (_) async {},
        ).run(
          nonceScope: {
            'purpose': 'consent',
            'account_id': '11111111-1111-4111-8111-111111111111',
            'policy_version': 'synthetic',
            'policy_sha256': 'a' * 64,
          },
          authGeneration: 'login-1',
          cloudProjectNumber: 1,
          device: {},
        );
        expect(pending.request, isNull);
        if (mode == AttestationRetryMode.sameRequest) {
          expect(transport.sent[0], transport.sent[1]);
          expect(provider.tokens, 1);
          expect(transport.nonces, 1);
        } else {
          expect(
            transport.sent[0]['request_id'],
            isNot(transport.sent[1]['request_id']),
          );
          expect(
            transport.sent[0]['attempt_id'],
            isNot(transport.sent[1]['attempt_id']),
          );
          expect(
            transport.sent[0]['integrity_token'],
            isNot(transport.sent[1]['integrity_token']),
          );
          expect(provider.tokens, 2);
          expect(transport.nonces, 2);
        }
      },
    );
  }
  const account = '11111111-1111-4111-8111-111111111111';
  final scope = <String, Object?>{
    'purpose': 'consent',
    'account_id': account,
    'policy_version': 'synthetic',
    'policy_sha256': 'a' * 64,
  };
  for (final loss in [false, true]) {
    test(
      'durable request resumes after ${loss ? 'response loss' : 'same_request limit'}',
      () async {
        final provider = Provider(), pending = Pending();
        final transport = Transport(provider, AttestationRetryMode.sameRequest)
          ..loseResponse = loss;
        Future<Map<String, Object?>> run() =>
            AttestationHandshake(
              provider: provider,
              transport: transport,
              pending: pending,
              current: () async => true,
              delay: (_) async {},
            ).run(
              nonceScope: scope,
              authGeneration: 'login-1',
              cloudProjectNumber: 1,
              device: {},
              maxAttempts: 1,
            );
        await expectLater(
          run(),
          throwsA(
            loss ? isA<TimeoutException>() : isA<AttestationExchangeFailure>(),
          ),
        );
        expect(pending.request, isNotNull);
        await run();
        expect(jsonEncode(transport.sent[0]), jsonEncode(transport.sent[1]));
        expect(provider.tokens, 1);
        expect(transport.nonces, 1);
        expect(pending.request, isNull);
      },
    );
  }
  test(
    'account changes during response prevents accepting proof and clears pending',
    () async {
      final provider = Provider(), pending = Pending();
      var current = true;
      final transport = Transport(provider, AttestationRetryMode.sameRequest)
        ..onResponse = () {
          current = false;
        };
      await expectLater(
        AttestationHandshake(
          provider: provider,
          transport: transport,
          pending: pending,
          current: () async => current,
          delay: (_) async {},
        ).run(
          nonceScope: scope,
          authGeneration: 'login-1',
          cloudProjectNumber: 1,
          device: {},
        ),
        throwsA(
          isA<AttestationExchangeFailure>().having(
            (e) => e.code,
            'code',
            'context_mismatch',
          ),
        ),
      );
      expect(pending.request, isNull);
    },
  );
  test(
    'server-issued upload scope is immutable and never inherits a newer status',
    () {
      final remote = <String, Object?>{
        'account_id': '11111111-1111-4111-8111-111111111111',
        'dataset_key': 'a' * 64,
        'connection_id': '22222222-2222-4222-8222-222222222222',
        'consent_grant_id': '33333333-3333-4333-8333-333333333333',
        'consent_epoch': 2,
        'writer_epoch': 3,
        'policy_version': '2026-10-21.1',
      };
      final scope = IssuedUploadScope.fromJson(remote);
      remote['writer_epoch'] = 99;
      expect(scope.fields['writer_epoch'], 3);
      expect(() => scope.fields['writer_epoch'] = 99, throwsUnsupportedError);
      expect(
        () => IssuedUploadScope.fromJson({...remote, 'consent_epoch': 2.5}),
        throwsFormatException,
      );
    },
  );
  test(
    'onRequest sees the session attempt id before it is sent, even on rejection',
    () async {
      final provider = Provider(), pending = Pending();
      final seen = <Map<String, Object?>>[];
      final transport = _RecordingTransport(provider);
      Future<Map<String, Object?>> run() => AttestationHandshake(
            provider: provider,
            transport: transport,
            pending: pending,
            current: () async => true,
            delay: (_) async {},
          ).run(
            onRequest: (request) async {
              seen.add(Map<String, Object?>.from(request));
            },
            nonceScope: {
              'purpose': 'upload',
              'account_id': '11111111-1111-4111-8111-111111111111',
              'policy_version': 'synthetic',
              'policy_sha256': 'a' * 64,
            },
            authGeneration: 'login-1',
            cloudProjectNumber: 1,
            device: const {'manufacturer': 'synthetic'},
          );
      // First attempt is rejected: onRequest still recorded the attempt.
      await expectLater(run(), throwsA(isA<AttestationExchangeFailure>()));
      expect(seen, hasLength(1));
      expect(seen.single['attempt_id'], isA<String>());
      expect(transport.sent, hasLength(1));
      expect(transport.sent.single['attempt_id'], seen.single['attempt_id']);
      // Retry mints a fresh attempt id and reports it too.
      await run();
      expect(transport.sent, hasLength(2));
      expect(seen, hasLength(2));
      expect(seen[1]['attempt_id'], isA<String>());
      expect(seen[1]['attempt_id'], isNot(seen[0]['attempt_id']));
      expect(transport.sent[1]['attempt_id'], seen[1]['attempt_id']);
    },
  );
}

class _RecordingTransport implements AttestationTransport {
  _RecordingTransport(this.provider);
  final Provider provider;
  final sent = <Map<String, Object?>>[];
  var calls = 0;
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> r) async => {
        'protocol': 3,
        'challenge_id': '22222222-2222-4222-8222-000000000001',
        'key_id': '33333333-3333-4333-8333-333333333333',
        'request_hash': 'A' * 43,
        'key_fingerprint': sha256
            .convert(utf8.encode(canonicalV3(provider.jwk)))
            .toString(),
      };
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> r) async {
    sent.add(Map<String, Object?>.from(r));
    calls++;
    if (calls == 1) {
      throw const AttestationExchangeFailure('attestation_rejected',
          retryable: false);
    }
    return {
      'protocol': 3,
      'purpose': 'upload',
      'account_id': '11111111-1111-4111-8111-111111111111',
      'challenge_id': r['challenge_id'],
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '33333333-3333-4333-8333-333333333333',
      'policy_version': 'synthetic',
      'policy_sha256': 'a' * 64,
      'proof_id': '44444444-4444-4444-8444-444444444444',
      'issued_at': '2026-10-27T00:00:00Z',
      'expires_at': '2026-10-27T01:00:00Z',
      'renew_after': '2026-10-27T00:50:00Z',
      'upload_scope': {
        'account_id': '11111111-1111-4111-8111-111111111111',
        'dataset_key': 'a' * 64,
        'connection_id': '55555555-5555-4555-8555-555555555555',
        'consent_grant_id': '66666666-6666-4666-8666-666666666666',
        'consent_epoch': 3,
        'writer_epoch': 7,
        'policy_version': 'synthetic',
      },
    };
  }
}
