// P2-A/D: 실제 V3 HTTP 경계 + campaign ingest의 V3Upload runtime 연결 +
// normal/campaign 공유 state·sequence 분리.
// Mock은 http.Client 경계에서만 하고, 그 안쪽(V3Http route·JWT·timeout·응답
// 검증, V3Upload 세션·서명·ACK)은 전부 실제 코드를 탄다.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show V3HttpCampaignTransport;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/v3/client.dart' show V3Api, V3Http;
import 'package:safetyreport/community/v3/persistence.dart'
    show SqlV3State, V3State, V3StorageWait;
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

/// event() 단위 시험용 더미 API. event 경로는 state만 쓰므로 호출되면 실패한다.
class _NoApi implements V3Api {
  @override
  Future<Map<String, Object?>> post(String route, Map<String, Object?> body,
          {bool compressed = false}) =>
      throw StateError('unexpected api call: $route');
}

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

  test('campaign ingest envelope은 V3Upload 실제 경로로 purpose를 싣는다',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const rawBody = '{"result": {"clean": true}}';
    final snapshot =
        rawSnapshot(rawBody, '2026-10-20T00:00:00Z', 'official', const {});
    final inputs = [
      v3ReadyInput('r-camp-9', snapshot, DateTime.now().toUtc()),
    ];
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
      revisionOverrides: const {'r-camp-9': 1},
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
    );
    expect(result['sent'], 1);
    expect(result['acked'], 1);
    final ingest = requests
        .singleWhere((r) => r.url.path.endsWith('community-ingest-v3'));
    expect(ingest.method, 'POST');
    expect(ingest.headers['Authorization'], 'Bearer tok-test');
    final sent = decodeBody(ingest);
    expect(sent['purpose'], 'campaign');
    expect(sent['campaign_generation'], 1);
    expect(sent['manifest_version'], 'cccccccc-cccc-4ccc-cccc-cccccccccccc');
    expect(sent['run_id'], 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb');
    // ingest 서명도 같은 DER→P1363 단일 계약을 따른다 (86자).
    expect((sent['signature'] as String), hasLength(86));
    // 원문 바이트가 그대로 실린다 (item JSON 대용이 아님).
    final event = (sent['events'] as List).single as Map;
    expect((event['raw'] as Map)['body'], rawBody);
    // 일반 업로드 기본값은 그대로다 (purpose=upload·둘 다 null).
    final normalInput =
        v3ReadyInput('r-x', snapshot, DateTime.now().toUtc());
    expect(
      (normalInput['metadata'] as Map)['collection_purpose'],
      'stored_backfill',
    );
  });

  test('normal head가 있어도 campaign은 자기 head로 purpose를 지킨다 (P2-A)',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const rawBody = '{"result": {"clean": true}}';
    final snapshot = rawSnapshot(rawBody, '2026-10-20T00:00:00Z', 'official', const {});

    Future<Map<String, int>> runNormal() => V3Upload(
          api: api,
          state: state,
          session: () async => session,
          sequence: (_) async => 1,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
        ).run(
          inputs: [
            {
              ...v3ReadyInput('r-x', snapshot, DateTime.now().toUtc()),
            },
          ],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
    // 먼저 normal lane이 같은 원문을 보낸다 (head:<id> 생성).
    final normalResult = await runNormal();
    expect(normalResult['sent'], 1);
    final normalHead =
        await state.read('head:r-x');
    expect(normalHead, isNotNull);

    // campaign은 normal head를 재사용하지 않고 자기 head를 만든다.
    final campResult = await V3Upload(
      api: api,
      state: state,
      session: () async => session,
      sequence: (_) async => 2,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      headNamespace: 'campaign:1:',
    ).run(
      inputs: [
        {
          ...v3ReadyInput('r-x', snapshot, DateTime.now().toUtc()),
        },
      ],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      purpose: 'campaign',
      campaignGeneration: 1,
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
      revisionOverrides: const {'r-x': 1},
    );
    expect(campResult['sent'], 1);
    expect(campResult['acked'], 1);
    // normal head는 그대로, campaign head는 따로 생겼다.
    final keptNormal = await state.read('head:r-x');
    expect(jsonEncode(keptNormal), jsonEncode(normalHead));
    final campHead = await state.read('head:campaign:1:r-x');
    expect(campHead, isNotNull);
    expect(jsonEncode(campHead!['event']),
        isNot(jsonEncode(normalHead!['event'])));
    // campaign envelope의 event metadata는 campaign이다.
    final campIngest = requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .last;
    final sentBody = decodeBody(campIngest);
    expect(sentBody['purpose'], 'campaign');
    expect(
        ((sentBody['events'] as List).single
            as Map)['collection_purpose'],
        isNot('stored_backfill'));

    // 역방향도 분리된다: campaign 뒤 normal lane은 자기 head를 쓴다.
    // 이미 ACK된 동일 내용은 재전송하지 않는다 (멱등).
    final ingestCount = requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .length;
    final normalAgain = await runNormal();
    expect(normalResult['sent'], 1);
    expect(normalAgain['sent'], 0);
    expect(
        requests.where((r) => r.url.path.endsWith('community-ingest-v3')),
        hasLength(ingestCount),
        reason: '이미 ACK된 내용은 ingest를 다시 보내지 않는다');
    final keptCampHead = await state.read('head:campaign:1:r-x');
    expect(keptCampHead, isNotNull);
    expect(jsonEncode(keptCampHead), jsonEncode(campHead),
        reason: 'campaign head는 normal 재실행에 흔들리지 않는다');
  });

  test('M1c-A: attempt 2는 a2 namespace head를 만들고 attempt 1 head·target은 그대로다',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    final snapshot = rawSnapshot(
        '{"result": {"clean": true}}', '2026-10-20T00:00:00Z', 'official', const {});
    Future<Map<String, int>> campaign(String ns, String manifest, int rev) => V3Upload(
          api: api,
          state: state,
          session: () async => session,
          sequence: (_) async => 1,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
          headNamespace: ns,
        ).run(
          inputs: [v3ReadyInput('r-x', snapshot, DateTime.now().toUtc())],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          purpose: 'campaign',
          campaignGeneration: 1,
          manifestVersion: manifest,
          revisionOverrides: {'r-x': rev},
        );
    final first = await campaign('campaign:1:', 'cccccccc-cccc-4ccc-cccc-cccccccccccc', 1);
    expect(first['acked'], 1);
    final head1 = await state.read('head:campaign:1:r-x');
    expect(head1, isNotNull);
    await state.remove('retry'); // 첫 실행의 receipt 대기 backoff 제거
    final second = await campaign('campaign:1:a2:', 'dddddddd-dddd-4ddd-dddd-dddddddddddd', 2);
    expect(second['sent'], 1, reason: '새 attempt는 새 manifest의 새 event로 나간다');
    expect(jsonEncode(await state.read('head:campaign:1:r-x')), jsonEncode(head1),
        reason: 'attempt 1 head 불변');
    final head2 = await state.read('head:campaign:1:a2:r-x');
    expect(head2, isNotNull);
    final id2 = (head2!['event'] as Map)['event_id'];
    final obs2 = await state.read('observation:$id2');
    expect(obs2!['head_namespace'], 'campaign:1:a2:');
    expect(obs2['attempt_seq'], 2);
    final tracking2 = await state.read('tracking:$id2');
    if (tracking2 != null) {
      expect(tracking2['head_namespace'], 'campaign:1:a2:');
    }
    final targets = (await state.entries('campaign_target:')).values.toList();
    expect(targets.length, 2);
    expect(
        targets.map((t) => (t['target'] as Map)['attempt_seq']).toSet(),
        {null, 2});
  });

  test(
      'revision 3인 manifest target은 event revision 3으로 나간다 (P2-A)',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    final snap = rawSnapshot('{"result": {"clean": true}}',
        '2026-10-20T00:00:00Z', 'official', const {});
    final result = await V3Upload(
      api: api,
      state: state,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      headNamespace: 'campaign:1:',
    ).run(
      inputs: [
        {
          ...v3ReadyInput('r-rev', snap, DateTime.now().toUtc()),
        },
      ],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      purpose: 'campaign',
      campaignGeneration: 1,
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
      revisionOverrides: const {'r-rev': 3},
    );
    expect(result['sent'], 1);
    final ingest = requests.singleWhere(
        (r) => r.url.path.endsWith('community-ingest-v3'));
    final sentBody = decodeBody(ingest);
    final event = (sentBody['events'] as List).single as Map;
    expect(event['source_revision'], 3);
  });

  test('normal lane과 campaign lane은 공유 state에서 충돌하지 않는다 (P2-D)',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    final seenSequences = <int>[];
    var seq = 100;
    Future<int> alloc() async => ++seq;
    const rawBody = '{"result": {"clean": true}}';
    final snapshot =
        rawSnapshot(rawBody, '2026-10-20T00:00:00Z', 'official', const {});
    Future<Map<String, int>> runLane(
      List<Map<String, Object?>> inputs, {
      String purpose = 'upload',
      Object? generation,
      String? manifestVersion,
      required String runId,
    }) =>
        V3Upload(
          api: api,
          state: state,
          session: () async => session,
          sequence: (_) async {
            final s = await alloc();
            seenSequences.add(s);
            return s;
          },
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => runId,
        ).run(
          inputs: inputs,
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          purpose: purpose,
          campaignGeneration: generation,
          manifestVersion: manifestVersion,
          revisionOverrides: purpose == 'campaign' ? {for(final input in inputs) input['source_report_id'] as String:1} : null,
        );
    final normalResult = await runLane(
      [
        {
          ...v3ReadyInput('r-normal-1', snapshot, DateTime.now().toUtc()),
        },
      ],
      runId: 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
    );
    expect(normalResult['sent'], 1);
    final campResult = await runLane(
      [
        {
          ...v3ReadyInput('r-camp-1', snapshot, DateTime.now().toUtc()),
        },
      ],
      purpose: 'campaign',
      generation: 2,
      manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
      runId: 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
    );
    expect(campResult['sent'], 1);
    // 같은 allocator를 쓰므로 sequence가 겹치지 않는다 (P2-B).
    expect(seenSequences.toSet(), hasLength(seenSequences.length));
    // batch/ack 행은 event_id별로 분리돼 서로 덮지 않는다.
    final acks = await state.entries('ack:');
    expect(acks.length, 2);
  });

  test('campaign pending batch는 normal lane에서도 원본 그대로 재개된다 (P2-A 전환)',
      () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const rawBody = '{"result": {"clean": true}}';
    final rawSha = sha256.convert(utf8.encode(rawBody)).toString();
    // campaign이 서명까지 마쳤으나 ACK 전에 중단된 pending batch.
    // lane이 바뀌어도 원래 서명 바이트 그대로 재개하고, 재작성하지 않는다.
    final pendingFixture = {
      'protocol': 3,
      'request_id': 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
      'purpose': 'campaign',
      'campaign_generation': 1,
      'manifest_version': 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
      'run_id': 'bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb',
      'events': [
        {
          'event_id': 'pending-evt-1',
          'source_report_id': 'r-pend',
          'source_revision': 2,
          'raw': {
            'body': rawBody,
            'size': utf8.encode(rawBody).length,
            'sha256': rawSha,
          },
          'supplement_sha256': 'e' * 64,
        },
      ],
    };
    final pendingBody = (await signV3Batch(
      { ...v3Envelope(
        session: session,
        events: [
          (pendingFixture['events'] as List).single as Map<String, Object?>,
        ],
        sequence: 2,
        runId: pendingFixture['run_id'] as String,
        version: '2.7.0',
        trigger: 'manual',
        purpose: 'campaign',
        campaignGeneration: 1,
        manifestVersion: pendingFixture['manifest_version'] as String,
      ), 'request_id': pendingFixture['request_id'] },
      (_) async => fakeDer(),
    )).body;
    await state.write('batch:pending-evt-1', pendingBody);
    final snapshot = rawSnapshot(
        rawBody, '2026-10-20T00:00:00Z', 'official', const {});
    final result = await V3Upload(
      api: api,
      state: state,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa',
    ).run(
      inputs: [
        {
          ...v3ReadyInput('r-new', snapshot, DateTime.now().toUtc()),
        },
      ],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
    );
    expect(result['sent'], 2);
    final ingests = requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .toList();
    expect(ingests, hasLength(2));
    final first = decodeBody(ingests[0]);
    expect(first, pendingBody, reason: 'full signed envelope is replayed unchanged');
    expect(first['purpose'], 'campaign',
        reason: 'pending은 원래 campaign 바이트 그대로 재개한다');
    expect(first['request_id'], 'aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa');
    final second = decodeBody(ingests[1]);
    expect(second['purpose'], 'upload');
    expect(await state.read('batch:pending-evt-1'), isNull,
        reason: 'ACK된 pending은 정리된다');
  });

  test('campaign head는 revision·content 일치 때만 재사용한다 (P2-A identity 규칙)',
      () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    Map<String, Object?> rawInput(String reportId, String body) => {
          'source_report_id': reportId,
          'raw': {
            'body': body,
            'size': utf8.encode(body).length,
            'sha256':
                sha256.convert(utf8.encode(body)).toString(),
          },
          'supplement_sha256': 'e' * 64,
        };
    V3Upload lane(String namespace) => V3Upload(
          api: _NoApi(),
          state: state,
          session: () async => testSession(),
          sequence: (_) async => 1,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'run-id',
          headNamespace: namespace,
        );
    const body = '{"result": {"clean": true}}';
    // campaign head가 없으면 revisionOverride 그대로 새 event를 만든다.
    final first = await lane('campaign:1:')
        .event(rawInput('r-h', body), revisionOverride: 3);
    expect(first['source_revision'], 3);
    final firstId = first['event_id'];
    // 같은 revision·content면 같은 event를 재사용한다 (멱등).
    final again = await lane('campaign:1:')
        .event(rawInput('r-h', body), revisionOverride: 3);
    expect(again['event_id'], firstId);
    // 다른 revision이면 덮어쓰지 않고 실패한다 (재대조 대상).
    await expectLater(
        lane('campaign:1:')
            .event(rawInput('r-h', body), revisionOverride: 4),
        throwsStateError);
    // normal lane은 campaign head와 무관하게 자기 head를 쓴다.
    final normal = await lane('').event(rawInput('r-h', body));
    expect(normal['event_id'], isNot(firstId));
  });

  test('campaign override가 서버 공간보다 뒤로 가면 만들지 않는다 (P2-A stale)',
      () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    Map<String, Object?> rawInput(String reportId, String body) => {
          'source_report_id': reportId,
          'raw': {
            'body': body,
            'size': utf8.encode(body).length,
            'sha256':
                sha256.convert(utf8.encode(body)).toString(),
          },
          'supplement_sha256': 'e' * 64,
        };
    V3Upload lane(String namespace) => V3Upload(
          api: _NoApi(),
          state: state,
          session: () async => testSession(),
          sequence: (_) async => 1,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'run-id',
          headNamespace: namespace,
        );
    // normal lane이 같은 source를 revision 2까지 보낸다.
    await lane('').event(rawInput('r-s', '{"a": 1}'));
    await lane('').event(rawInput('r-s', '{"a": 2}'));
    // manifest target revision 1은 stale이므로 만들지 않는다.
    await expectLater(
        lane('campaign:1:')
            .event(rawInput('r-s', '{"a": 0}'), revisionOverride: 1),
        throwsStateError);
    // 같은 revision이면 자기 namespace에 만든다 (뒤로 가지 않음).
    final same = await lane('campaign:1:')
        .event(rawInput('r-s', '{"a": 3}'), revisionOverride: 2);
    expect(same['source_revision'], 2);
  });

  test('ACK 저장·batch 제거 사이 중단 뒤 일치 쌍은 원본 namespace로 진행한다 (P2-A)', () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const binding = {
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
    };
    final snapshot = rawSnapshot(
      '{"result": {"clean": true}}',
      '2026-10-20T00:00:00Z',
      'official',
      const {},
    );
    V3Upload worker(V3State s, String ns) => V3Upload(
      api: api,
      state: s,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'run-id',
      headNamespace: ns,
    );
    // campaign batch를 만들고 ACK 저장 뒤 batch 제거 직전에 실패시킨다.
    // ACK와 원본 batch가 함께 남는다.
    await expectLater(
      worker(_FailBatchRemove(state), 'campaign:1:').run(
        inputs: [
          {...v3ReadyInput('r-x', snapshot, DateTime.now().toUtc())},
        ],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
        binding: binding,
        purpose: 'campaign',
        campaignGeneration: 1,
        manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
        revisionOverrides: const {'r-x': 1},
      ),
      throwsA(isA<V3StorageWait>()),
    );
    final ingests = requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .toList();
    expect(ingests, hasLength(1));
    await state.remove('retry');
    // 일반 worker가 재개해도 재전송 없이 원본 namespace로 receipt를 받는다.
    final resumed = await worker(state, '').run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    expect(
      requests.where((r) => r.url.path.endsWith('community-ingest-v3')),
      hasLength(1),
      reason: '캐시 ACK가 있으면 재전송하지 않는다',
    );
    expect(resumed['acked'], 1);
    final id =
        ((decodeBody(ingests.single)['events'] as List).single
                as Map)['event_id']
            as String;
    final receipt = await state.read('receipt:$id');
    expect(receipt, isNotNull);
    expect(receipt!['_head_namespace'], 'campaign:1:');
    // P2-C 확장: 검증된 캐시 쌍은 active batch를 정리하고 즉시 재실행을 남기지 않는다.
    expect(
      await state.read('batch:$id'),
      isNull,
      reason: '검증된 캐시 ACK로 이미 수신 완료인 원본은 active 정리',
    );
    expect(
      await state.read('tracking:$id'),
      isNotNull,
      reason: 'Finalize 원자 단위: 불변 tracking 저장',
    );
    expect(await state.read('ack:$id'), isNotNull, reason: 'ACK 보존');
  });

  test('캐시 ACK와 다른 digest의 batch는 receipt 없이 격리된다 (P2-A)', () async {
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const binding = {
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
    };
    final snapshot = rawSnapshot(
      '{"result": {"clean": true}}',
      '2026-10-20T00:00:00Z',
      'official',
      const {},
    );
    V3Upload worker(V3State s, String ns) => V3Upload(
      api: api,
      state: s,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'run-id',
      headNamespace: ns,
    );
    await expectLater(
      worker(_FailBatchRemove(state), 'campaign:1:').run(
        inputs: [
          {...v3ReadyInput('r-x', snapshot, DateTime.now().toUtc())},
        ],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
        binding: binding,
        purpose: 'campaign',
        campaignGeneration: 1,
        manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
        revisionOverrides: const {'r-x': 1},
      ),
      throwsA(isA<V3StorageWait>()),
    );
    final id =
        ((decodeBody(
                          requests.singleWhere(
                            (r) => r.url.path.endsWith('community-ingest-v3'),
                          ),
                        )['events']
                        as List)
                    .single
                as Map)['event_id']
            as String;
    final ack = await state.read('ack:$id');
    // batch의 generation만 1→2로 바꾼다 (서명·ACK은 그대로).
    final tampered = Map<String, Object?>.from(
      (await state.read('batch:$id'))!,
    );
    tampered['campaign_generation'] = 2;
    expect(
      v3HashForRequest(tampered),
      isNot(ack!['request_digest']),
      reason: '전제: 변조 body와 캐시 ACK의 digest가 다르다',
    );
    await state.write('batch:$id', tampered);
    final httpBefore = requests.length;
    // 일반 worker 재개: v3 결정표에 따라 marker+skip으로 격리하고
    // 전체 scope를 멈추지 않는다 (행위 변경: 예전 throw 대신 quarantined 반환).
    // 이유: P2-B — 한 건 손상이 같은 scope의 정상 batch까지 멈추지 않아야 하며,
    // 반복 재시도로 끝나지 않아야 한다. 기존 단언 중 throw 기대만 바꾼다.
    final resumed = await worker(state, '').run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    expect(resumed['quarantined'], 1);
    expect(resumed['sent'], 0);
    expect(requests, hasLength(httpBefore), reason: '추가 HTTP 0');
    expect(
      await state.read('receipt:$id'),
      isNull,
      reason: '불일치 batch로 receipt를 쓰지 않는다',
    );
    // 격리 표시만 남고 원본은 재서명·덮어쓰기하지 않는다.
    final quarantined = await state.read('quarantined:$id');
    expect(quarantined, isNotNull);
    expect(quarantined!['reason'], 'ack_batch_mismatch');
    expect((await state.read('batch:$id'))!['campaign_generation'], 2);
    expect(await state.read('ack:$id'), ack);
  });

  test('resume_key_mismatch_preserves_other_event', () async {
    // K≠E, E가 정상 batch ID → K만 격리, E의 ACK/head/marker 무변화.
    // 새 서명·새 envelope 경로 없음 (v3 §2 QuarantineIntegrity, P2-A).
    sqfliteFfiInit();
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    final session = testSession();
    const binding = {
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
    };
    V3Upload worker(V3State s, String ns) => V3Upload(
      api: api,
      state: s,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'run-id',
      headNamespace: ns,
    );
    Future<String> setupOne(String src) async {
      final snapshot = rawSnapshot(
        '{"result":{"id":"$src"}}',
        '2026-10-20T00:00:00Z',
        'official',
        const {},
      );
      final e = await worker(state, 'campaign:1:').event(
        v3ReadyInput(src, snapshot, DateTime.utc(2026)),
        binding: binding,
      );
      final signed = await signV3Batch(
        v3Envelope(
          session: session,
          events: [e],
          sequence: 1,
          runId: 'run-id',
          version: '2.7.0',
          trigger: 'manual',
          purpose: 'campaign',
          campaignGeneration: 1,
          manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
        ),
        (_) async => fakeDer(),
      );
      final id = e['event_id'] as String;
      await state.write('batch:$id', signed.body);
      await state.write(
        'ack:$id',
        await api.post('community-ingest-v3', signed.body, compressed: true),
      );
      return id;
    }

    final healthyId = await setupOne('r-healthy');
    final healthyBody = await state.read('batch:$healthyId');
    final badK = await setupOne('r-bad');
    await state.write('batch:$healthyId', healthyBody!);
    // bad batch의 본문 event_id를 정상 batch ID로 바꾼다 (K≠E).
    // E가 다른 정상 batch여도 정상 ACK/head/marker는 비이동해야 한다.
    final tampered = Map<String, Object?>.from(
      (await state.read('batch:$badK'))!,
    );
    final events = (tampered['events'] as List)
        .map((e) => Map<String, Object?>.from(e as Map))
        .toList();
    events.single['event_id'] = healthyId;
    tampered['events'] = events;
    await state.write('batch:$badK', tampered);
    final ackEBefore = await state.read('ack:$healthyId');
    final headEBefore = await state.read('head:campaign:1:r-healthy');
    final markerEBefore = await state.read('quarantined:$healthyId');
    expect(ackEBefore, isNotNull, reason: '전제: E의 ACK 존재');
    expect(headEBefore, isNotNull, reason: '전제: E의 head 존재');
    expect(markerEBefore, isNull);
    final ingestBefore = requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .length;
    final resumed = await worker(state, '').run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );

    expect(resumed['quarantined'], 1, reason: 'K만 격리');
    expect(resumed['acked'], 1, reason: '정상 E는 계속 진행');
    expect(
      requests.where((r) => r.url.path.endsWith('community-ingest-v3')),
      hasLength(ingestBefore),
      reason: '새 서명·새 envelope 경로 없음',
    );
    // K만 격리하고 E는 건드리지 않는다.
    final qMarker = await state.read('quarantined:$badK');
    expect(qMarker, isNotNull);
    expect(qMarker!['reason'], 'key_mismatch');
    expect(
      await state.read('ack:$healthyId'),
      ackEBefore,
      reason: 'E의 ACK 비이동',
    );
    expect(
      await state.read('head:campaign:1:r-healthy'),
      headEBefore,
      reason: 'E의 head 비이동',
    );
    expect(
      await state.read('quarantined:$healthyId'),
      isNull,
      reason: 'E의 marker 무변화',
    );
  });

  test('resume_finalize_tracking_survives_reopen', () async {
    // head 없음 + finalize + reopen + input=[] → batch 제거 뒤 최초 receipt 발견,
    // 원본 ns, head 되감기 없음 (v3 §2 FinalizeDelivery·§6).
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('v3-finalize-reopen-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/v3.db';
    final requests = <http.Request>[];
    final eventsById = <String, Map<String, Object?>>{};
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockLaneClient(requests, eventsById),
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
    );
    final session = testSession();
    const binding = {
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
    };
    var db = await databaseFactoryFfi.openDatabase(path);
    var state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    V3Upload worker(V3State s, String ns) => V3Upload(
      api: api,
      state: s,
      session: () async => session,
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'run-id',
      headNamespace: ns,
    );
    final snapshot = rawSnapshot(
      '{"result": {"clean": true}}',
      '2026-10-20T00:00:00Z',
      'official',
      const {},
    );
    await expectLater(
      worker(_FailBatchRemove(state), 'campaign:1:').run(
        inputs: [
          {...v3ReadyInput('r-x', snapshot, DateTime.now().toUtc())},
        ],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
        binding: binding,
        purpose: 'campaign',
        campaignGeneration: 1,
        manifestVersion: 'cccccccc-cccc-4ccc-cccc-cccccccccccc',
        revisionOverrides: const {'r-x': 1},
      ),
      throwsA(isA<V3StorageWait>()),
    );
    final id =
        ((decodeBody(
                          requests.singleWhere(
                            (r) => r.url.path.endsWith('community-ingest-v3'),
                          ),
                        )['events']
                        as List)
                    .single
                as Map)['event_id']
            as String;
    // head가 없어진 상태에서 재개해도 원본 namespace로 진행하고 되감지 않는다.
    await state.remove('head:campaign:1:r-x');
    final local = await worker(state, '').run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    expect(local['acked'], 1);
    expect(await state.read('batch:$id'), isNull);
    expect(
      await state.read('receipt:$id'),
      isNull,
      reason: 'network cooldown after simulated old crash',
    );
    await db.close();
    db = await databaseFactoryFfi.openDatabase(path);
    addTearDown(db.close);
    state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    expect(
      await state.read('batch:$id'),
      isNull,
      reason: 'finalize committed before restart',
    );
    await state.remove('retry');
    expect(await state.read('ack:$id'), isNotNull, reason: '전제: ACK 잔류');
    final resumed = await worker(state, '').run(
      inputs: const [],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    expect(resumed['published'], 1);
    expect(resumed['sent'], 0);
    expect(
      await state.read('batch:$id'),
      isNull,
      reason: 'batch 제거 뒤 최초 receipt 발견',
    );
    final receipt = await state.read('receipt:$id');
    expect(receipt, isNotNull);
    expect(receipt!['_head_namespace'], 'campaign:1:', reason: '원본 ns 유지');
    expect(await state.read('tracking:$id'), isNotNull);
    expect(
      await state.read('head:campaign:1:r-x'),
      isNull,
      reason: 'head 되감기 없음',
    );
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

/// ACK 저장 뒤 batch 제거 직전에 한 번만 실패시키는 wrapper
/// (P2-A 캐시 ACK+batch 공존 경계 시험용).
class _FailBatchRemove implements V3State {
  _FailBatchRemove(this.base);

  final V3State base;
  var failed = false;

  @override
  Future<Map<String, Object?>?> read(String key) => base.read(key);

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      base.entries(prefix);

  @override
  Future<void> write(String key, Map<String, Object?> value) =>
      base.write(key, value);

  @override
  Future<void> remove(String key) async {
    if (key.startsWith('batch:') && !failed) {
      failed = true;
      throw StateError('crash after ACK saved before batch cleanup');
    }
    await base.remove(key);
  }
}
