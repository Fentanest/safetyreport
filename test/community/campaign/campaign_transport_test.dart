// P2-A: 실제 V3 HTTP 경계 + campaign ingest envelope의 runtime 연결.
// Mock은 http.Client 경계에서만 하고, 그 안쪽(V3Http route·JWT·timeout·응답
// 검증, V3Upload 세션·서명·ACK)은 전부 실제 코드를 탄다.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_raw_inputs.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show V3HttpCampaignTransport;
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Http;
import 'package:safetyreport/community/v3/persistence.dart' show SqlV3State;
import 'package:safetyreport/community/v3/upload.dart' show V3Upload;
import 'package:safetyreport/community/v3/wire.dart'
    show v3HashForRequest, v3SourceKey;

IssuedUploadSession testSession() => IssuedUploadSession.fromJson({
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

// DER(서명) 고정 바이트: r/s 각 32바이트 양의 정수.
Uint8List fakeDer() => Uint8List.fromList([
      0x30,
      68,
      0x02,
      32,
      ...List<int>.generate(32, (i) => i + 1),
      0x02,
      32,
      ...List<int>.generate(32, (i) => 32 - i),
    ]);

Map<String, Object?> decodeBody(http.Request request) {
  List<int> bytes = request.bodyBytes;
  if (request.headers['Content-Encoding'] == 'gzip') {
    bytes = gzip.decode(bytes);
  }
  return jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
}

void main() {
  test('V3HttpCampaignTransport는 실제 route·JWT·header로 보낸다', () async {
    final seen = <http.Request>[];
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: MockClient((request) async {
        seen.add(request);
        final body = decodeBody(request);
        return http.Response(
            jsonEncode({
              'protocol': 3,
              'request_id': body['request_id'],
              'campaign_generation': body['campaign_generation'],
              'manifest_version': body['manifest_version'],
              'page': body['page'],
              'page_sha256': body['page_sha256'],
              'stored': true,
              'committed': false,
            }),
            200);
      }),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final transport = V3HttpCampaignTransport(api);
    final ack = await transport.postManifestPage({
      'protocol': 3,
      'purpose': 'campaign',
      'campaign_generation': 1,
    });
    expect(seen, hasLength(1));
    final req = seen.single;
    expect(req.method, 'POST');
    expect(
        req.url.path, '/functions/v1/community-ingest-v3/campaign/manifest');
    expect(req.headers['Authorization'], 'Bearer tok-test');
    expect(req.headers['apikey'], 'pk-test');
    expect(req.headers['Content-Type'], 'application/json');
    expect(ack['stored'], isTrue);
  });

  test('campaign ingest envelope은 V3Upload 실제 경로로 purpose를 싣는다',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    // ingest에서 본 event를 receipts 검증에 재사용한다.
    final eventsById = <String, Map<String, Object?>>{};

    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: MockClient((request) async {
        final req = request;
        requests.add(req);
        if (req.url.path.endsWith('/community-ingest-v3/receipts')) {
          final body = decodeBody(req);
          final ids = (body['event_ids'] as List).cast<String>();
          return http.Response(
              jsonEncode({
                'protocol': 3,
                'results': [
                  for (final id in ids)
                    {
                      'event_id': id,
                      'attested': true,
                      'state': 'published',
                      'receipt_id': 'receipt-1',
                      'content': {
                        'source_report_key': v3SourceKey(eventsById[id]![
                            'source_report_id'] as String),
                        'raw_sha256':
                            (eventsById[id]!['raw'] as Map)['sha256'],
                        'supplement_sha256': eventsById[id]![
                            'supplement_sha256'],
                        'content_revision': 1,
                      },
                    },
                ],
              }),
              200);
        }
        if (req.url.path.endsWith('/community-ingest-v3')) {
          final body = decodeBody(req);
          final events = (body['events'] as List).cast<Map>();
          final event = events.single;
          eventsById[event['event_id'] as String] =
              event.cast<String, Object?>();
          final canonical =
              v3HashForRequest(body.cast<String, Object?>());
          return http.Response(
              jsonEncode({
                'protocol': 3,
                'request_id': body['request_id'],
                'request_digest': canonical,
                'dataset_revision': '1',
                'eligibility_revision': '1',
                'challenge': null,
                'results': [
                  {
                    'event_id': event['event_id'],
                    'status': 'stored',
                    'durable': true,
                    'attested': true,
                    'receipt_id': 'receipt-1',
                    'content': {
                      'source_report_key': v3SourceKey(
                          event['source_report_id'] as String),
                      'raw_sha256': (event['raw'] as Map)['sha256'],
                      'supplement_sha256': event['supplement_sha256'],
                      'content_revision': 1,
                    },
                    'parse_status': 'parsed',
                    'publication_status': 'published',
                    'not_public_reason': null,
                  },
                ],
              }),
              200);
        }
        return http.Response('{"error": {"code": "request_failed"}}', 400);
      }),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );

    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    final item = CampaignItem(
      sourceReportKey: 'a' * 64,
      rawSha256: 'd' * 64,
      supplementSha256: 'e' * 64,
      contentRevision: 1,
      state: 'candidate',
      exclusionReason: null,
    );
    final inputs = campaignRawInputs([item]);
    expect(inputs, hasLength(1));
    final upload = V3Upload(
      api: api,
      state: state,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
    );
    final result = await upload.run(
      inputs: inputs,
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      purpose: 'campaign',
      campaignGeneration: 1,
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
    );
    expect(result['sent'], 1);
    final ingest = requests
        .singleWhere((r) => r.url.path.endsWith('community-ingest-v3'));
    expect(ingest.method, 'POST');
    expect(ingest.headers['Authorization'], 'Bearer tok-test');
    final sent = decodeBody(ingest);
    expect(sent['purpose'], 'campaign');
    expect(sent['campaign_generation'], 1);
    expect(sent['manifest_version'], 'cccccccc-cccc-4ccc-cccc-cccccccccccc');
    expect(sent['run_id'], 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb');
  });
}
