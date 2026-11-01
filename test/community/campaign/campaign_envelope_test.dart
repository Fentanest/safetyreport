// M1c item1: envelope purpose=campaign + generation + manifest_version.
// 일반 업로드는 그대로 purpose=upload·둘 다 null이다 (회귀 0).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/v3/wire.dart';

IssuedUploadSession issued() => IssuedUploadSession.fromJson({
      'protocol': 3,
      'purpose': 'upload',
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '22222222-2222-4222-8222-222222222222',
      'account_id': '33333333-3333-4333-8333-333333333333',
      'policy_version': 'test',
      'issued_at': '2026-10-28T00:00:00Z',
      'renew_after': '2026-10-28T00:50:00Z',
      'expires_at': '2026-10-28T01:00:00Z',
      'upload_scope': {
        'account_id': '33333333-3333-4333-8333-333333333333',
        'dataset_key': 'a' * 64,
        'connection_id': '55555555-5555-4555-8555-555555555555',
        'consent_grant_id': '66666666-6666-4666-8666-666666666666',
        'consent_epoch': 3,
        'writer_epoch': 7,
        'policy_version': 'test',
      },
    });

Map<String, Object?> campaignEvent(String id) => {
      'event_id': 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
      'source_report_id': id,
      'raw': {
        'body': '{}',
        'size': 2,
        'sha256':
            '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77ea97d3d95c01e8a9722',
      },
      'supplement_sha256':
          '44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77ea97d3d95c01e8a9722',
    };

void main() {
  test('일반 업로드 envelope은 purpose=upload·generation/version null 그대로',
      () {
    final body = v3Envelope(
      session: issued(),
      events: [campaignEvent('r1')],
      sequence: 1,
      runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      version: '2.7.0',
      trigger: 'manual',
    );
    expect(body['purpose'], 'upload');
    expect(body['campaign_generation'], isNull);
    expect(body['manifest_version'], isNull);
    expect(body['run_id'], 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb');
  });

  test('campaign envelope은 purpose·generation·manifest_version을 싣는다', () {
    const manifestVersion = 'cccccccc-cccc-4ccc-cccc-cccccccccccc';
    final body = v3Envelope(
      session: issued(),
      events: [campaignEvent('r1')],
      sequence: 2,
      runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      version: '2.7.0',
      trigger: 'manual',
      purpose: 'campaign',
      campaignGeneration: 1,
      manifestVersion: manifestVersion,
    );
    expect(body['purpose'], 'campaign');
    expect(body['campaign_generation'], 1);
    expect(body['manifest_version'], manifestVersion);
    expect(body['run_id'], 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb');
  });

  test('campaign envelope 필드는 계약 vectors와 일치한다', () {
    // 계약 required 키(서명은 sign 단계에서 붙으므로 제외)와 목적 enum 대조.
    final schema = jsonDecode(File(
            'contracts/community-ingest-v3/envelope.schema.json')
        .readAsStringSync()) as Map;
    final required =
        (schema['required'] as List).cast<String>().toSet()..remove('signature');
    final body = v3Envelope(
      session: issued(),
      events: [campaignEvent('r1')],
      sequence: 1,
      runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      version: '2.7.0',
      trigger: 'manual',
      purpose: 'campaign',
      campaignGeneration: 2,
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
    );
    for (final key in required) {
      expect(body.containsKey(key), isTrue, reason: 'envelope.$key');
    }
    final purposeEnum =
        ((schema['properties'] as Map)['purpose'] as Map)['enum'] as List;
    expect(purposeEnum, contains('campaign'));
    expect(purposeEnum, contains('upload'));
  });
}
