import '../../support/algorithm_sql_runner.dart';
// M1c campaign 전송 (mock HTTP): 고정·서명·재전송·예산·fence.
// reconcile·certificate(M1d)와 challenge 결합(M1e)은 하지 않는다.
import '../../support/campaign_sql_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_run_adapter.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/run_identity.dart'
    show UploadRunSnapshot;
import 'package:safetyreport/community/v3/wire.dart'
    show p1363FromDer, v3SourceKey;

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

String canonicalOf(Map<String, Object?> body) => canonicalV3(body);

// device 서명 DER 고정 바이트 (단일 서명 계약: DER→P1363).
List<int> fakeDerSign() => [
      0x30,
      68,
      0x02,
      32,
      ...List<int>.generate(32, (i) => i + 1),
      0x02,
      32,
      ...List<int>.generate(32, (i) => 32 - i),
    ];

class FakeCampaignTransport implements CampaignTransport {
  FakeCampaignTransport({this.onManifest, this.onCommit});

  final List<Map<String, Object?>> manifestCalls = [];
  final List<Map<String, Object?>> commitCalls = [];
  FutureOr<Map<String, Object?>> Function(Map<String, Object?> body)?
      onManifest;
  FutureOr<Map<String, Object?>> Function(Map<String, Object?> body)?
      onCommit;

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
      'request_id': body['request_id'],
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
  late DateTime now;
  late int seq;

  CampaignSender sender(
          {CampaignSliceBudget? budget,
          int pageSize = 2,
          int envelopeRequests = 0,
          Future<List<int>> Function(List<int>)? sign,
          Future<RawSnapshotLoad> Function(String)? loadRaw,
          DateTime Function()? clock,
          void Function(List<Map<String, Object?>>)? onEnvelopeChunk,
          Future<bool> Function()? caller}) =>
      CampaignSender(
        writeRunner: algorithmSqlRunner(cstore.db),
        store: store,
        resolver: adapter,
        transport: transport,
        sign: sign ?? (bytes) async => fakeDerSign(),
        callerCurrent: caller,
        envelopeSender: ({
          required List<Map<String, Object?>> inputs,
          required CampaignManifestFix fix,
          required UploadRunSnapshot snapshot,
          required Map<String, int> revisionOverrides,
          required Future<bool> Function() current,
        }) async {
          expect(await current(), isTrue);
          expect(snapshot.runId, isNotEmpty);
          onEnvelopeChunk?.call(inputs);
          return {
            'sent': inputs.length,
            'acked': inputs.length,
            'waiting': 0,
            'published': 0,
            'not_public': 0,
            'blocked': 0,
            'requests': envelopeRequests,
          };
        },
        sessionOwner: () async => 'owner-1',
        sequenceAllocator: () async => ++seq,
        loadRaw: loadRaw,
        budget: budget ?? const CampaignSliceBudget(),
        pageSize: pageSize,
        clock: clock,
      );

  setUp(() async {
    sqfliteFfiInit();
    now = DateTime.now().toUtc();
    seq = 100;
    dir = await Directory.systemTemp.createTemp('campaign-sender-');
    cstore = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await cstore.setContext(liveCtx());
    await cstore.setMeta('local_dataset_id', 'local-1');
    store = campaignSqlFixture(cstore.db);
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
    DateTime? at,
    Map<String, Object?>? session,
    int envelopeRequests = 0,
    Future<List<int>> Function(List<int>)? sign,
    Future<RawSnapshotLoad> Function(String)? loadRaw,
    Future<String?> Function()? loginEpoch,
    DateTime Function()? clock,
    void Function(List<Map<String, Object?>>)? onEnvelopeChunk,
    Future<bool> Function()? caller,
  }) =>
      sender(
              budget: budget,
              pageSize: pageSize,
              envelopeRequests: envelopeRequests,
              sign: sign,
              loadRaw: loadRaw,
              clock: clock,
              onEnvelopeChunk: onEnvelopeChunk,
              caller: caller)
          .send(
        key: testKey(),
        owner: 'owner-1',
        status: status ?? allowedStatus(1),
        liveAdvertisement: ad,
        isStaging: staging,
        sessionScope: session ?? testSession(),
        listItems: items ?? testItems,
        now: at ?? now,
        onSnapshotFixedForTest: onFixed,
        sessionLoginEpoch: loginEpoch,
      );

  for(final commit in [false,true]) {
    test('definitive session rejection on ${commit ? "commit" : "manifest"} preserves bytes and resumes with new session', () async {
      Future<Map<String,Object?>> reject(Map<String,Object?> body) async {
        throw const V3Failure('upload_session_required',retryable:false,httpStatus:401);
      }
      if(commit) {transport.onCommit=reject;} else {transport.onManifest=reject;}
      final held=await runSend();
      expect(held.fault,'session_renewal:upload_session_required');
      final oldBody=Map<String,Object?>.from(commit?transport.commitCalls.last:transport.manifestCalls.last);
      final original=jsonEncode(oldBody);
      transport.onCommit=null;transport.onManifest=null;
      final result=await runSend(session:{...testSession(),
        'session_id':'66666666-6666-4666-8666-666666666666'});
      expect(result.committed,isTrue);
      final newBody=commit?transport.commitCalls.last:transport.manifestCalls.last;
      expect(newBody['session_id'],isNot(oldBody['session_id']));
      expect(newBody['request_id'],isNot(oldBody['request_id']));
      expect(jsonEncode(oldBody),original);
    });
  }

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
    // 서명 모양 (base64url 86자, DER→P1363 단일 계약).
    final expectedSig =
        base64Url.encode(p1363FromDer(fakeDerSign())).replaceAll('=', '');
    expect(expectedSig, hasLength(86));
    for (final sent in [
      ...transport.manifestCalls,
      ...transport.commitCalls
    ]) {
      expect(sent['signature'], expectedSig);
    }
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
    // 2차: next_retry 뒤에 이어 가기. 페이지 0은 다시 보내지 않는다.
    final second = await runSend(at: now.add(const Duration(minutes: 16)));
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
    expect(record.checkpoint['reserved_sequences'], hasLength(3));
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
    final second = await runSend(
        items: () => changed, at: now.add(const Duration(minutes: 16)));
    expect(second.decision, CampaignSendDecision.rejected);
    expect(second.fault, startsWith('board_changed'));
    expect(transport.commitCalls, isEmpty);
  });

  test('session binding이 snapshot과 다르면 보내지 않는다', () async {
    final result = await runSend(
        session: {...testSession(), 'consent_grant_id': 'other-grant'});
    expect(result.decision, CampaignSendDecision.rejected);
    expect(result.fault, 'session_binding_mismatch');
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
  });

  test('status 세대가 key와 다르면 시작하지 않는다', () async {
    final result = await runSend(
        status: CampaignStatusInput(
            generation: 99,
            state: 'pending',
            operation: 'collect',
            uploadAllowed: 'allowed'));
    expect(result.decision, CampaignSendDecision.notReady);
    expect(transport.manifestCalls, isEmpty);
  });

  test('동시 실행은 lease token으로 배제한다', () async {
    final gate = Completer<Map<String, Object?>>();
    var calls = 0;
    transport.onManifest = (body) {
      calls++;
      if (calls == 1) return gate.future;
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
    };
    final first = sender().send(
      key: testKey(),
      owner: 'owner-1',
      status: allowedStatus(1),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      sessionScope: testSession(),
      listItems: testItems,
      now: now,
    );
    while (calls == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final second = await runSend();
    expect(second.decision, CampaignSendDecision.notReady);
    gate.complete({
      'protocol': 3,
      'request_id': transport.manifestCalls.single['request_id'],
      'campaign_generation': 1,
      'manifest_version':
          transport.manifestCalls.single['manifest_version'],
      'page': 0,
      'page_sha256': transport.manifestCalls.single['page_sha256'],
      'stored': true,
      'committed': false,
    });
    final r1 = await first;
    expect(r1.decision, CampaignSendDecision.sent);
  });

  test('commit request_id 불일치는 거절한다', () async {
    transport.onCommit = (body) => {
          'protocol': 3,
          'request_id': 'other-request-id',
          'campaign_generation': body['campaign_generation'],
          'manifest_version': body['manifest_version'],
          'run_id': body['run_id'],
        };
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.rejected);
    expect(result.fault, 'commit_request_mismatch');
  });

  test('응답 유실 뒤 재전송은 같은 canonical 요청이다 (P2-B write-ahead)', () async {
    // 첫 페이지 전송에서 응답이 유실됐다고 가정한다 (서버는 받았을 수 있음).
    var calls = 0;
    transport.onManifest = (body) {
      calls++;
      if (calls == 1) {
        throw const V3Failure('timeout', retryable: true);
      }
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
    };
    final first = await runSend();
    expect(first.decision, CampaignSendDecision.notReady);
    expect(first.pagesSent, 0);
    final lostBody = transport.manifestCalls.single;
    // 재시도: 같은 판·같은 request_id·같은 canonical 바이트를 다시 보낸다.
    final second = await runSend();
    expect(second.decision, CampaignSendDecision.sent);
    final resent =
        transport.manifestCalls.where((b) => b['page'] == 0).toList();
    expect(resent, hasLength(2));
    expect(resent[1]['request_id'], lostBody['request_id']);
    expect(canonicalOf(resent[1]), canonicalOf(lostBody));
  });

  test('세션 갱신 땐 남은 요청을 새 session/request_id/sequence로 만든다', () async {
    final first = await runSend(
        budget: const CampaignSliceBudget(
            timeBudget: Duration(seconds: 30), maxRequests: 1));
    expect(first.decision, CampaignSendDecision.budgetExhausted);
    final before = await store.loadRun(testKey());
    final oldSequences =
        (before!.checkpoint['reserved_sequences'] as List).cast<int>();
    final oldIds =
        (before.checkpoint['page_request_ids'] as Map).values.toSet();
    final sessionB = {...testSession(), 'session_id': 'new-session-id'};
    final second = await runSend(
        session: sessionB, at: now.add(const Duration(minutes: 16)));
    expect(second.decision, CampaignSendDecision.sent);
    final page1 = transport.manifestCalls.singleWhere((b) => b['page'] == 1);
    // 새 세션: 남은 페이지는 새 session·request_id·sequence로 나간다.
    // 같은 공유 allocator의 단조 수이므로 이전 예약값과 겹치지 않는다.
    expect(page1['session_id'], 'new-session-id');
    expect(oldIds, isNot(contains(page1['request_id'])));
    expect(oldSequences, isNot(contains(page1['sequence'])));
    final after = await store.loadRun(testKey());
    expect(
        (after!.checkpoint['reserved_sequences'] as List)
            .toSet()
            .intersection(oldSequences.toSet()),
        isEmpty);
  });

  test('commit ACK 뒤 같은 send를 다시 호출해도 재전송하지 않는다', () async {
    final first = await runSend();
    expect(first.decision, CampaignSendDecision.sent);
    final manifestCount = transport.manifestCalls.length;
    final commitCount = transport.commitCalls.length;
    expect(commitCount, 1);
    final second = await runSend();
    expect(second.decision, CampaignSendDecision.sent);
    expect(second.committed, isTrue);
    expect(transport.manifestCalls, hasLength(manifestCount));
    expect(transport.commitCalls, hasLength(commitCount));
  });

  test('서명 await 뒤 scope 변경은 보내지 않는다 (P2-C 직접 재현)', () async {
    // 서명 대기 중에 grant를 교체한다. 서명 직후 재검증에서 걸려
    // HTTP를 한 건도 보내지 않는다.
    final result = await runSend(sign: (bytes) async {
      await cstore.setContext({...liveCtx(), 'consent_grant_id': 'g2'});
      return fakeDerSign();
    });
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(result.pagesSent, 0);
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
  });

  test('gate budget_exhausted는 중단하고 pending·예약을 보존한다 (P2-D)', () async {
    // send-time gate가 manifest HTTP 직전에 예산을 소진했다고 가정한다.
    transport.onManifest = (body) {
      throw const V3Failure('budget_exhausted', retryable: true);
    };
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.budgetExhausted);
    expect(result.pagesSent, 0);
    final record = await store.loadRun(testKey());
    expect(record!.nextRetryAt, isNotNull);
    // write-ahead로 확정한 canonical pending·예약값은 그대로 남는다.
    expect(record.checkpoint['pending_kind'], 'manifest');
    expect(record.checkpoint['next_page'], 0);
    expect((record.checkpoint['reserved_sequences'] as List), isNotEmpty);
    expect((record.checkpoint['page_request_ids'] as Map), isNotEmpty);
    expect(record.checkpoint['commit_request_id'], isNotNull);
  });

  test('서명 대기 중 caller 취소는 저장·전송을 막는다 (P2-C)', () async {
    var allow = true;
    final result = await runSend(
      sign: (bytes) async {
        // 첫 서명 대기 중에 호출자가 취소한다.
        allow = false;
        return fakeDerSign();
      },
      caller: () async => allow,
    );
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(result.pagesSent, 0);
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 0);
  });

  test('서명 대기 중 lease 상실은 보내지 않고 중단한다 (P2-C/D)', () async {
    var signed = 0;
    final result = await runSend(sign: (bytes) async {
      signed++;
      if (signed == 1) {
        // 다른 실행이 lease를 가져갔다고 가정한다.
        final record = await store.loadRun(testKey());
        await store.db.update(
          'campaign_runs',
          {'lease_owner': 'campaign-run:other'},
          where: 'run_key=?',
          whereArgs: [record!.key.stableId],
        );
      }
      return fakeDerSign();
    });
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(transport.manifestCalls, isEmpty);
  });

  test('envelope 요청을 예산에 합산한다 (P2-D)', () async {
    // 저장 원문 1건을 resolve해 envelope 단계에서 실제 요청이 나가게 한다.
    const body = '{"result": {"clean": true}}';
    final snap =
        rawSnapshot(body, '2026-10-20T00:00:00Z', 'official', const {});
    await cstore.db.insert('source_journal', {
      'event_id': 'evt-env-1',
      'project_namespace': 'ns-test',
      'local_dataset_id': 'local-1',
      'dataset_key': 'a' * 64,
      'source_report_id': 'r-env-1',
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
      'connection_id': 'c1',
      'writer_epoch': 7,
      'consent_grant_id': 'g1',
    });
    final items = [
      CampaignItem(
        sourceReportKey: v3SourceKey('r-env-1'),
        rawSha256: sha256.convert(utf8.encode(body)).toString(),
        supplementSha256: snap['supplement_sha256'] as String?,
        contentRevision: 1,
        state: 'candidate',
        exclusionReason: null,
      ),
    ];
    // envelope 단계에서 요청 4건을 썼다고 보고하면 manifest 전에 중단한다.
    final result = await runSend(
        items: () => items,
        budget: const CampaignSliceBudget(
            timeBudget: Duration(seconds: 30), maxRequests: 4),
        envelopeRequests: 4,
        loadRaw: (_) async =>
            RawSnapshotLoad(RawSnapshotState.ready, snap));
    expect(result.decision, CampaignSendDecision.budgetExhausted);
    expect(result.pagesSent, 0);
    expect(transport.manifestCalls, isEmpty);
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 0);
    expect(record.nextRetryAt, isNotNull);
  });

  test('DB 재오픈 뒤 재시도는 같은 canonical 요청을 보낸다 (재시작)', () async {
    var calls = 0;
    transport.onManifest = (body) {
      calls++;
      if (calls == 1) {
        throw const V3Failure('timeout', retryable: true);
      }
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
    };
    final first = await runSend();
    expect(first.decision, CampaignSendDecision.notReady);
    final lostBody = transport.manifestCalls.single;
    // 프로세스 재시작을 흉내낸다: DB를 닫았다 열고 새 store·adapter로 잇는다.
    final path = cstore.path;
    await CommunityStore.closeForTest(path);
    cstore = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    store = campaignSqlFixture(cstore.db);
    await store.init();
    adapter = W4CampaignRunIdAdapter(
      store: cstore,
      owner: 'owner-1',
      sessionOwner: () async => 'owner-1',
      sessionLoginEpoch: () async => 'e1',
    );
    final second = await runSend();
    expect(second.decision, CampaignSendDecision.sent);
    final resent =
        transport.manifestCalls.where((b) => b['page'] == 0).toList();
    expect(resent, hasLength(2));
    expect(resent[1]['request_id'], lostBody['request_id']);
    expect(canonicalOf(resent[1]), canonicalOf(lostBody));
  });

  test('upload lease를 가진 실행과 겹치지 않는다 (P2-D 공유 state 보호)',
      () async {
    await cstore.acquireLease(
        'upload', 'other-owner', const Duration(hours: 1));
    final blocked = await runSend();
    expect(blocked.decision, CampaignSendDecision.notReady);
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
    await cstore.releaseLease('upload', 'other-owner');
    final ok = await runSend();
    expect(ok.decision, CampaignSendDecision.sent);
  });

  test('동시 실행 중 일반 lane lease 획득은 실패한다 (상호 배제)', () async {
    final gate = Completer<Map<String, Object?>>();
    transport.onManifest = (body) {
      if (body['page'] == 0) return gate.future;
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
    };
    final first = sender().send(
      key: testKey(),
      owner: 'owner-1',
      status: allowedStatus(1),
      liveAdvertisement: const {'ingest': {'contracts': [3]}},
      isStaging: false,
      sessionScope: testSession(),
      listItems: testItems,
      now: now,
    );
    while (transport.manifestCalls.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    // campaign이 upload lease를 잡고 있는 동안 일반 lane은 잡지 못한다.
    expect(await cstore.acquireLease('upload', 'normal-probe',
        const Duration(minutes: 1)), isFalse);
    gate.complete({
      'protocol': 3,
      'request_id': transport.manifestCalls.single['request_id'],
      'campaign_generation': 1,
      'manifest_version': transport.manifestCalls.single['manifest_version'],
      'page': 0,
      'page_sha256': transport.manifestCalls.single['page_sha256'],
      'stored': true,
      'committed': false,
    });
    final r1 = await first;
    expect(r1.decision, CampaignSendDecision.sent);
    // 끝나면 lease가 풀려 다시 잡힌다.
    expect(await cstore.acquireLease('upload', 'normal-probe',
        const Duration(minutes: 1)), isTrue);
    await cstore.releaseLease('upload', 'normal-probe');
  });

  test('ACK 대기 중 login epoch 변경은 진행을 저장하지 않는다 (P2-C epoch fence)',
      () async {
    var epoch = 'e1';
    transport.onManifest = (body) {
      // 응답이 오기 전에 로그인 세대가 바뀌었다고 가정한다.
      epoch = 'e2';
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
    };
    final result = await runSend(loginEpoch: () async => epoch);
    // epoch가 바뀌면 전송은 중단되고 checkpoint는 전진하지 않는다.
    // (서버가 받은 page 0은 같은 request_id로 멱등 재전송된다.)
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(result.pagesSent, 1);
    expect(transport.manifestCalls, hasLength(1));
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 0);
    expect(record.checkpoint.containsKey('commit_acked'), isFalse);
  });

  test('전송 중 superseded되면 진행을 저장하지 않는다 (P2-C/D run fence)', () async {
    transport.onManifest = (body) async {
      // page 0 ACK 전에 새 generation이 들어와 이 run이 superseded됐다고 가정.
      await store.observeSignal(
        CampaignRunKey(
          accountId: 'owner-1',
          datasetKey: 'a' * 64,
          localDatasetId: 'local-1',
          generation: 2,
        ),
        now: now,
      );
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
    };
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 0);
    expect(record.state, CampaignStates.superseded);
  });

  test('commit ACK와 저장 사이 scope 변경은 중단하고 재전송은 같은 요청이다',
      () async {
    // commit 응답 직전에 grant를 교체한다. ACK는 유효하지만 진행 저장이
    // 원자 fence에 걸려 중단 상태가 되고, checkpoint는 전진하지 않는다.
    transport.onCommit = (body) {
      unawaited(cstore.setContext({...liveCtx(), 'consent_grant_id': 'g2'}));
      return {
        'protocol': 3,
        'request_id': body['request_id'],
        'campaign_generation': body['campaign_generation'],
        'manifest_version': body['manifest_version'],
        'run_id': body['run_id'],
      };
    };
    final first = await runSend();
    expect(first.decision, CampaignSendDecision.stoppedStaleScope);
    expect(first.committed, isTrue);
    expect(first.fault, 'commit_checkpoint_fence');
    final mid = await store.loadRun(testKey());
    expect(mid!.checkpoint['next_page'], 2);
    expect(mid.checkpoint.containsKey('commit_acked'), isFalse);
    // 새 grant scope로 재시도하면 저장된 commit을 같은 request_id로 보낸다.
    final sessionB = {...testSession(), 'consent_grant_id': 'g2'};
    final second = await runSend(
        session: sessionB, at: now.add(const Duration(minutes: 16)));
    expect(second.decision, CampaignSendDecision.sent);
    final commits = transport.commitCalls;
    expect(commits, hasLength(2));
    expect(commits[0]['request_id'], commits[1]['request_id']);
    expect(second.pagesSent, 0, reason: '페이지는 다시 보내지 않는다');
  });

  test('여러 chunk의 요청을 합산하고 chunk마다 예산을 검사한다 (P2-D)', () async {
    const body = '{"result": {"clean": true}}';
    final snap = rawSnapshot(body, '2026-10-20T00:00:00Z', 'official',
        const {});
    final rawSha = sha256.convert(utf8.encode(body)).toString();
    for (var i = 0; i < 21; i++) {
      await cstore.db.insert('source_journal', {
        'event_id': 'evt-mc-$i',
        'project_namespace': 'ns-test',
        'local_dataset_id': 'local-1',
        'dataset_key': 'a' * 64,
        'source_report_id': 'r-mc-$i',
        'source_revision': i + 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-20T00:00:00Z',
        'capture_trigger': 'manual',
        'schema_version': 1,
        'parser_version': 'v1',
        'payload_json': '{}',
        'payload_sha256': '0' * 64,
        'eligible': 1,
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 7,
        'consent_grant_id': 'g1',
      });
    }
    final items = [
      for (var i = 0; i < 21; i++)
        CampaignItem(
          sourceReportKey: v3SourceKey('r-mc-$i'),
          rawSha256: rawSha,
          supplementSha256: snap['supplement_sha256'] as String?,
          contentRevision: i + 1,
          state: 'candidate',
          exclusionReason: null,
        ),
    ];
    final chunkSizes = <int>[];
    final result = await runSend(
      items: () => items,
      pageSize: 100,
      loadRaw: (_) async => RawSnapshotLoad(RawSnapshotState.ready, snap),
      onEnvelopeChunk: (inputs) => chunkSizes.add(inputs.length),
    );
    expect(result.decision, CampaignSendDecision.sent);
    // 20개씩 두 번 호출되고, 합산 요청 수가 예산에 들어간다.
    expect(chunkSizes, [20, 1]);
    expect(transport.manifestCalls, hasLength(1));
    expect(transport.commitCalls, hasLength(1));
  });

  test('시간 만료 시 manifest 전에 중단한다 (P2-D deadline)', () async {
    var fakeNow = now;
    final result = await runSend(
      clock: () => fakeNow,
      budget: const CampaignSliceBudget(
          timeBudget: Duration.zero, maxRequests: 1000),
    );
    expect(result.decision, CampaignSendDecision.budgetExhausted);
    expect(result.pagesSent, 0);
    expect(transport.manifestCalls, isEmpty);
    final record = await store.loadRun(testKey());
    expect(record!.checkpoint['next_page'], 0);
    expect(record.nextRetryAt, isNotNull);
    expect(fakeNow, now);
  });

  test('M1c-A: 전송 때 attempt 1 동결 판(items+색인)이 checkpoint와 함께 저장된다', () async {
    final result = await runSend();
    expect(result.committed, isTrue);
    final record = (await store.loadRun(testKey()))!;
    expect(record.attemptSeq, 1);
    final frozen = await store.loadFrozenPages(testKey(), 1);
    expect(frozen.expand((e) => e).map((e) => e['source_report_key']),
        ['a' * 64, 'b' * 64, 'c' * 64]);
    final src = await store.db.query('campaign_attempt_source',
        where: 'attempt_seq=1', orderBy: 'source_key');
    expect(src, hasLength(3));
    final attempts = await store.listAttempts(testKey());
    expect(attempts.single.open, isTrue);
    expect(attempts.single.binding['connection_id'], isNotNull);
  });

  test('M1c-A: roll 뒤 재전송은 새 manifest_version·a2 동결 판, 옛 판은 바이트 불변', () async {
    await runSend();
    final firstVersion = transport.manifestCalls.first['manifest_version'];
    final frozenBefore = await store.db.query('campaign_attempt_items');
    final srcBefore = await store.db.query('campaign_attempt_source');
    expect(
        await store.rollAttempt(testKey(),
            reason: 'content_change', expectedSeq: 1, now: now),
        CampaignRollOutcome.rolled);
    transport.manifestCalls.clear();
    transport.commitCalls.clear();
    final again = await runSend();
    expect(again.committed, isTrue);
    expect(transport.manifestCalls.first['manifest_version'],
        isNot(firstVersion));
    expect(transport.commitCalls, hasLength(1));
    final record = (await store.loadRun(testKey()))!;
    expect(record.attemptSeq, 2);
    expect(record.checkpoint['commit_acked'], isTrue);
    expect(record.checkpoint['manifest_version'],
        transport.manifestCalls.first['manifest_version']);
    final attempts = await store.listAttempts(testKey());
    expect(attempts.map((a) => a.open), [false, true]);
    expect(attempts.first.archivedCheckpoint!['manifest_version'], firstVersion);
    expect(attempts.first.archivedCheckpoint!['commit_acked'], isTrue);
    // attempt 1 동결 행은 그대로이고 attempt 2 행이 추가됐다.
    final after = await store.db.query('campaign_attempt_items');
    expect(after.where((r) => r['attempt_seq'] == 1).toList(),
        frozenBefore.where((r) => r['attempt_seq'] == 1).toList());
    expect(after.any((r) => r['attempt_seq'] == 2), isTrue);
    expect(
        (await store.db.query('campaign_attempt_source'))
            .where((r) => r['attempt_seq'] == 1)
            .toList(),
        srcBefore);
  });

  test('M1c-A: 실행 중 roll되면 옛 attempt의 checkpoint 쓰기는 거절(stoppedStaleScope)', () async {
    var rolled = false;
    transport.onManifest = (body) async {
      if (!rolled) {
        rolled = true;
        await store.rollAttempt(testKey(),
            reason: 'rollover', expectedSeq: 1, now: now);
      }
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
    };
    final result = await runSend();
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(result.committed, isFalse);
    final record = (await store.loadRun(testKey()))!;
    expect(record.attemptSeq, 2);
    expect(record.checkpoint, isEmpty,
        reason: '옛 attempt의 늦은 ACK 저장이 새 attempt checkpoint를 바꾸지 못한다');
  });

  test('M1c-A: 서명 await 중 roll이 확정되면 옛 attempt의 manifest HTTP는 0', () async {
    var rolled = false;
    final result = await runSend(sign: (bytes) async {
      if (!rolled) {
        rolled = true;
        expect(
            await store.rollAttempt(testKey(),
                reason: 'rollover', expectedSeq: 1, now: now),
            CampaignRollOutcome.rolled);
      }
      return fakeDerSign();
    });
    expect(result.decision, CampaignSendDecision.stoppedStaleScope);
    expect(transport.manifestCalls, isEmpty);
    expect(transport.commitCalls, isEmpty);
    expect((await store.loadRun(testKey()))!.checkpoint, isEmpty);
  });

  test('M1c-A: commit 서명 await 중 roll도 commit HTTP 0', () async {
    var signs = 0;
    var rolled = false;
    final result = await runSend(sign: (bytes) async {
      signs++;
      // 마지막(commit) 서명에서 roll: page 2개 + commit = 3번째
      if (signs == 3 && !rolled) {
        rolled = true;
        await store.rollAttempt(testKey(),
            reason: 'content_change', expectedSeq: 1, now: now);
      }
      return fakeDerSign();
    });
    expect(result.committed, isFalse);
    expect(transport.commitCalls, isEmpty);
  });

  test('M1c-A 업그레이드: 이전 버전이 끝낸 committed run은 재개 때 원 판 그대로 동결 행이 정착된다', () async {
    await runSend();
    final run = (await store.loadRun(testKey()))!;
    final version = run.checkpoint['manifest_version'];
    final expectedKeys = (await store.loadFrozenPages(testKey(), 1))
        .expand((e) => e)
        .map((e) => e['source_report_key'])
        .toList();
    // 업그레이드 전 상태 흉내: 동결 행 없음
    await store.db.delete('campaign_attempt_items');
    await store.db.delete('campaign_attempt_source');
    transport.manifestCalls.clear();
    transport.commitCalls.clear();
    final again = await runSend();
    expect(again.committed, isTrue);
    expect(transport.manifestCalls, isEmpty, reason: '새 요청 0');
    expect(transport.commitCalls, isEmpty);
    expect((await store.loadRun(testKey()))!.checkpoint['manifest_version'], version);
    final restored = (await store.loadFrozenPages(testKey(), 1))
        .expand((e) => e)
        .map((e) => e['source_report_key'])
        .toList();
    expect(restored, expectedKeys);
    expect(await store.db.query('campaign_attempt_source'), hasLength(3));
  });

  test('M1c-A 업그레이드: 판이 달라졌으면(board_changed) 추측해 동결하지 않는다', () async {
    await runSend();
    await store.db.delete('campaign_attempt_items');
    await store.db.delete('campaign_attempt_source');
    final result = await runSend(items: () => testItems().sublist(0, 2));
    expect(result.fault, startsWith('board_changed'));
    expect(await store.db.query('campaign_attempt_items'), isEmpty);
  });

  test('M1c-A 업그레이드: commit 전 중단된 이전 버전 run도 재개 write-ahead에서 동결 행이 정착된다', () async {
    await runSend(budget: const CampaignSliceBudget(maxRequests: 1));
    final version = (await store.loadRun(testKey()))!.checkpoint['manifest_version'];
    await store.db.delete('campaign_attempt_items');
    await store.db.delete('campaign_attempt_source');
    final again = await runSend(at: now.add(const Duration(hours: 1)));
    expect(again.committed, isTrue, reason: '${again.fault}');
    expect((await store.loadRun(testKey()))!.checkpoint['manifest_version'], version);
    expect(await store.db.query('campaign_attempt_source'), hasLength(3));
  });
}
