// P2-A 제품 배선: sessionFactory→prepareV3UploadSession,
// campaignDeviceSign native 경계, V3Http current fence.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show campaignDeviceSign, campaignSessionFactory;
import 'package:safetyreport/community/v3/client.dart' show V3Http;

IssuedUploadSession issuedFixture(Map<String, Object?> scope) =>
    IssuedUploadSession.fromJson({
      'protocol': 3,
      'purpose': 'upload',
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '22222222-2222-4222-8222-222222222222',
      'account_id': scope['account_id'],
      'policy_version': 'test',
      'issued_at': '2026-10-28T00:00:00Z',
      'renew_after': '2026-10-28T00:50:00Z',
      'expires_at': '2026-10-28T01:00:00Z',
      'upload_scope': scope,
    });

Map<String, Object?> sessionScope() => {
      'account_id': '33333333-3333-4333-8333-333333333333',
      'dataset_key': 'a' * 64,
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'consent_epoch': 3,
      'writer_epoch': 7,
      'policy_version': 'test',
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('campaignSessionFactory는 실제 prepareV3UploadSession을 잇는다',
      () async {
    var proveCalls = 0;
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('/community-account/status')) {
          return http.Response(
              jsonEncode({
                'protocol': 1,
                'upload_allowed': {
                  'can_issue_upload_session': {
                    'allowed': true,
                    'code': 'allowed',
                  },
                  'can_upload_batch': {'allowed': true, 'code': 'allowed'},
                },
                'account': {'consent_epoch': 3},
              }),
              200);
        }
        return http.Response('{"error": {"code": "request_failed"}}', 400);
      }),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final factory = campaignSessionFactory(
      api: api,
      context: {
        ...sessionScope(),
        'connection_id': sessionScope()['connection_id'],
      },
      owner: '33333333-3333-4333-8333-333333333333',
      prove: () async {
        proveCalls++;
        return {
          'protocol': 3,
          'purpose': 'upload',
          'session_id': '11111111-1111-4111-8111-111111111111',
          'key_id': '22222222-2222-4222-8222-222222222222',
          'account_id': '33333333-3333-4333-8333-333333333333',
          'policy_version': 'test',
          'issued_at': '2026-10-28T00:00:00Z',
          'renew_after': '2026-10-28T00:50:00Z',
          'expires_at': '2026-10-28T01:00:00Z',
          'upload_scope': sessionScope(),
        };
      },
      current: () async => true,
    );
    final issued = await factory();
    expect(proveCalls, 1);
    expect(issued.sessionId, '11111111-1111-4111-8111-111111111111');
    expect(issued.scope.fields['dataset_key'], 'a' * 64);
  });

  test('campaignDeviceSign은 native provider DER 계약을 그대로 전달한다',
      () async {
    const channel =
        MethodChannel('com.fentanest.mysafetyreport/attestation');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      expect(call.method, 'sign');
      expect((call.arguments as Map)['bytes'], isA<Uint8List>());
      return Uint8List.fromList([0x30, 68, ...List.filled(68, 7)]);
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });
    final out = await campaignDeviceSign()(Uint8List.fromList([1, 2, 3]));
    expect(out, Uint8List.fromList([0x30, 68, ...List.filled(68, 7)]));
    expect(calls, hasLength(1));
  });
}
