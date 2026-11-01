// P2-A: 실제 app/runtime campaign 실행 진입점(runCampaignLane) 통합.
// temp CommunityStore + 가짜 세션/서명 + MockClient http 경계.
// reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart'
    show CampaignStatusInput;
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show runCampaignLane, CampaignSendDecision;
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Http;
import 'package:safetyreport/community/v3/wire.dart'
    show v3HashForRequest, v3SourceKey;

const _account = '33333333-3333-4333-8333-333333333333';
const _connection = '55555555-5555-4555-8555-555555555555';
const _grant = '66666666-6666-4666-8666-666666666666';

Map<String, Object?> liveCtx() => {
      'contributor_fingerprint': 'fp1',
      'connection_id': _connection,
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': _grant,
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

IssuedUploadSession testSession() => IssuedUploadSession.fromJson({
      'protocol': 3,
      'purpose': 'upload',
      'session_id': '11111111-1111-4111-8111-111111111111',
      'key_id': '22222222-2222-4222-8222-222222222222',
      'account_id': _account,
      'policy_version': 'p1',
      'issued_at': '2026-10-28T00:00:00Z',
      'renew_after': '2026-10-28T00:50:00Z',
      'expires_at': '2026-10-28T01:00:00Z',
      'upload_scope': {
        'account_id': _account,
        'dataset_key': 'a' * 64,
        'connection_id': _connection,
        'consent_grant_id': _grant,
        'consent_epoch': 3,
        'writer_epoch': 7,
        'policy_version': 'p1',
      },
    });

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
  test('runCampaignLane: 실제 store·adapter·V3Upload·V3Http로 전송한다', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('campaign-lane-');
    addTearDown(() => dir.delete(recursive: true));
    final store = await CommunityStore.open(
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    addTearDown(() => CommunityStore.closeForTest(store.path));
    await store.setContext(liveCtx());
    await store.setMeta('local_dataset_id', 'local-1');

    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: MockClient((request) async {
        final req = request;
        requests.add(req);
        final path = req.url.path;
        if (path.endsWith('/community-ingest-v3/receipts')) {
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
        if (path.endsWith('/community-ingest-v3')) {
          final body = decodeBody(req);
          final events = (body['events'] as List).cast<Map>();
          final event = events.single;
          eventsById[event['event_id'] as String] =
              event.cast<String, Object?>();
          return http.Response(
              jsonEncode({
                'protocol': 3,
                'request_id': body['request_id'],
                'request_digest': v3HashForRequest(
                    body),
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
        if (path.endsWith('/campaign/manifest')) {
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
        }
        if (path.endsWith('/campaign/manifest/commit')) {
          final body = decodeBody(req);
          return http.Response(
              jsonEncode({
                'protocol': 3,
                'request_id': body['request_id'],
                'campaign_generation': body['campaign_generation'],
                'manifest_version': body['manifest_version'],
                'run_id': body['run_id'],
              }),
              200);
        }
        return http.Response('{"error": {"code": "request_failed"}}', 400);
      }),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );

    final key = CampaignRunKey(
      accountId: _account,
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      generation: 1,
    );
    final result = await runCampaignLane(
      key: key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: 'b' * 64,
          rawSha256: 'd' * 64,
          supplementSha256: 'e' * 64,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequence: (_) async => 1,
      store: store,
      api: api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
    );
    expect(result.decision, CampaignSendDecision.sent,
        reason: 'fault=${result.fault}');
    expect(result.pagesSent, 1);
    expect(result.committed, isTrue);

    final paths = [for (final r in requests) r.url.path];
    expect(
      paths,
      containsAll([
        '/functions/v1/community-ingest-v3',
        '/functions/v1/community-ingest-v3/receipts',
        '/functions/v1/community-ingest-v3/campaign/manifest',
        '/functions/v1/community-ingest-v3/campaign/manifest/commit',
      ]),
    );
    for (final r in requests) {
      expect(r.method, 'POST');
      expect(r.headers['Authorization'], 'Bearer tok-test');
      expect(r.headers['apikey'], 'pk-test');
    }
    final manifest = requests.singleWhere(
        (r) => r.url.path.endsWith('/campaign/manifest'));
    final manifestBody = decodeBody(manifest);
    expect(manifestBody['purpose'], 'campaign');
    expect(manifestBody['campaign_generation'], 1);
    expect(manifestBody['manifest_version'], isA<String>());
  });
}
