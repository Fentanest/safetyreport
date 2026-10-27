import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/local_spike_harness.dart';

Map<String, dynamic> config() => {
  'nonce_url': 'http://127.0.0.1:54329/nonce',
  'session_url': 'http://127.0.0.1:54329/session',
  'diagnostics_url': 'http://127.0.0.1:54329/diagnostics',
  'jwt': 'synthetic-jwt',
  'account_id': '11111111-1111-4111-8111-111111111111',
  'install_id': '22222222-2222-4222-8222-222222222222',
  'policy_version': 'test',
  'policy_sha256': 'a' * 64,
};
Map<String, dynamic> request(http.Request r) =>
    (jsonDecode(
              utf8.decode(
                r.headers['content-encoding'] == 'gzip'
                    ? gzip.decode(r.bodyBytes)
                    : r.bodyBytes,
              ),
            )
            as Map)
        .cast<String, dynamic>();

void main() {
  test(
    'consent nonce has no grant/connection requirement and uses public JWK',
    () async {
      final h = LocalSpikeHarness(
        config(),
        MockClient((r) async {
          final body = request(r);
          expect(body['purpose'], 'consent');
          expect(body['connection_id'], isNull);
          expect(body['dataset_key'], isNull);
          expect(body['key_public_jwk'], {'kty': 'EC'});
          return http.Response(jsonEncode({'request_hash': 'A' * 43}), 200);
        }),
      );
      expect(
        (await h.nonce({
          'public_key_jwk': {'kty': 'EC'},
        }))['request_hash'],
        'A' * 43,
      );
    },
  );
  test(
    'session refusal preserves only a code and never returns token/body text',
    () async {
      var requests = 0;
      final h = LocalSpikeHarness(
        config(),
        MockClient((r) async {
          requests++;
          expect(
            request(r)['client_reported_device'],
            contains('android_release'),
          );
          return http.Response(
            jsonEncode({
              'error': {
                'code': 'device_integrity_missing',
                'message': 'secret',
              },
            }),
            403,
          );
        }),
      );
      await expectLater(
        h.session(
          attemptId: 'attempt',
          challenge: {'challenge_id': 'challenge'},
          token: 'synthetic-token',
          device: {},
        ),
        throwsA(
          isA<SpikeHarnessFailure>().having(
            (e) => e.code,
            'code',
            'device_integrity_missing',
          ),
        ),
      );
      expect(requests, 1, reason: 'no second decode request on failure');
    },
  );
  test(
    'health ACK survives work_log failure; retry keeps batch identity',
    () async {
      var failLog = true, saved = 0;
      final sent = <Map<String, dynamic>>[];
      final h = LocalSpikeHarness(
        config(),
        MockClient((r) async {
          final body = request(r);
          sent.add(body);
          expect(r.headers['x-diagnostics-contract-version'], '1');
          expect(r.headers['authorization'], 'Bearer synthetic-jwt');
          if (body['kind'] == 'health') {
            return http.Response(
              jsonEncode({
                'contract_version': 1,
                'kind': 'health',
                'report_id': body['report_id'],
                'received_at': '2026-10-27T00:00:00Z',
              }),
              200,
            );
          }
          if (failLog) {
            return http.Response(
              '{"error":{"code":"service_unavailable"}}',
              503,
            );
          }
          return http.Response(
            jsonEncode({
              'contract_version': 1,
              'kind': 'work_log',
              'batch_id': body['batch_id'],
              'ack_seq': 1,
              'received_count': 1,
              'lost_count': 0,
              'server_time': '2026-10-27T00:00:00Z',
            }),
            200,
          );
        }),
      );
      final batch = h.diagnosticsBatch(
        attemptId: '33333333-3333-4333-8333-333333333333',
        accepted: false,
        device: {},
      );
      await expectLater(
        h.sendDiagnostics(batch, () async {
          saved++;
        }),
        throwsA(isA<SpikeHarnessFailure>()),
      );
      expect(batch['health_acked'], true);
      expect(batch['work_log_acked'], false);
      failLog = false;
      await h.sendDiagnostics(batch, () async {
        saved++;
      });
      expect(sent.map((b) => b['kind']), ['health', 'work_log', 'work_log']);
      expect(sent[1]['batch_id'], sent[2]['batch_id']);
      expect(saved, 2);
      expect(batch['work_log_acked'], true);
    },
  );
  test('HTTP 200 without matching receipt is not ACK', () async {
    final h = LocalSpikeHarness(
      config(),
      MockClient((_) async => http.Response('{}', 200)),
    );
    final batch = h.diagnosticsBatch(
      attemptId: 'attempt',
      accepted: false,
      device: {},
    );
    await expectLater(
      h.sendDiagnostics(batch, () async {}),
      throwsA(
        isA<SpikeHarnessFailure>().having(
          (e) => e.code,
          'code',
          'ack_conflict',
        ),
      ),
    );
    expect(batch['health_acked'], false);
  });
  test('canary adapter rejects remote URLs and another owner', () async {
    final c = config()..['nonce_url'] = 'https://production.invalid/nonce';
    final h = LocalSpikeHarness(
      c,
      MockClient((_) async => throw StateError('must not send')),
    );
    expect(() => h.endpoint('nonce_url'), throwsA(isA<SpikeHarnessFailure>()));
    await expectLater(
      h.sendDiagnostics({'owner_user_id': 'other'}, () async {}),
      throwsA(isA<SpikeHarnessFailure>()),
    );
  });
}
