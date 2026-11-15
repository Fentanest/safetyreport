import '../../support/campaign_lane_sql_fixture.dart';
import '../../support/algorithm_sql_runner.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart' show authorizedV3StateRoot;
// P2-A: 실제 app/runtime campaign 실행 진입점(runCampaignLane) 통합.
// temp CommunityStore + 가짜 세션/서명 + MockClient http 경계.
// reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
import '../../support/campaign_sql_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart'
    show CampaignSliceBudget, CampaignStatusInput;
import 'package:safetyreport/community/campaign/campaign_sender.dart'
    show
        CountingHttpClient,
        CampaignSendDecision,
        CampaignSendResult;
import 'package:safetyreport/community/campaign/campaign_raw_inputs.dart'
    show campaignHeadNamespace;
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Http;
import 'package:safetyreport/community/v3/persistence.dart'
    show SqlV3State, V3State, v3StateScope, quarantineEntry, v3JournalEvidence;
import 'package:safetyreport/community/v3/source_queue.dart'
    show v3ReadyInput;
import 'package:safetyreport/community/v3/upload.dart' show V3Upload;
import '../v3/upload_test.dart' as fixture;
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

/// head 저장은 통과시키고 뒤따르는 rev write 한 번만 실패시키는 wrapper
/// (P2-A 중단 재개 시험용).
class _FailRevisionWrite implements V3State {
  _FailRevisionWrite(this.inner);

  final V3State inner;
  bool failed = false;

  @override
  Future<Map<String, Object?>?> read(String key) => inner.read(key);

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      inner.entries(prefix);

  @override
  Future<void> remove(String key) => inner.remove(key);

  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    if (key.startsWith('rev:') && !failed) {
      failed = true;
      throw StateError('simulated failure between head and floor');
    }
    await inner.write(key, value);
  }
}



/// 실제 저장 원문(journal 행 + raw 스냅샷)이 있는 lane 하네스.
Future<({
      CommunityStore store,
      V3Http api,
      MockClient mockClient,
      CountingHttpClient counting,
      int Function() httpSends,
      List<http.Request> requests,
      CampaignRunKey key,
      Map<String, Object?> snapshot,
      String rawBody,
    })> openLane(
        {Future<bool> Function()? current,
        DatabaseFactory? factory,
        Future<http.Response?> Function(http.Request)? intercept}) async {
  sqfliteFfiInit();
  var sends = 0;
  final dir = await Directory.systemTemp.createTemp('campaign-lane-');
  addTearDown(() => dir.delete(recursive: true));
  final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db', factory: factory ?? databaseFactoryFfi);
  addTearDown(() => CommunityStore.closeForTest(store.path));
  await store.setContext(liveCtx());
  await store.setMeta('local_dataset_id', 'local-1');
  const rawBody = '{"result": {"clean": true}}';
  final snapshot = rawSnapshot(
    rawBody,
    '2026-10-20T00:00:00Z',
    'official',
    const {},
  );
  await store.db.insert('source_journal', {
    'event_id': 'evt-1',
    'project_namespace': 'ns-test',
    'local_dataset_id': 'local-1',
    'dataset_key': 'a' * 64,
    'source_report_id': 'r-camp-1',
    'source_revision': 1,
    'event_type': 'completed_observation',
    'captured_at': '2026-10-20T00:00:00Z',
    'capture_trigger': 'manual',
    'schema_version': 1,
    'parser_version': 'v1',
    'payload_json': '{}',
    'payload_sha256': '0' * 64,
    'eligible': 1,
    'contributor_fingerprint': 'fp1',
    'connection_id': _connection,
    'writer_epoch': 7,
    'consent_grant_id': _grant,
  });
  final requests = <http.Request>[];
  final eventsById = <String, Map<String, Object?>>{};
  final mockClient = MockClient((request) async {
    final req = request;
    requests.add(req);
    final intercepted = await intercept?.call(req);
    if (intercepted != null) return intercepted;
      final path = req.url.path;
    // D77: live read-only status before each mutation. This is not an ACK,
    // envelope send or permission to skip the existing unit/auth checks.
    if (path.endsWith('/community-account/status')) {
      return http.Response(
        jsonEncode({
          'protocol': 1,
          'ownership_block_version': 1,
          'account_upload': {
            'state': 'allowed',
            'reason': null,
            'inquiry_id': null,
            'revision': '0',
            'blocked_at': null,
          },
          'account': {'consent_epoch': 3},
          'upload_allowed': {
            'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
            'can_upload_batch': {'allowed': true, 'code': 'allowed'},
          },
        }),
        200,
      );
    }
    // D90: the cold entrance reads the own complete snapshot (empty lists).
    if (path.endsWith('/community-ingest-v3/ownership-status')) {
      return http.Response(
        jsonEncode({
          'protocol': 3,
          'ownership_resolution_version': 2,
          'ready': true,
          'account_upload': {
            'state': 'allowed',
            'reason': null,
            'inquiry_id': null,
            'revision': '0',
            'blocked_at': null,
          },
          'exclusions_revision': '1',
          'exclusions': [],
          'next_exclusion_id': null,
          'has_more': false,
          'latest_resolution': null,
          'reupload_required': [],
          'next_reupload_id': null,
        }),
        200,
      );
    }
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
                    'receipt_id': 'receipt-x',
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
    });
    final counting = CountingHttpClient(mockClient, () => sends++);
    final api = V3Http(
      origin: 'https://x.test',
      publicKey: 'pk-test',
      client: mockClient,
      token: ({rejected}) async => 'tok-test',
      current: current ?? (() async => true),
    );
  final key = CampaignRunKey(
    accountId: _account,
    datasetKey: 'a' * 64,
    localDatasetId: 'local-1',
    generation: 1,
  );
  return (
    store: store,
    api: api,
    mockClient: mockClient,
    counting: counting,
    httpSends: () => sends,
    requests: requests,
    key: key,
    snapshot: snapshot,
    rawBody: rawBody,
  );
}

void main() {
  test('runCampaignLane: 실제 store·adapter·V3Upload·V3Http로 전송한다', () async {
    final lane = await openLane();
    final store = lane.store;
    final api = lane.api;
    final requests = lane.requests;
    final snapshot = lane.snapshot;
    final key = lane.key;
    final result = await algorithmCampaignLane(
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
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              ((snapshot['raw'] as Map)['sha256'] as String),
          supplementSha256: snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: (() {
        var n = 1000;
        return () async => ++n;
      })(),
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: store,
      api: api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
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
    // ingest envelope은 저장 원문 바이트를 싣는다 (item JSON 대용 금지).
    final ingest = requests.singleWhere(
        (r) => r.url.path.endsWith('community-ingest-v3'));
    final ingestBody = decodeBody(ingest);
    expect(ingestBody['purpose'], 'campaign');
    expect(ingestBody['campaign_generation'], 1);
    expect(ingestBody['manifest_version'], manifestBody['manifest_version']);
    expect(ingestBody['run_id'], manifestBody['run_id']);
    final ingestEvent = (ingestBody['events'] as List).single as Map;
    expect((ingestEvent['raw'] as Map)['body'],
        '{"result": {"clean": true}}');
    // 같은 session allocator를 공유하므로 ingest·manifest·commit의
    // sequence는 모두 다르다 (P2-B). freeze 때 예약한 manifest·commit
    // 번호를 그대로 쓰고, envelope은 그 뒤를 잇는다.
    final sequences = [
      for (final r in requests) decodeBody(r)['sequence'],
    ].whereType<int>().toList();
    expect(sequences.toSet(), hasLength(sequences.length));
    expect(manifestBody['sequence'], 1001);
    final commitBody = decodeBody(requests.singleWhere(
        (r) => r.url.path.endsWith('/campaign/manifest/commit')));
    expect(commitBody['sequence'], 1002);
  });

  test('V3Http current가 끊기면 전송하지 않는다 (P2-C JWT 갱신 fence)', () async {
    var calls = 0;
    final lane = await openLane(current: () async {
      calls++;
      return false;
    });
    final store = lane.store;
    final api = lane.api;
    final requests = lane.requests;
    final snapshot = lane.snapshot;
    final rawBody = lane.rawBody;
    final key = lane.key;
    final result = await algorithmCampaignLane(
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
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256: sha256.convert(utf8.encode(rawBody)).toString(),
          supplementSha256: snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: (() {
        var n = 2000;
        return () async => ++n;
      })(),
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: store,
      api: api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async {
        calls++;
        return false;
      },
    );
    // V3Http current가 거부하면 HTTP 호출 없이 중단한다.
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(
        requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        isEmpty);
    expect(calls, greaterThan(0));
  });

  test('시작 거부·완료·지연은 증명/발급 전에 중단한다 (P2-B)', () async {
    final lane = await openLane();
    final store = lane.store;
    final snapshot = lane.snapshot;
    final key = lane.key;
    Future<CampaignSendResult> runDenied(String uploadAllowed) async {
      var factories = 0;
      final r = await algorithmCampaignLane(
        key: key,
        status: CampaignStatusInput(
            generation: 1,
            state: 'pending',
            operation: 'collect',
            uploadAllowed: uploadAllowed),
        liveAdvertisement: const {'ingest': {'contracts': [3]}},
        isStaging: false,
        listItems: () => throw StateError('must not list'),
        now: DateTime.now().toUtc(),
        sessionFactory: () async {
          factories++;
          return testSession();
        },
        sign: (_) async => fakeDer(),
        loadRaw: (_) async =>
            RawSnapshotLoad(RawSnapshotState.ready, snapshot),
        store: store,
        api: lane.api,
        sessionOwner: () async => _account,
        sessionLoginEpoch: () async => 'e1',
        current: () async => true,
      );
      expect(factories, 0, reason: '거부된 실행은 발급하지 않는다');
      return r;
    }

    // 1. 시작 거부: uploadAllowed denied면 sessionFactory 호출 없이 notReady.
    final denied = await runDenied('denied');
    expect(denied.decision, CampaignSendDecision.notReady);
    expect(lane.requests, isEmpty);

    // 2. 완료된 run: sessionFactory 호출 없이 notReady.
    final campaignStore = campaignSqlFixture(store.db);
    await campaignStore.init();
    final now = DateTime.now().toUtc();
    await campaignStore.observeSignal(key, now: now);
    expect(await campaignStore.acquireLease(key, _account, const Duration(minutes: 5), now: now), isTrue);
    expect(
        await campaignStore.markCompleteCertified(
            key, certificateId: 'cert-1', certificateVerified: true, owner: _account, now: now),
        isTrue);
    final done = await runDenied('allowed');
    expect(done.decision, CampaignSendDecision.notReady);

    // 3. 지연된 run(next_retry 미래): sessionFactory 호출 없이 notReady.
    final key2 = CampaignRunKey(
      accountId: _account,
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      generation: 1,
    );
    // 같은 key는 이미 complete이므로 지연은 별도 store에서 확인한다.
    final lane2 = await openLane();
    final cs2 = campaignSqlFixture(lane2.store.db);
    await cs2.init();
    final now2 = DateTime.now().toUtc();
    await cs2.observeSignal(key2, now: now2);
    expect(await cs2.acquireLease(key2, _account, const Duration(minutes: 5), now: now2), isTrue);
    expect(
        await cs2.setNextRetry(key2, now2.add(const Duration(minutes: 10)),
            owner: _account, now: now2),
        isTrue);
    var factories2 = 0;
    final delayed = await algorithmCampaignLane(
      key: key2,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => throw StateError('must not list'),
      now: now2,
      sessionFactory: () async {
        factories2++;
        return testSession();
      },
      sign: (_) async => fakeDer(),
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, lane2.snapshot),
      store: lane2.store,
      api: lane2.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(delayed.decision, CampaignSendDecision.notReady);
    expect(factories2, 0);
    expect(lane2.requests, isEmpty);
  });

  test('예산은 실제 전송 횟수로 집계된다 (P2-D, httpClient 경로)', () async {
    final lane = await openLane();
    final store = lane.store;
    final snapshot = lane.snapshot;
    final key = lane.key;
    final requests = lane.requests;
    var seq = 5000;
    Future<CampaignSendResult> runWithBudget(int max, {DateTime? at}) =>
        algorithmCampaignLane(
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
              sourceReportKey: v3SourceKey('r-camp-1'),
              rawSha256:
                  sha256.convert(utf8.encode(lane.rawBody)).toString(),
              supplementSha256:
                  snapshot['supplement_sha256'] as String?,
              contentRevision: 1,
              state: 'candidate',
              exclusionReason: null,
            ),
          ],
          now: at ?? DateTime.now().toUtc(),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, snapshot),
          store: store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          current: () async => true,
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          budget: CampaignSliceBudget(
              timeBudget: const Duration(seconds: 30), maxRequests: max),
        );
    // 1개 항목 = ingest 1 + receipts 1 = 실제 2건. maxRequests 2면
    // manifest 전에 중단하고, 넉넉+시간 경과면 끝까지 간다.
    final stopped = await runWithBudget(2);
    expect(stopped.decision, CampaignSendDecision.budgetExhausted);
    expect(stopped.pagesSent, 0);
    expect(
        requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        isEmpty);
    // D88 R2-P2-A: + one uncounted ownership-status read (budget unchanged).
    expect(lane.httpSends(), 3);
    final ok = await runWithBudget(100,
        at: DateTime.now().toUtc().add(const Duration(minutes: 16)));
    expect(ok.decision, CampaignSendDecision.sent);
    expect(ok.committed, isTrue);
  });

  test('401 재시도는 실제 전송으로 센다 (P2-D)', () async {
    var ingestAttempts = 0;
    final lane = await openLane(intercept: (req) async {
      if (req.url.path.endsWith('/community-ingest-v3') &&
          !req.url.path.endsWith('/receipts')) {
        ingestAttempts++;
        if (ingestAttempts == 1) {
          return http.Response('{"protocol": 3}', 401);
        }
      }
      return null;
    });
    final store = lane.store;
    final snapshot = lane.snapshot;
    final key = lane.key;
    var seq = 7000;
    final result = await algorithmCampaignLane(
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
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256: sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256: snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: store,
      httpClient: lane.counting,
      token: ({rejected}) async => 'tok-test',
      current: () async => true,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, CampaignSendDecision.sent);
    // 논리 ingest 1건에 실제 전송 2건(401 재시도) + receipts 1건.
    final ingests = lane.requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .toList();
    expect(ingests, hasLength(2));
  });

  test('ingest 전 upload lease 상실은 HTTP 0건으로 중단한다 (P2-C)', () async {
    final lane = await openLane();
    final store = lane.store;
    final snapshot = lane.snapshot;
    final key = lane.key;
    var broke = false;
    final result = await algorithmCampaignLane(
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
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: (() {
        var n = 9000;
        return () async => ++n;
      })(),
      loadRaw: (_) async {
        if (!broke) {
          broke = true;
          // 원문 대조와 ingest 사이에 다른 실행이 upload lease를
          // 가져갔다고 가정한다.
          await store.db.update('leases', {'owner': 'upload:other'},
              where: 'name=?', whereArgs: ['upload']);
        }
        return RawSnapshotLoad(RawSnapshotState.ready, snapshot);
      },
      store: store,
      api: lane.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(lane.requests, isEmpty,
        reason: 'lease 상실 뒤에는 ingest·manifest HTTP를 보내지 않는다');
  });

  test('normal→campaign→변경된 normal revision은 단조 증가한다 (P2-A 전환)',
      () async {
    final lane = await openLane();
    final store = lane.store;
    // manifest target revision 3과 같은 journal.
    await store.db.update('source_journal', {'source_revision': 3});
    final state = SqlV3State(
        store.db, v3StateScope(owner: _account, dataset: 'a' * 64, local: 'local-1'));
    await state.initialize();
    const binding = {
      'connection_id': _connection,
      'consent_grant_id': _grant,
      'writer_epoch': 7,
    };
    final normal = V3Upload(
      api: lane.api,
      state: state,
      session: () async => testSession(),
      sequence: (_) async => 999,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'normal-run',
    );
    final first = await normal.event(
        v3ReadyInput('r-camp-1', lane.snapshot, DateTime.now().toUtc()),
        binding: binding);
    expect(first['source_revision'], 1);
    // campaign은 manifest target revision 3을 그대로 싣는다.
    var seq = 8000;
    final sent = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              lane.snapshot['supplement_sha256'] as String?,
          contentRevision: 3,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
      store: store,
      api: lane.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(sent.decision, CampaignSendDecision.sent);
    final ingest = lane.requests
        .where((r) => r.url.path.endsWith('community-ingest-v3'))
        .single;
    final campaignEvent =
        (decodeBody(ingest)['events'] as List).single as Map;
    expect(campaignEvent['source_revision'], 3);
    // 변경된 normal은 서버 공간에서 뒤로 가지 않는다: 3보다 커야 한다.
    // (map 56f026e receiver 463-478: 낮은 revision은 stale_ignored)
    final changed = rawSnapshot('{"result": {"clean": false}}',
        '2026-11-02T00:00:00Z', 'official', const {});
    final next = await normal.event(
        v3ReadyInput('r-camp-1', changed, DateTime.now().toUtc()),
        binding: binding);
    expect(next['source_revision'], greaterThan(3));
  });

  test('호출자 대역: 거부·허용·재개 (P2-B/D30)', () async {
    final lane = await openLane();
    final store = lane.store;
    final snapshot = lane.snapshot;
    var seq = 8100;
    Future<CampaignSendResult> call(String uploadAllowed, {DateTime? at}) =>
        algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: uploadAllowed),
          liveAdvertisement: const {'ingest': {'contracts': [3]}},
          isStaging: false,
          listItems: () => [
            CampaignItem(
              sourceReportKey: v3SourceKey('r-camp-1'),
              rawSha256:
                  sha256.convert(utf8.encode(lane.rawBody)).toString(),
              supplementSha256:
                  snapshot['supplement_sha256'] as String?,
              contentRevision: 1,
              state: 'candidate',
              exclusionReason: null,
            ),
          ],
          now: at ?? DateTime.now().toUtc(),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, snapshot),
          store: store,
          api: lane.api,
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
        );
    // 거부: sessionFactory 호출 없이 notReady.
    var factories = 0;
    final denied = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'denied'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => throw StateError('must not list'),
      now: DateTime.now().toUtc(),
      sessionFactory: () async {
        factories++;
        return testSession();
      },
      sign: (_) async => fakeDer(),
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: store,
      api: lane.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(denied.decision, CampaignSendDecision.notReady);
    expect(factories, 0);
    // 허용: 끝까지 전송한다.
    final allowed = await call('allowed');
    expect(allowed.decision, CampaignSendDecision.sent);
    expect(allowed.committed, isTrue);
    final sentRequests = lane.requests.length;
    expect(sentRequests, greaterThan(0));
    // 재개: 같은 호출자가 다시 부르면 재전송 없이 sent.
    final resumed = await call('allowed',
        at: DateTime.now().toUtc().add(const Duration(minutes: 16)));
    expect(resumed.decision, CampaignSendDecision.sent);
    expect(resumed.committed, isTrue);
    expect(lane.requests, hasLength(sentRequests),
        reason: '이미 commit된 실행은 재전송하지 않는다');
  });

  test('기본 HTTP 경로: caller current 거부는 HTTP 0건이다 (P2-C)', () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8700;
    var calls = 0;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async => 'tok-test',
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async {
        calls++;
        return false;
      },
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(lane.requests, isEmpty);
    expect(calls, greaterThan(0),
        reason: '고정 이후에도 caller current가 검사된다');
  });

  test('기본 HTTP 경로: 진행 중 caller 취소는 추가 전송을 막는다 (P2-C)', () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8800;
    var calls = 0;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async => 'tok-test',
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async {
        calls++;
        return calls <= 2;
      },
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    // ingest 1건까지만 나가고, 뒤쪽 전송은 취소된다.
    expect(lane.requests.length, lessThanOrEqualTo(1));
    expect(
        lane.requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        isEmpty);
  });

  test('기본 HTTP 경로: maxRequests=1이면 실제 전송 1건 뒤 중단한다 (P2-D)',
      () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8200;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async => 'tok-test',
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
      budget: const CampaignSliceBudget(maxRequests: 1),
    );
    expect(result.decision, CampaignSendDecision.budgetExhausted);
    // D88 R2-P2-A: 1 budgeted + 1 uncounted ownership-status read.
    expect(lane.requests.length, lessThanOrEqualTo(2));
  });

  test('기본 HTTP 경로: manifest JWT 대기 중 grant 교체는 stale 전송을 막는다 (P2-C)',
      () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8300;
    var tokens = 0;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async {
        tokens++;
        // ingest(1)·receipts(2) 다음 manifest 토큰 발급 대기 중에 grant 교체.
        if (tokens == 3) {
          await lane.store.setContext({
            ...liveCtx(),
            'consent_grant_id': '77777777-7777-4777-8777-777777777777',
          });
        }
        return 'tok-test';
      },
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(
        lane.requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        isEmpty,
        reason: 'grant 교체 뒤에는 stale manifest를 보내지 않는다');
  });

  test('기본 HTTP 경로: ingest JWT 대기 중 lease 상실은 전송을 막는다 (P2-C)',
      () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8400;
    var tokens = 0;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async {
        tokens++;
        // 첫 ingest 토큰 발급 대기 중에 다른 실행이 upload lease를 가져감.
        if (tokens == 1) {
          await lane.store.db.update('leases', {'owner': 'new-normal'},
              where: 'name=?', whereArgs: ['upload']);
        }
        return 'tok-test';
      },
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(lane.requests, isEmpty,
        reason: 'lease 상실 뒤에는 ingest HTTP를 보내지 않는다');
  });

  test('기본 HTTP 경로: manifest JWT 대기 중 epoch 교체는 저장·전송을 막는다 (P2-C)',
      () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8500;
    var epoch = 'e1';
    var tokens = 0;
    final result = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      httpClient: lane.counting,
      token: ({rejected}) async {
        tokens++;
        // manifest 토큰 발급 대기 중에 auth epoch 교체.
        if (tokens == 3) epoch = 'e2';
        return 'tok-test';
      },
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => epoch,
      current: () async => true,
      budget: const CampaignSliceBudget(
          timeBudget: Duration(seconds: 30), maxRequests: 100),
    );
    expect(result.decision, isNot(CampaignSendDecision.sent));
    expect(
        lane.requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        isEmpty,
        reason: 'epoch 교체 뒤에는 stale manifest를 보내지 않는다');
    final campaignStore = campaignSqlFixture(lane.store.db);
    await campaignStore.init();
    final record = await campaignStore.loadRun(lane.key);
    expect(record!.checkpoint['next_page'], 0,
        reason: 'epoch 경쟁에서 checkpoint는 전진하지 않는다');
  });

  test('중단된 head+floor 쓰기 뒤 재개도 revision을 낮추지 않는다 (P2-A)', () async {
    final lane = await openLane();
    final store = lane.store;
    await store.db.update('source_journal', {'source_revision': 3});
    final scope = v3StateScope(
        owner: _account, dataset: 'a' * 64, local: 'local-1');
    final state = SqlV3State(store.db, scope);
    await state.initialize();
    const binding = {
      'connection_id': _connection,
      'consent_grant_id': _grant,
      'writer_epoch': 7,
    };
    V3Upload uploader(V3State s, String ns) => V3Upload(
          api: lane.api,
          state: s,
          session: () async => testSession(),
          sequence: (_) async => 999,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'test-run',
          headNamespace: ns,
        );
    await uploader(state, '').event(
        v3ReadyInput('r-camp-1', lane.snapshot, DateTime.now().toUtc()),
        binding: binding);
    // head 저장은 통과시키고, 뒤따르는 rev write 한 번만 실패시킨다.
    final interrupted =
        uploader(_FailRevisionWrite(state), campaignHeadNamespace(1));
    final campaignInput =
        v3ReadyInput('r-camp-1', lane.snapshot, DateTime.now().toUtc());
    await expectLater(
        interrupted.event(campaignInput,
            binding: binding, revisionOverride: 3),
        throwsStateError);
    expect((await state.read('head:campaign:1:r-camp-1'))!['revision'], 3);
    expect((await state.read('rev:r-camp-1'))!['max'], 1);
    // 실제 DB close/reopen 뒤 같은 lane으로 재개한다.
    final path = store.path;
    await CommunityStore.closeForTest(path);
    final reopened = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    addTearDown(() => CommunityStore.closeForTest(reopened.path));
    var seq = 8600;
    final resumed = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              lane.snapshot['supplement_sha256'] as String?,
          contentRevision: 3,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
      store: reopened,
      api: lane.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(resumed.decision, CampaignSendDecision.sent);
    final wire = decodeBody(lane.requests.firstWhere(
        (r) => r.url.path.endsWith('community-ingest-v3')));
    expect(
        ((wire['events'] as List).single as Map)['source_revision'], 3);
    // head 재사용 때 floor가 복구되므로, 변경된 normal은 3보다 커진다.
    final changed = rawSnapshot('{"result": {"clean": false}}',
        '2026-11-02T00:00:00Z', 'official', const {});
    final nextState = SqlV3State(reopened.db, scope);
    final next = await uploader(nextState, '').event(
        v3ReadyInput('r-camp-1', changed, DateTime.now().toUtc()),
        binding: binding);
    expect(next['source_revision'], greaterThan(3));
  });

  test('작은 slice 반복은 완료 receipt를 반복하지 않고 전진한다 (P2-D)', () async {
    final lane = await openLane();
    final snapshot = lane.snapshot;
    var seq = 8900;
    Future<CampaignSendResult> send(int max, int step) => algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed'),
          liveAdvertisement: const {'ingest': {'contracts': [3]}},
          isStaging: false,
          listItems: () => [
            CampaignItem(
              sourceReportKey: v3SourceKey('r-camp-1'),
              rawSha256:
                  sha256.convert(utf8.encode(lane.rawBody)).toString(),
              supplementSha256:
                  snapshot['supplement_sha256'] as String?,
              contentRevision: 1,
              state: 'candidate',
              exclusionReason: null,
            ),
          ],
          now: DateTime.now().toUtc().add(Duration(minutes: 16 * step)),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, snapshot),
          store: lane.store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
          budget: CampaignSliceBudget(maxRequests: max),
        );
    final first = await send(2, 0);
    expect(first.decision, CampaignSendDecision.budgetExhausted);
    CampaignSendResult? last;
    for (var i = 1; i <= 4; i++) {
      last = await send(1, i);
    }
    expect(last!.decision, CampaignSendDecision.sent,
        reason: '완료된 receipt 재조회가 예산을 독점하면 안 된다');
    // ingest는 최초 1건만 나가고, 이후 slice는 manifest·commit으로 전진한다.
    expect(
        lane.requests
            .where((r) => r.url.path.endsWith('community-ingest-v3')),
        hasLength(1));
    expect(
        lane.requests.where((r) => r.url.path.endsWith('/campaign/manifest')),
        hasLength(1));
  });

  test('100건 처리 뒤 maxRequests=4 slice가 끝까지 재개한다 (P2-D)', () async {    var rejectManifest = true;
    final lane = await openLane(
        // Slice correctness, not FFI message scheduling: retain the real file
        // DB, WAL/FULL sync and transactions; avoid per-SQL isolate round trips.
        factory: databaseFactoryFfiNoIsolate,
        intercept: (req) async {
      if (rejectManifest && req.url.path.endsWith('/campaign/manifest')) {
        return http.Response(
            '{"error": {"code": "temporary", "retryable": true}}', 503);
      }
      return null;
    });
    final original = (await lane.store.db.query('source_journal')).single;
    final ids = ['r-camp-1'];
    for (var i = 2; i <= 100; i++) {
      final id = 'r-camp-$i';
      ids.add(id);
      await lane.store.db.insert('source_journal', {
        ...original,
        'event_id': 'evt-$i',
        'source_report_id': id,
        'source_revision': i,
      });
    }
    var seq = 9000;
    Future<CampaignSendResult> send(int max, int attempt) => algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed'),
          liveAdvertisement: const {'ingest': {'contracts': [3]}},
          isStaging: false,
          listItems: () => [
            for (final id in ids)
              CampaignItem(
                sourceReportKey: v3SourceKey(id),
                rawSha256:
                    sha256.convert(utf8.encode(lane.rawBody)).toString(),
                supplementSha256:
                    lane.snapshot['supplement_sha256'] as String?,
                contentRevision: int.parse(id.split('-').last),
                state: 'candidate',
                exclusionReason: null,
              ),
          ],
          now: DateTime.now().toUtc().add(Duration(minutes: 16 * attempt)),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          store: lane.store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
          budget: CampaignSliceBudget(
              maxRequests: max, timeBudget: const Duration(minutes: 2)),
        );
    final first = await send(1000, 0);
    expect(first.decision, CampaignSendDecision.notReady);
    expect(
        lane.requests
            .where((r) => r.url.path.endsWith('community-ingest-v3')),
        hasLength(100));
    rejectManifest = false;
    final start = lane.requests.length;
    CampaignSendResult? last;
    for (var i = 1; i <= 3; i++) {
      last = await send(4, i);
    }
    final retries = lane.requests.skip(start).toList();
    // 완료 receipt 재조회가 예산을 독점하지 않는다: 재개분은 manifest·commit이다.
    expect(
        retries.where((r) => r.url.path.endsWith('/receipts')), isEmpty);
    expect(
        retries.where((r) => r.url.path.endsWith('/campaign/manifest')),
        hasLength(1));
    expect(
        retries.where((r) => r.url.path.endsWith('/campaign/manifest/commit')),
        hasLength(1));
    expect(last!.decision, CampaignSendDecision.sent);
    expect(last.committed, isTrue);
  // 100 real SQLite items + three resumptions are functional coverage.
  // Keep every fence/transaction; see docs/testing/campaign-slice-tests.md.
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('published·pending·failed·unknown 혼합 100건도 slice가 전진한다 (P2-D)', () async {
    // Astra pending_progress probe 이관: 미완료 receipt가 앞 chunk 예산을
    // 독점하지 않고 pending manifest·뒤쪽이 전진해야 한다. 파싱 결과를
    // 완료로 바꾸거나 미확인 canonical 요청을 버리지 않는다.
    var rejectManifest = true;
    final events = <String, Map<String, Object?>>{};
    Map<String, Object?> contentOf(Map e) => {
          'source_report_key': v3SourceKey(e['source_report_id'] as String),
          'raw_sha256': (e['raw'] as Map)['sha256'],
          'supplement_sha256': e['supplement_sha256'],
          'content_revision': e['source_revision'],
        };
    // 인덱스별 혼합: 1→published, 2→parse_pending, 3→parse_failed,
    // 0→unknown (25건씩).
    String mixedState(String eventId) {
      final n = int.parse(eventId.split('-').last);
      switch (n % 4) {
        case 1:
          return 'published';
        case 2:
          return 'parse_pending';
        case 3:
          return 'parse_failed';
        default:
          return 'unknown';
      }
    }

    final lane = await openLane(
        // Slice correctness, not FFI message scheduling: retain the real file
        // DB, WAL/FULL sync and transactions; avoid per-SQL isolate round trips.
        factory: databaseFactoryFfiNoIsolate,
        intercept: (req) async {
      if (rejectManifest && req.url.path.endsWith('/campaign/manifest')) {
        return http.Response(
            '{"error": {"code": "temporary", "retryable": true}}', 503);
      }
      final body = decodeBody(req);
      if (req.url.path.endsWith('/community-ingest-v3') &&
          !req.url.path.endsWith('/receipts')) {
        final e = (body['events'] as List).single as Map;
        events[e['event_id'] as String] = e.cast<String, Object?>();
        return null;
      }
      if (req.url.path.endsWith('/receipts')) {
        return http.Response(
            jsonEncode({
              'protocol': 3,
              'results': [
                for (final id in (body['event_ids'] as List).cast<String>())
                  {
                    'event_id': id,
                    'attested': true,
                    'state': mixedState(events[id]!['source_report_id'] as String),
                    'receipt_id': 'receipt-x',
                    'content': contentOf(events[id]!),
                    'not_public_reason': null,
                  },
              ],
            }),
            200);
      }
      return null;
    });
    final original = (await lane.store.db.query('source_journal')).single;
    final ids = ['r-camp-1'];
    for (var i = 2; i <= 100; i++) {
      final id = 'r-camp-$i';
      ids.add(id);
      await lane.store.db.insert('source_journal', {
        ...original,
        'event_id': 'evt-$i',
        'source_report_id': id,
        'source_revision': i,
      });
    }
    var seq = 9100;
    Future<CampaignSendResult> send(int max, int attempt) => algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed'),
          liveAdvertisement: const {'ingest': {'contracts': [3]}},
          isStaging: false,
          listItems: () => [
            for (final id in ids)
              CampaignItem(
                sourceReportKey: v3SourceKey(id),
                rawSha256:
                    sha256.convert(utf8.encode(lane.rawBody)).toString(),
                supplementSha256:
                    lane.snapshot['supplement_sha256'] as String?,
                contentRevision: int.parse(id.split('-').last),
                state: 'candidate',
                exclusionReason: null,
              ),
          ],
          now: DateTime.now().toUtc().add(Duration(minutes: 16 * attempt)),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          store: lane.store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
          budget: CampaignSliceBudget(
              maxRequests: max, timeBudget: const Duration(minutes: 2)),
        );
    final first = await send(1000, 0);
    expect(first.decision, CampaignSendDecision.notReady);
    expect(
        lane.requests
            .where((r) => r.url.path.endsWith('community-ingest-v3')),
        hasLength(100));
    rejectManifest = false;
    final start = lane.requests.length;
    CampaignSendResult? last;
    for (var i = 1; i <= 3; i++) {
      last = await send(4, i);
    }
    final retries = lane.requests.skip(start).toList();
    // 미완료 receipt 재조회가 예산을 독점하지 않는다: 재개분은 제어 요청이다.
    expect(retries.where((r) => r.url.path.endsWith('/receipts')), isEmpty);
    expect(
        retries.where((r) => r.url.path.endsWith('/campaign/manifest')),
        hasLength(1));
    expect(
        retries.where((r) => r.url.path.endsWith('/campaign/manifest/commit')),
        hasLength(1));
    // ingest는 최초 100건 그대로, 미확인 canonical 요청을 버리지 않았다.
    expect(
        lane.requests
            .where((r) => r.url.path.endsWith('community-ingest-v3')),
        hasLength(100));
    expect(last!.decision, CampaignSendDecision.sent);
    expect(last.committed, isTrue);
  // 100 real SQLite items + three resumptions are functional coverage.
  // Keep every fence/transaction; see docs/testing/campaign-slice-tests.md.
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('일반 due worker가 campaign receipt due를 인계받아 소비한다 (P2-A handoff)',
      () async {
    // campaign lane으로 1건 전송한다. receipt는 미완료로 둔다.
    var receiptCalls = 0;
    final events = <String, Map<String, Object?>>{};
    Map<String, Object?> contentOf(Map e) => {
          'source_report_key': v3SourceKey(e['source_report_id'] as String),
          'raw_sha256': (e['raw'] as Map)['sha256'],
          'supplement_sha256': e['supplement_sha256'],
          'content_revision': e['source_revision'],
        };
    final lane = await openLane(intercept: (req) async {
      final body = decodeBody(req);
      if (req.url.path.endsWith('/community-ingest-v3') &&
          !req.url.path.endsWith('/receipts')) {
        final e = (body['events'] as List).single as Map;
        events[e['event_id'] as String] = e.cast<String, Object?>();
        return null;
      }
      if (req.url.path.endsWith('/receipts')) {
        receiptCalls++;
        final ids = (body['event_ids'] as List).cast<String>();
        // 최초 조회는 미완료, 이후 재조회는 완료로 답한다.
        final state = receiptCalls == 1 ? 'waiting' : 'published';
        return http.Response(
            jsonEncode({
              'protocol': 3,
              'results': [
                for (final id in ids)
                  {
                    'event_id': id,
                    'attested': true,
                    'state': state,
                    'receipt_id': 'receipt-x',
                    'content': contentOf(events[id]!),
                    'not_public_reason': null,
                  },
              ],
            }),
            200);
      }
      return null;
    });
    final snapshot = lane.snapshot;
    var seq = 9200;
    final sent = await algorithmCampaignLane(
      key: lane.key,
      status: CampaignStatusInput(
          generation: 1,
          state: 'pending',
          operation: 'collect',
          uploadAllowed: 'allowed'),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      listItems: () => [
        CampaignItem(
          sourceReportKey: v3SourceKey('r-camp-1'),
          rawSha256:
              sha256.convert(utf8.encode(lane.rawBody)).toString(),
          supplementSha256:
              snapshot['supplement_sha256'] as String?,
          contentRevision: 1,
          state: 'candidate',
          exclusionReason: null,
        ),
      ],
      now: DateTime.now().toUtc(),
      sessionFactory: () async => testSession(),
      sign: (_) async => fakeDer(),
      sequenceAllocator: () async => ++seq,
      loadRaw: (_) async =>
          RawSnapshotLoad(RawSnapshotState.ready, snapshot),
      store: lane.store,
      api: lane.api,
      sessionOwner: () async => _account,
      sessionLoginEpoch: () async => 'e1',
      current: () async => true,
    );
    expect(sent.decision, CampaignSendDecision.sent);
    expect(sent.committed, isTrue);
    final scope = v3StateScope(
        owner: _account, dataset: 'a' * 64, local: 'local-1');
    final campState = SqlV3State(lane.store.db, scope);
    final campIngest = decodeBody(lane.requests.firstWhere(
        (r) => r.url.path.endsWith('community-ingest-v3')));
    final campEventId =
        ((campIngest['events'] as List).single as Map)['event_id'] as String;
    // 미완료 receipt 행과 due 행이 남는다.
    expect((await campState.read('receipt:$campEventId'))!['state'],
        'waiting');
    expect(await campState.read('receipt_due:$campEventId'), isNotNull);
    // 재시작을 모사한다: DB를 닫고 다시 연다.
    final path = lane.store.path;
    await CommunityStore.closeForTest(path);
    final reopened = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    addTearDown(() => CommunityStore.closeForTest(reopened.path));
    // 시간 경과를 모사한다: due 시각을 과거로 당긴다.
    final reopenedState = SqlV3State(reopened.db, scope);
    await reopenedState.initialize();
    await reopenedState.write('receipt_due:$campEventId', {'ms': 1});
    // 일반 lane이 새 입력을 보내면서 due를 소비한다.
    // A restarted worker owns a fresh HTTP adapter and original unit writer;
    // never reuse the previous unit's captured ownership authority.
    final normalResult = await algorithmUnitBody(
      db: reopened.db,
      owner: _account,
      body: (unit) => V3Upload(
        api: V3Http(
          origin: 'https://x.test',
          publicKey: 'pk-test',
          client: lane.mockClient,
          token: ({rejected}) async => 'tok-test',
          current: () async => true,
        ),
        state: authorizedV3StateRoot(
          database: reopened.db,
          ticket: unit.ticket,
          write: unit.write,
          scope: scope,
        ),
        session: () async => testSession(),
        sequence: (_) async => ++seq,
        sign: (_) async => fakeDer(),
        current: () async => true,
        runId: () async => 'normal-run',
      ).run(
        inputs: [
          {...v3ReadyInput('r-new', snapshot, DateTime.now().toUtc())},
        ],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      ),
    );
    expect(normalResult['sent'], 1);
    // campaign event가 실제로 재조회되고 로컬 상태가 갱신·정리됐다.
    final repolls = lane.requests
        .where((r) => r.url.path.endsWith('/receipts'))
        .map(decodeBody)
        .toList();
    expect(
        repolls.any((b) =>
            (b['event_ids'] as List).contains(campEventId)),
        isTrue);
    expect((await reopenedState.read('receipt:$campEventId'))!['state'],
        'published');
    expect(await reopenedState.read('receipt_due:$campEventId'), isNull);
    // generation 경계: campaign G1 head는 그대로, normal head는 따로 있다.
    final campHead = await reopenedState.read('head:campaign:1:r-camp-1');
    expect(campHead!['revision'], 1);
    final normalHead = await reopenedState.read('head:r-new');
    expect(normalHead, isNotNull);
    expect((normalHead!['event'] as Map)['event_id'],
        isNot((campHead['event'] as Map)['event_id']));
  });

  test('복구 batch의 최초 receipt도 원본 lane namespace를 유지한다 (P2-A)',
      () async {
    // Astra recovered_receipt probe 이관 (출처 표기): campaign batch가
    // 중단된 뒤 일반 lane이 복구해 최초 receipt를 저장해도 namespace는
    // 원본 소유 lane·generation(campaign:1:)이다.
    var published = false;
    var rejectIngest = true;
    String? initialDigest;
    final events = <String, Map<String, Object?>>{};
    Map<String, Object?> content(Map e) => {
          'source_report_key': v3SourceKey(e['source_report_id'] as String),
          'raw_sha256': (e['raw'] as Map)['sha256'],
          'supplement_sha256': e['supplement_sha256'],
          'content_revision': e['source_revision'],
        };
    var polls = 0;
    final lane = await openLane(intercept: (req) async {
      final body = decodeBody(req);
      if (req.url.path.endsWith('/community-ingest-v3') &&
          !req.url.path.endsWith('/receipts')) {
        final e = (body['events'] as List).single as Map;
        events[e['event_id'] as String] = e.cast<String, Object?>();
        if (rejectIngest) {
          initialDigest = v3HashForRequest(body);
          return http.Response(
              '{"error": {"code": "temporary", "retryable": true}}', 503);
        }
        // 원본 canonical 요청 그대로 재전송해야 한다.
        expect(v3HashForRequest(body), initialDigest);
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
                  'event_id': e['event_id'],
                  'status': 'stored',
                  'durable': true,
                  'attested': true,
                  'receipt_id': 'receipt-x',
                  'content': content(e),
                  'parse_status': 'pending',
                  'publication_status': 'pending',
                  'not_public_reason': null,
                },
              ],
            }),
            200);
      }
      if (req.url.path.endsWith('/receipts')) {
        polls++;
        return http.Response(
            jsonEncode({
              'protocol': 3,
              'results': [
                for (final id in (body['event_ids'] as List).cast<String>())
                  {
                    'event_id': id,
                    'attested': true,
                    'state': published ? 'published' : 'parse_pending',
                    'receipt_id': 'receipt-x',
                    'content': content(events[id]!),
                    'not_public_reason': null,
                  },
              ],
            }),
            200);
      }
      return null;
    });
    var seq = 9300;
    Future<CampaignSendResult> send() => algorithmCampaignLane(
          key: lane.key,
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed'),
          liveAdvertisement: const {'ingest': {'contracts': [3]}},
          isStaging: false,
          listItems: () => [
            CampaignItem(
              sourceReportKey: v3SourceKey('r-camp-1'),
              rawSha256:
                  sha256.convert(utf8.encode(lane.rawBody)).toString(),
              supplementSha256:
                  lane.snapshot['supplement_sha256'] as String?,
              contentRevision: 1,
              state: 'candidate',
              exclusionReason: null,
            ),
          ],
          now: DateTime.now().toUtc(),
          sessionFactory: () async => testSession(),
          sign: (_) async => fakeDer(),
          sequenceAllocator: () async => ++seq,
          loadRaw: (_) async =>
              RawSnapshotLoad(RawSnapshotState.ready, lane.snapshot),
          store: lane.store,
          httpClient: lane.counting,
          token: ({rejected}) async => 'tok-test',
          sessionOwner: () async => _account,
          sessionLoginEpoch: () async => 'e1',
          current: () async => true,
        );
    final first = await send();
    expect(first.decision, CampaignSendDecision.notReady);
    expect(polls, 0);
    // 실제 DB close/reopen: campaign head와 pending batch가 남는다.
    final path = lane.store.path;
    await CommunityStore.closeForTest(path);
    final reopened = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    addTearDown(() => CommunityStore.closeForTest(reopened.path));
    final scope = v3StateScope(
        owner: _account, dataset: 'a' * 64, local: 'local-1');
    final state = SqlV3State(reopened.db, scope);
    final id = events.keys.single;
    expect(await state.read('batch:$id'), isNotNull);
    expect(await state.read('receipt:$id'), isNull);
    expect(await state.read('head:campaign:1:r-camp-1'), isNotNull);
    // 일반 worker가 같은 scope의 pending batch를 재개한다 (입력 없음).
    rejectIngest = false;
    var later = DateTime.now().toUtc().add(const Duration(minutes: 2));
    Future<Map<String, int>> normal() => V3Upload(
          api: lane.api,
          state: state,
          session: () async => testSession(),
          sequence: (_) async => ++seq,
          sign: (_) async => fakeDer(),
          current: () async => true,
          runId: () async => 'normal-test-run',
          now: () => later,
        ).run(
          inputs: const [],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          binding: const {
            'connection_id': _connection,
            'consent_grant_id': _grant,
            'writer_epoch': 7,
          },
        );
    final recovered = await normal();
    expect(recovered['sent'], 1);
    expect(polls, 1);
    expect(await state.read('batch:$id'), isNull);
    final stored = await state.read('receipt:$id');
    expect(stored!['state'], 'parse_pending');
    // 최초 receipt의 namespace는 복구 worker가 아니라 원본 lane 것이다.
    expect(stored['_head_namespace'], 'campaign:1:');
    expect(await state.read('head:r-camp-1'), isNull,
        reason: '복구는 normal head를 만들지 않는다');
    // due 도래 뒤 같은 worker가 다시 실행하면 갱신·정리된다.
    published = true;
    later = later.add(const Duration(minutes: 20));
    await normal();
    expect(polls, 2);
    expect((await state.read('receipt:$id'))!['state'], 'published');
    expect(await state.read('receipt_due:$id'), isNull);
    // owner/dataset/local scope 격리: 다른 저장소에는 보이지 않는다.
    final foreign = SqlV3State(
        reopened.db,
        v3StateScope(
            owner: _account, dataset: 'a' * 64, local: 'other-local'));
    expect(await foreign.read('receipt:$id'), isNull);
    expect(await foreign.read('head:campaign:1:r-camp-1'), isNull);
  });
  test('resume_guard_allows_verified_new_intent', () async {
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final state = SqlV3State(db, 'scope');
    await state.initialize();
    await db.execute(
      'CREATE TABLE source_journal(event_id TEXT, local_dataset_id TEXT, dataset_key TEXT, source_report_id TEXT, contributor_fingerprint TEXT, connection_id TEXT, writer_epoch INTEGER, consent_grant_id TEXT, source_revision INTEGER, raw_event_json TEXT)',
    );
    var tick = DateTime.utc(2026, 10, 28);
    final api = fixture.Api()..receiptState = 'published';
    const binding = {
      'connection_id': _connection,
      'consent_grant_id': _grant,
      'writer_epoch': 7,
    };
    V3Upload worker(String ns, {Map<String, Object?>? bind}) => V3Upload(
      api: api,
      state: state,
      session: () async => fixture.issued(),
      sequence: (_) async => 1,
      sign: (_) async => fakeDer(),
      current: () async => true,
      runId: () async => 'run',
      headNamespace: ns,
      now: () => tick,
      journalEvidence: (input) => v3JournalEvidence(
        db,
        local: 'local',
        dataset: 'a' * 64,
        contributor: 'contributor',
        binding: bind ?? binding,
        input: input,
      ),
    );
    Map<String, Object?> ready(int size) => fixture.input('r-guard', size);
    Future<void> journal(int revision, Map<String, Object?> input) => db
        .insert('source_journal', {
          'event_id': 'j$revision',
          'local_dataset_id': 'local',
          'dataset_key': 'a' * 64,
          'source_report_id': 'r-guard',
          'contributor_fingerprint': 'contributor',
          ...binding,
          'source_revision': revision,
          'raw_event_json': jsonEncode(input),
        })
        .then((_) {});
    await journal(10, ready(20));
    final a = await worker('').event(ready(20), binding: binding);
    final firstId = a['event_id'] as String;
    final oldB = await worker('').event(ready(30), binding: binding);
    await quarantineEntry(
      state,
      keyId: firstId,
      reason: 'test',
      sourceReportId: 'r-guard',
      rawSha256: (a['raw'] as Map)['sha256'],
      supplementSha256: a['supplement_sha256'],
      connectionId: _connection,
      consentGrantId: _grant,
      writerEpoch: 7,
      quarantinedAtMs: tick.millisecondsSinceEpoch,
      observation: await state.read('observation:$firstId'),
    );
    Future<void> blocked(String ns) => expectLater(
      worker(ns).event(ready(20), binding: binding),
      throwsA(predicate((e) => e is StateError && e.message == 'quarantined')),
    );
    await blocked('');
    await blocked('campaign:1:');
    // B observed before quarantine, ACK/receipt received later: still blocked.
    tick = tick.add(const Duration(hours: 1));
    await worker('').run(
      inputs: [ready(30)],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    expect(
      (await state.read('receipt:${oldB['event_id']}'))!['attested'],
      true,
    );
    await blocked('');
    // Only B actually created after quarantine permits A->B->A.
    tick = tick.add(const Duration(hours: 1));
    await worker('').run(
      inputs: [ready(40)],
      version: '2.7.0',
      trigger: 'manual',
      datasetKey: 'a' * 64,
      binding: binding,
    );
    final second = await worker('').event(ready(20), binding: binding);
    expect(second['event_id'], isNot(firstId));
    expect(second['source_revision'], 4);
    expect(await state.read('quarantined:$firstId'), isNotNull);
    // Remove intermediate proof to isolate the journal/manifest exception.
    for (final key in (await state.entries('receipt:')).keys) {
      await state.remove(key);
    }
    await state.remove('head:r-guard');
    await journal(20, ready(40)); // new number, wrong selected-row content
    await blocked('campaign:2:');
    await journal(21, ready(20)); // correct selected row and target content
    final campaign = await worker(
      'campaign:2:',
    ).event(ready(20), binding: binding, revisionOverride: 21);
    expect(campaign['source_revision'], 21);
    expect(campaign['event_id'], isNot(firstId));
    const newBinding = {
      'connection_id': 'new',
      'consent_grant_id': 'new',
      'writer_epoch': 8,
    };
    final rebound = await worker(
      '',
      bind: newBinding,
    ).event(ready(20), binding: newBinding);
    expect(rebound['event_id'], isNot(firstId));
    expect(await state.read('quarantined:$firstId'), isNotNull);
  });
}
