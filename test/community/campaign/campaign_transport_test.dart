// P2-A/D: 실제 V3 HTTP 경계 + campaign ingest의 V3Upload runtime 연결 +
// normal/campaign 공유 state·sequence 분리.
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
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show V3HttpCampaignTransport;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/v3/client.dart' show V3Http;
import 'package:safetyreport/community/v3/persistence.dart'
    show SqlV3State, V3StorageWait;
import 'package:safetyreport/community/v3/source_queue.dart'
    show v3ReadyInput;
import 'package:safetyreport/community/v3/upload.dart' show V3Upload;
import 'package:safetyreport/community/v3/wire.dart'
    show v3HashForRequest, v3SourceKey, v3Envelope, signV3Batch;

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

/// ingest·receipts MockClient. V3Upload 실제 경로 검증용으로,
/// ingest에서 본 event를 receipts 검증에 재사용한다.
MockClient mockLaneClient(
  List<http.Request> seen,
  Map<String, Map<String, Object?>> eventsById,
) =>
    MockClient((request) async {
      final req = request;
      seen.add(req);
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
                    'receipt_id': 'receipt-x',
                    'content': {
                      'source_report_key': v3SourceKey(eventsById[id]![
                          'source_report_id'] as String),
                      'raw_sha256': (eventsById[id]!['raw'] as Map)['sha256'],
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
        return http.Response(
            jsonEncode({
              'protocol': 3,
              'request_id': body['request_id'],
              'request_digest': v3HashForRequest(body),
              'dataset_revision': '1',
              'eligibility_revision': '1',
              'challenge': null,
              'results': [
                {
                  'event_id': event['event_id'],
                  'status': 'stored',
                  'durable': true,
                  'attested': true,
                  'receipt_id': 'receipt-x',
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
    });

void main() {
  test('V3HttpCampaignTransport는 실제 route·JWT·header로 보낸다', () async {
    final seen = <http.Request>[];
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: MockClient((request) async {
        final req = request;
        seen.add(req);
        final body = decodeBody(req);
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
    expect(req.url.path, '/functions/v1/community-ingest-v3/campaign/manifest');
    expect(req.headers['Authorization'], 'Bearer tok-test');
    expect(req.headers['apikey'], 'pk-test');
    expect(req.headers['Content-Type'], 'application/json');
    expect(ack['stored'], isTrue);
  });

  test('resume_atomic_transition_crash_matrix', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('v3-atomic-');
    addTearDown(() => dir.delete(recursive: true));
    for (final mode in ['finalize', 'quarantine', 'supersede']) {
      final keys = mode == 'finalize'
          ? ['ack:', 'tracking:', 'receipt_due:', 'batch:']
          : mode == 'quarantine'
          ? ['qbatch:', 'qack:', 'quarantined:', 'qguard:', 'receipt_due:']
          : ['superseded:', 'receipt_due:', 'batch:'];
      for (final key in keys) {
        final path = '${dir.path}/$mode-${key.replaceAll(':', '')}.db';
        var db = await databaseFactoryFfi.openDatabase(path);
        var state = SqlV3State(db, 'scope');
        await state.initialize();
        final requests = <http.Request>[];
        final events = <String, Map<String, Object?>>{};
        final api = V3Http(
          origin: 'https://x.test',
          publicKey: 'test',
          client: mockLaneClient(requests, events),
          token: ({rejected}) async => 'test',
          current: () async => true,
        );
        V3Upload worker() => V3Upload(
          api: api,
          state: state,
          session: () async => testSession(),
          sequence: (_) async => 1,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'run',
        );
        final input = v3ReadyInput(
          'source',
          rawSnapshot(
            '{"result":{"a":1}}',
            '2026-10-20T00:00:00Z',
            'official',
            const {},
          ),
          DateTime.utc(2026),
        );
        final e = await worker().event(input);
        final id = e['event_id'] as String;
        final signed = await signV3Batch(
          v3Envelope(
            session: testSession(),
            events: [e],
            sequence: 1,
            runId: 'run',
            version: '2.7.0',
            trigger: 'manual',
          ),
          (_) async => fakeDer(),
        );
        final ack = await api.post(
          'community-ingest-v3',
          signed.body,
          compressed: true,
        );
        await state.write('batch:$id', {
          ...signed.body,
          if (mode == 'quarantine') 'campaign_generation': 99,
        });
        await state.write('ack:$id', ack);
        await state.write('receipt_due:$id', {'ms': 0});
        final before = await state.entries('');
        final operation =
            key == 'batch:' || (key == 'receipt_due:' && mode != 'finalize')
            ? 'DELETE'
            : 'INSERT';
        final variable = operation == 'DELETE' ? 'OLD' : 'NEW';
        await db.execute(
          "CREATE TRIGGER injected BEFORE $operation ON v3_client_state WHEN substr($variable.key,1,${key.length})='$key' BEGIN SELECT RAISE(FAIL,'synthetic'); END",
        );
        await expectLater(
          worker().run(
            inputs: const [],
            version: '2.7.0',
            trigger: 'manual',
            datasetKey: 'a' * 64,
            binding: mode == 'supersede'
                ? {
                    'connection_id': 'new',
                    'consent_grant_id': 'new',
                    'writer_epoch': 8,
                  }
                : null,
          ),
          throwsA(isA<V3StorageWait>()),
          reason: '$mode $key',
        );
        await db.close();
        db = await databaseFactoryFfi.openDatabase(path);
        state = SqlV3State(db, 'scope');
        final after = await state.entries('');
        after.remove('retry');
        expect(
          after,
          before,
          reason: 'real SQLite rollback after reopen: $mode $key',
        );
        await db.execute('DROP TRIGGER injected');
        await state.remove('retry');
        await worker().run(
          inputs: const [],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          binding: mode == 'supersede'
              ? {
                  'connection_id': 'new',
                  'consent_grant_id': 'new',
                  'writer_epoch': 8,
                }
              : null,
        );
        if (mode == 'finalize') {
          expect(await state.read('batch:$id'), isNull);
          expect(await state.read('tracking:$id'), isNotNull);
        }
        if (mode == 'quarantine') {
          expect(await state.read('quarantined:$id'), isNotNull);
          expect(await state.read('qbatch:$id'), isNotNull);
        }
        if (mode == 'supersede') {
          expect(await state.read('superseded:$id'), isNotNull);
          expect(await state.read('batch:$id'), isNull);
        }
        await db.close();
      }
    }
  });
}
