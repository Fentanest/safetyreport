import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/upload_gate.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../attestation_handshake_test.dart' as attestation;
import 'upload_test.dart' as fixture;

class Device extends attestation.Provider {
  Device(this.trace);
  final List<String> trace;
  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) {
    trace.add('token');
    return super.token(
      cloudProjectNumber: cloudProjectNumber,
      requestHash: requestHash,
    );
  }
}

class Server extends fixture.Api implements AttestationTransport {
  Server(this.trace, this.device);
  final List<String> trace;
  final Device device;
  bool issued = false,
      issueAllowed = true,
      denyBatch = false,
      failProof = false;
  bool malformedSession = false, changedScope = false;
  int statusCalls = 0, nonces = 0;
  Map<String, Object?> sessionOverrides = {};
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route == 'community-account/status') {
      trace.add('status:${issued ? 'after' : 'before'}');
      statusCalls++;
      expect(body, {
        'protocol': 1,
        'connection_id': fixture.issued().scope.fields['connection_id'],
      });
      // Actual S20 status shape: issue true + batch false until issuance.
      return {
        'upload_allowed': {
          'can_issue_upload_session': {
            'allowed': issueAllowed,
            'code': issueAllowed ? 'allowed' : 'consent_required',
          },
          'can_upload_batch': {
            'allowed': issued && !denyBatch,
            'code': denyBatch
                ? 'consent_revoked'
                : issued
                ? 'allowed'
                : 'upload_session_required',
          },
        },
        'policy': {'version': 'newer-status-policy'},
        'account': {'consent_epoch': 3},
      };
    }
    trace.add(route.endsWith('/receipts') ? 'receipt' : 'batch');
    expect(issued, true, reason: 'No batch without a verified session');
    return super.post(route, body, compressed: compressed);
  }

  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> request) async {
    trace.add('nonce');
    nonces++;
    return {
      'protocol': 3,
      'challenge_id': '99999999-9999-4999-8999-999999999999',
      'key_id': fixture.issued().keyId,
      'request_hash': 'A' * 43,
      'key_fingerprint': v3Hash(device.jwk),
    };
  }

  @override
  Future<Map<String, Object?>> session(Map<String, Object?> request) async {
    trace.add('session');
    if (failProof) {
      throw const V3Failure('attestation_failed', retryable: false);
    }
    if (malformedSession) {
      return {
        'protocol': 3,
        'purpose': 'upload',
        'account_id': fixture.issued().scope.fields['account_id'],
      };
    }
    issued = true;
    final s = fixture.issued(
      overrides: changedScope ? {'writer_epoch': 8} : sessionOverrides,
    );
    return {
      'protocol': 3,
      'purpose': 'upload',
      'session_id': s.sessionId,
      'key_id': s.keyId,
      'account_id': s.scope.fields['account_id'],
      'policy_version': null,
      'policy_sha256': null,
      'issued_at': s.issuedAt.toIso8601String(),
      'expires_at': s.expiresAt.toIso8601String(),
      'renew_after': s.renewAfter.toIso8601String(),
      'upload_scope': s.scope.fields,
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> trace;
  late Device device;
  late Server server;
  setUp(() {
    trace = [];
    device = Device(trace);
    server = Server(trace, device);
  });
  Future<Map<String, int>> run() async {
    final context = fixture.issued().scope.fields;
    return V3Upload(
      runId: () async => '11111111-1111-4111-8111-111111111111',
      api: server,
      state: fixture.Memory(),
      current: () async => true,
      session: () => prepareV3UploadSession(
        api: server,
        context: context,
        owner: context['account_id'] as String,
        current: () async => true,
        prove: () =>
            AttestationHandshake(
              provider: device,
              transport: server,
              pending: attestation.Pending(),
              current: () async => true,
              delay: (_) async {},
            ).run(
              nonceScope: {
                'purpose': 'upload',
                'account_id': context['account_id'],
                'connection_id': context['connection_id'],
                'dataset_key': context['dataset_key'],
                'policy_version': null,
                'policy_sha256': null,
              },
              authGeneration: 'synthetic-login',
              cloudProjectNumber: 1,
              device: {},
              maxAttempts: 1,
            ),
      ),
      sequence: (_) async => 1,
      sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    ).run(
      inputs: [fixture.input()],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: context[k],
      },
    );
  }

  test(
    'batch gate before issuance reproduces 192 circular precondition',
    () async {
      await expectLater(
        requireV3UploadOperation(
          server,
          fixture.issued().scope.fields,
          V3UploadOperation.canUploadBatch,
        ),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'code',
            'upload_session_required',
          ),
        ),
      );
      expect(server.nonces, 0);
      expect(device.tokens, 0);
      expect(server.sent, isEmpty);
    },
  );
  test(
    'missing initial session proceeds issue gate -> nonce -> token -> session -> batch gate -> ACK/receipt',
    () async {
      final result = await run();
      expect(trace, [
        'status:before',
        'nonce',
        'token',
        'session',
        'status:after',
        'batch',
        'receipt',
      ]);
      expect(result['acked'], 1);
      expect(
        server.sent.single['policy_version'],
        'test',
        reason: 'Signing uses issued scope, not newer status',
      );
    },
  );
  test('issue false does not mint nonce/token/session or send batch', () async {
    server.issueAllowed = false;
    await expectLater(
      run(),
      throwsA(
        isA<V3Failure>().having((e) => e.code, 'code', 'consent_required'),
      ),
    );
    expect(trace, ['status:before']);
    expect(device.tokens, 0);
    expect(server.sent, isEmpty);
  });
  test(
    'proof failure never falls through to batch or legacy transport',
    () async {
      server.failProof = true;
      await expectLater(run(), throwsA(isA<V3Failure>()));
      expect(trace, ['status:before', 'nonce', 'token', 'session']);
      expect(server.sent, isEmpty);
    },
  );
  test('malformed session cannot authorize a batch', () async {
    server.malformedSession = true;
    await expectLater(run(), throwsFormatException);
    expect(server.sent, isEmpty);
  });
  test(
    'revocation after proof is checked again before signing/upload',
    () async {
      server.denyBatch = true;
      await expectLater(
        run(),
        throwsA(
          isA<V3Failure>().having((e) => e.code, 'code', 'consent_revoked'),
        ),
      );
      expect(trace.last, 'status:after');
      expect(server.sent, isEmpty);
    },
  );
  test('issued writer mismatch cannot be replaced by current status', () async {
    server.changedScope = true;
    await expectLater(
      run(),
      throwsA(
        isA<V3Failure>().having((e) => e.code, 'code', 'context_mismatch'),
      ),
    );
    expect(server.statusCalls, 1);
    expect(server.sent, isEmpty);
  });
  for (final field in [
    'consent_epoch',
    'policy_version',
    'account_id',
    'dataset_key',
    'connection_id',
    'consent_grant_id',
  ]) {
    test(
      'issued $field must match authorized scope without status overwriting it',
      () async {
        server.sessionOverrides = {
          field: field == 'consent_epoch'
              ? 4
              : field == 'policy_version'
              ? 'other'
              : field == 'dataset_key'
              ? 'b' * 64
              : '88888888-8888-4888-8888-888888888888',
        };
        await expectLater(
          run(),
          throwsA(anyOf(isA<V3Failure>(), isA<FormatException>())),
        );
        expect(server.statusCalls, 1);
        expect(server.sent, isEmpty);
      },
    );
  }
}
