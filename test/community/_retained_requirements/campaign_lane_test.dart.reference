import '../../support/campaign_lane_sql_fixture.dart';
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
    show CountingHttpClient, CampaignSendDecision, CampaignSendResult;
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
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
  final store = await CommunityStore.open(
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

}
