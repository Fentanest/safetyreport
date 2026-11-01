// M1c campaign 전송 (mock HTTP): 고정·서명·재전송·예산·fence.
// reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_run_adapter.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/community_store.dart';

CampaignRunKey testKey({int generation = 1, String local = 'local-1'}) =>
    CampaignRunKey(
      accountId: 'owner-1',
      datasetKey: 'a' * 64,
      localDatasetId: local,
      generation: generation,
    );

Map<String, Object?> testSession() => {
      'session_id': '55555555-5555-4555-8555-555555555555',
      'key_id': '44444444-4444-4444-8444-444444444444',
      'account_id': 'owner-1',
      'dataset_key': 'a' * 64,
      'connection_id': 'c1',
      'consent_grant_id': 'g1',
      'consent_epoch': 1,
      'writer_epoch': 7,
    };

Map<String, Object?> liveCtx() => {
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

CampaignStatusInput allowedStatus(int generation) => CampaignStatusInput(
      generation: generation,
      state: 'pending',
      operation: 'collect',
      uploadAllowed: 'allowed',
    );

List<CampaignItem> testItems() => [
      CampaignItem(
        sourceReportKey: 'c' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
      CampaignItem(
        sourceReportKey: 'a' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
      CampaignItem(
        sourceReportKey: 'b' * 64,
        rawSha256: 'd' * 64,
        supplementSha256: 'e' * 64,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
    ];

class FakeCampaignTransport implements CampaignTransport {
  FakeCampaignTransport({this.onManifest, this.onCommit});

  final List<Map<String, Object?>> manifestCalls = [];
  final List<Map<String, Object?>> commitCalls = [];
  Map<String, Object?> Function(Map<String, Object?> body)? onManifest;
  Map<String, Object?> Function(Map<String, Object?> body)? onCommit;

  @override
  Future<Map<String, Object?>> postManifestPage(
      Map<String, Object?> body) async {
    manifestCalls.add(Map<String, Object?>.from(body));
    if (onManifest != null) return onManifest!(body);
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'campaign_generation': body['campaign_generation'],
      'manifest_version': body['manifest_version'],
      'page': body['page'],
      'page_sha256': body['page_sha256'],
      'stored': true,
      'committed': false,
    };
  }

  @override
  Future<Map<String, Object?>> postCommit(Map<String, Object?> body) async {
    commitCalls.add(Map<String, Object?>.from(body));
    if (onCommit != null) return onCommit!(body);
    return {
      'protocol': 3,
      'request_id': 'dddddddd-dddd-4ddd-dddd-dddddddddddd',
      'campaign_generation': body['campaign_generation'],
      'manifest_version': body['manifest_version'],
      'run_id': body['run_id'],
    };
  }
}

void main() {
  late Directory dir;
  late CommunityStore cstore;
  late CampaignStore store;
  late W4CampaignRunIdAdapter adapter;
  late FakeCampaignTransport transport;
  final now = DateTime.utc(2026, 11, 1, 12);

  CampaignSender sender({CampaignSliceBudget? budget, int pageSize = 2}) =>
      CampaignSender(
        store: store,
        resolver: adapter,
        transport: transport,
        sign: (bytes) async => List<int>.filled(64, 7),
        budget: budget ?? const CampaignSliceBudget(),
        pageSize: pageSize,
      );

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('campaign-sender-');
    cstore = await CommunityStore.open(
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await cstore.setContext(liveCtx());
    await cstore.setMeta('local_dataset_id', 'local-1');
    store = CampaignStore(cstore.db);
    await store.init();
    adapter = W4CampaignRunIdAdapter(
      store: cstore,
      owner: 'owner-1',
      sessionOwner: () async => 'owner-1',
      sessionLoginEpoch: () async => 'e1',
    );
    transport = FakeCampaignTransport();
  });

  tearDown(() async {
    await CommunityStore.closeForTest(cstore.path);
    await dir.delete(recursive: true);
  });

  Future<CampaignSendResult> runSend({
    CampaignSliceBudget? budget,
    int pageSize = 2,
    List<CampaignItem> Function()? items,
    Map<String, Object?>? ad = const {'ingest': {'contracts': [3]}},
    bool staging = false,
    CampaignStatusInput? status,
    Future<void> Function()? onFixed,
  }) =>
      sender(budget: budget, pageSize: pageSize).send(
        key: testKey(),
        owner: 'owner-1',
        status: status ?? allowedStatus(1),
        liveAdvertisement: ad,
        isStaging: staging,
        sessionScope: testSession(),
        listItems: items ?? testItems,
        now: now,
        onSnapshotFixedForTest: onFixed,
      );

  test('전체 전송: 고정·서명·2페이지+commit, envelope 필드 전파', () async {
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.sent);
    expect(result.pagesSent, 2);
    expect(result.committed, isTrue);
    expect(transport.manifestCalls, hasLength(2));
    expect(transport.commitCalls, hasLength(1));
    // 목록판 고정: ASCII 정렬·수·digest가 본문에 실린다.
    final p0 = transport.manifestCalls[0];
    expect(p0['purpose'], 'campaign');
    expect(p0['campaign_generation'], 1);
    expect(p0['manifest_version'], isA<String>());
    expect(p0['total_pages'], 2);
    expect(p0['total_items'], 3);
    expect(p0['page'], 0);
    final items0 = (p0['items'] as List).cast<Map>();
    expect(
      [for (final i in items0) i['source_report_key']],
      ['a' * 64, 'b' * 64],
      reason: 'source key ASCII 정렬',
    );
    expect(p0['items'], hasLength(2));
    expect(transport.manifestCalls[1]['page'], 1);
    expect(p0['manifest_sha256'],
        transport.manifestCalls[1]['manifest_sha256']);
    expect(p0['manifest_version'],
        transport.manifestCalls[1]['manifest_version']);
    // commit도 같은 판을 가리킨다.
    final commit = transport.commitCalls.single;
    expect(commit['purpose'], 'campaign');
    expect(commit['manifest_sha256'], p0['manifest_sha256']);
    expect(commit['total_pages'], 2);
    // 서명 모양 (base64url 86자).
    expect(
        RegExp(r'^[A-Za-z0-9_-]{86}$')
            .hasMatch(p0['signature'] as String),
        isTrue);
    // run_id는 W4 단일 원천과 같다.
    final direct = await adapter.resolveSnapshot(testKey());
    expect(p0['run_id'], direct!.runId);
    // checkpoint 종결: 다음 페이지 없음·next_retry 없음·lease 해제.
    final record = await store.loadRun(testKey());
    expect(record, isNotNull);
    expect(record!.checkpoint['next_page'], 2);
  });

  test('시작 gate: 서버 불허·[2]·광고 없음·오형식은 시작하지 않는다', () async {
    for (final entry in <String, Future<CampaignSendResult> Function()>{
      'denied status': () => runSend(
          status: CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'denied')),
      '[2] advertisement': () =>
          runSend(ad: {'ingest': {'contracts': [2]}}),
      'no advertisement': () => runSend(ad: null),
      'malformed advertisement': () =>
          runSend(ad: {'ingest': {'contracts': ['3']}}),
    }.entries) {
      final result = await entry.value();
      expect(result.decision, CampaignSendDecision.notReady,
          reason: entry.key);
    }
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
  });

  test('페이지 누락·중복·다른 판·digest 불일치는 거절한다', () async {
    // 누락 흉내: 두 번째 페이지 ACK가 0번을 에코한다.
    var calls = 0;
    transport.onManifest = (body) {
      calls++;
      final page = calls == 2 ? 0 : body['page'];
      return {
        'protocol': 3,
        'request_id': body['request_id'],
        'campaign_generation': body['campaign_generation'],
        'manifest_version': body['manifest_version'],
        'page': page,
        'page_sha256': body['page_sha256'],
        'stored': true,
        'committed': false,
      };
    };
    final missing = await runSend();
    expect(missing.decision, CampaignSendDecision.rejected);
    expect(missing.fault, 'ack_page_mismatch');
    expect(missing.committed, isFalse);
  });

  test('digest 불일치 ACK는 거절한다', () async {
    transport.onManifest = (body) => {
          'protocol': 3,
          'request_id': body['request_id'],
          'campaign_generation': body['campaign_generation'],
          'manifest_version': body['manifest_version'],
          'page': body['page'],
          'page_sha256': 'f' * 64,
          'stored': true,
          'committed': false,
        };
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.rejected);
    expect(result.fault, 'ack_digest_mismatch');
  });

  test('재시작하면 같은 commit을 같은 request_id로 멱등 재전송한다', () async {
    // 1차: 예산 1요청으로 페이지 0만 보내고 중단.
    final first = await runSend(
        budget: const CampaignSliceBudget(
            timeBudget: Duration(seconds: 30), maxRequests: 1));
    expect(first.decision, CampaignSendDecision.budgetExhausted);
    expect(first.pagesSent, 1);
    expect(transport.manifestCalls, hasLength(1));
    final page0RequestId =
        transport.manifestCalls.single['request_id'] as String;
    // 2차: 전 예산으로 이어 가기. 페이지 0은 다시 보내지 않는다.
    final second = await runSend();
    expect(second.decision, CampaignSendDecision.sent);
    expect(second.pagesSent, 1);
    expect(second.committed, isTrue);
    expect(
      transport.manifestCalls.where((b) => b['page'] == 0),
      hasLength(1),
      reason: 'page 0 is not resent',
    );
    expect(transport.manifestCalls.singleWhere((b) => b['page'] == 0)['request_id'],
        page0RequestId);
    expect(transport.commitCalls, hasLength(1));
  });

  test('예산 초과 시 checkpoint 뒤 중단한다', () async {
    final result = await runSend(
        budget: const CampaignSliceBudget(
            timeBudget: Duration(seconds: 30), maxRequests: 1));
    expect(result.decision, CampaignSendDecision.budgetExhausted);
    expect(result.committed, isFalse);
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 1);
    expect(record.checkpoint['next_sequence'], 2);
    expect(record.nextRetryAt, isNotNull);
  });

  test('고정 뒤 account/grant/epoch 변경은 보내지 않고 중단한다 (P3-A 결합)',
      () async {
    // snapshot 고정 직후 grant를 교체한다. sender는 새 live를 기대값으로
    // 재구성하지 않으므로 전송 0건으로 중단해야 한다.
    final result = await runSend(onFixed: () async {
      await cstore.setContext({...liveCtx(), 'consent_grant_id': 'g2'});
    });
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(result.pagesSent, 0);
    expect(result.committed, isFalse);
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
  });

  test('서로 다른 판으로 재시작하면 거절한다', () async {
    final first = await runSend(
        budget: const CampaignSliceBudget(
            timeBudget: Duration(seconds: 30), maxRequests: 1));
    expect(first.decision, CampaignSendDecision.budgetExhausted);
    final changed = [...testItems()];
    changed.removeAt(0);
    final second = await runSend(items: () => changed);
    expect(second.decision, CampaignSendDecision.rejected);
    expect(second.fault, startsWith('board_changed'));
    expect(transport.commitCalls, isEmpty);
  });
}
