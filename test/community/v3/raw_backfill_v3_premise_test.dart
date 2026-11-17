// RAW-BACKFILL-V3-FIX 0단계(2026-11-17): 안 A의 전제 확인. 원문 다시 올리기가 넣은 신고를
// 실제 v3 실행부(V3AppRuntime.upload, 서버 대역)가 스스로 올리고 v3 상태에 head·ack를 남기는가.
import 'dart:async';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:community_attestation/community_attestation.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;
import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import '../../support/capture_judge.dart';
import '../optlink_sharing_fake.dart';
import '../raw_backfill_review_test.dart' as rb;
import '../uploader_test.dart' as legacy;
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/community_store.dart' show newUuidV4;

class _Auth extends StubAuthService {
  @override
  Future<({String owner, String loginEpoch})?> workLogIdentity() async =>
      (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope');
  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      const ExternalAuthSession(
        ownerId: NormalSourceFixture.owner,
        loginInstance: 'original-login-instance',
        usable: true,
      );
}

class _CloudAdmissions extends CloudAvailability {
  _CloudAdmissions(super.store, super.url, {super.now});
  final modes = <(String, CloudWriteRequirement)>[];
  @override
  Future<CloudPass> admit(
    http.BaseRequest request, {
    CloudWriteRequirement requirement = CloudWriteRequirement.legacy,
  }) {
    modes.add((request.url.path, requirement));
    return super.admit(request, requirement: requirement);
  }
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  int started = 0, ended = 0;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    expect(uuid, 'db-1');
    started++;
    try {
      return await AuthExecutionContext.run(port, body);
    } finally {
      ended++;
    }
  }
}

class _RuntimeUploader implements CommunityUploader {
  _RuntimeUploader(this.run);
  final Future<Map<String, int>> Function() run;
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    await run();
    return const UploadRunResult(runId: 'synthetic', result: 'sent');
  }

  @override
  Future<DateTime?> nextDueAt() async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Auth auth;
  late _Units units;
  late V3Http api;
  late http.Client client;
  int actual = 0, sequence = 0, budgetCalls = 0;
  final routes = <String>[];
  String? lock;
  String? expectedCollector;
  Completer<void>? holdRaw;
  late Completer<void> rawStarted;
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    auth = _Auth();
    units = _Units(WritePort());
    actual = sequence = budgetCalls = 0;
    routes.clear();
    lock = null;
    expectedCollector = null;
    holdRaw = null;
    rawStarted = Completer<void>();
    await f.store.setMeta('db_incarnation', 'db-1');
    await f.store.db.execute(AuthCommitFence.schema);
    await f.store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-1',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': NormalSourceFixture.owner,
      'login_instance': 'original-login-instance',
    });
    AuthCommitFenceBindings.businessUnits = units;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            if (lock != null && lock != id) return false;
            lock = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            expect(lock, id);
            lock = null;
            return null;
          }
          throw MissingPluginException();
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, (
          call,
        ) async {
          expect(AuthExecutionContext.current, isNotNull);
          expect(units.port.open, 0);
          if (call.method == 'nextSequence') return ++sequence;
          if (call.method == 'sign') {
            return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
          }
          throw MissingPluginException();
        });
    client = MockClient((request) async {
      actual++;
      expect(
        AuthExecutionContext.current,
        isNotNull,
        reason: 'normal runtime never sends unitless',
      );
      expect(SyncOperationAdmission.ownsCurrentSync, isFalse);
      expect(
        (await f.store.leaseRow('personal_sync'))?['owner'],
        expectedCollector,
      );
      expect(units.port.open, 0, reason: 'HTTP holds no SQL permit');
      final route = request.url.path.split('/functions/v1/').last;
      routes.add(route);
      final body =
          (jsonDecode(
                    utf8.decode(
                      request.headers['content-encoding'] == 'gzip'
                          ? gzip.decode(request.bodyBytes)
                          : request.bodyBytes,
                    ),
                  )
                  as Map)
              .cast<String, Object?>();
      final Map<String, Object?> response;
      if (route == 'community-account/status') {
        response = {'account_upload': ownership.allowedCtl('8')};
      } else if (route == 'community-ingest-v3/ownership-status') {
        response = ownership.page();
      } else {
        response = await f.server.post(
          route,
          body,
          compressed: route == 'community-ingest-v3',
        );
      }
      if (route == 'community-ingest-v3' && holdRaw != null) {
        if (!rawStarted.isCompleted) rawStarted.complete();
        await holdRaw!.future;
      }
      return http.Response(jsonEncode(response), 200);
    });
    api = V3Http(
      origin: 'https://example.supabase.co',
      publicKey: 'synthetic',
      client: client,
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
      sendGate: () async {
        budgetCalls++;
        return true;
      },
    );
  });
  tearDown(() async {
    final oldCloud = CloudAvailability.shared;
    CloudAvailability.shared = null;
    oldCloud?.dispose();
    expect(units.port.open, 0);
    expect(lock, isNull);
    AuthCommitFenceBindings.businessUnits = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, null);
    client.close();
    await f.close();
  });
  V3AppRuntime runtime({
    bool inject = true,
    SyncSqlParticipation? participation,
  }) => V3AppRuntime.forTesting(
    auth: auth,
    identity: (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope'),
    client: client,
    api: api,
    store: f.store,
    sharing: inject ? f.sharing : null,
    participation: participation,
    testUploadSession: () async {
      expect(AuthExecutionContext.current, isNotNull);
      return wire.issued();
    },
  );
  Future<Map<String, int>> upload(V3AppRuntime value) => value.upload(
    f.context,
    '2.7.5',
    'realtime',
    ownsLease: () async =>
        throw StateError('raw external lease writer forbidden'),
    leaseOwner: 'synthetic-lease',
  );

  RawBackfillRuntimeBackend backfill() => RawBackfillRuntimeBackend(
    f.store,
    () => true,
    projectNamespaceOverride: legacy.kNs,
    slice: const Duration(minutes: 5),
    sharing: FakeBackfillSharing(
      active: true,
      mayQuery: true,
      origin: originFor(
        grant: f.context['consent_grant_id'] as String,
        owner: NormalSourceFixture.owner,
        contributor: f.context['contributor_fingerprint'] as String?,
        dataset: f.context['dataset_key'] as String,
        local: NormalSourceFixture.local,
      ),
    ),
  );

  /// 원문 다시 올리기의 실제 enqueue 로 v2 사건(옛 보낼 함)을 만든다.
  Future<String> rawBackfillEvent(String id) async {
    await rb.seed(id, f.store);
    final b = backfill();
    expect(await b.scope(), isNotNull);
    return (await b.enqueue(id, 'run-premise'))!;
  }

  List<Map> sentFor(String id) => [
    for (final body in f.server.sent)
      for (final e in body['events'] as List)
        if ((e as Map)['source_report_id'] == id) e,
  ];

  Future<String> identity(String id) async {
    final snap = (await loadStoredRawSnapshot(id)).snapshot!;
    return v3SourceIdentity(
      sourceId: id,
      state: 'ready',
      rawSha256: (snap['raw'] as Map)['sha256'],
      supplementSha256: snap['supplement_sha256'],
    );
  }

  Future<void> report(String label, String id, String event) async {
    final head = await f.state.read('head:$id');
    final headEvent = (head?['event'] as Map?)?['event_id'];
    final ack = headEvent == null ? null : await f.state.read('ack:$headEvent');
    final receipt = headEvent == null
        ? null
        : await f.state.read('receipt:$headEvent');
    final queue = await f.store.db.rawQuery(
      "SELECT delivery, source_state, COUNT(*) n FROM v3_source_queue WHERE source_id=? GROUP BY 1,2",
      [id],
    );
    final links = await f.store.db.rawQuery(
      "SELECT key FROM v3_client_state WHERE key LIKE 'capture_link:%' OR key LIKE 'capture_retry:%' OR key LIKE 'completion_ref:%'",
    );
    // ignore: avoid_print
    print(
      'PREMISE[$label] sent=${sentFor(id).length} head=${head != null} '
      'ack=${ack?['status'] ?? ack?['state']} receipt=${receipt?['state']} '
      'queue=$queue links=${links.map((r) => (r['key'] as String).split(':').first).toList()} '
      'outbox=${(await f.store.db.query('outbox', where: 'event_id=?', whereArgs: [event])).map((r) => r['state']).toList()}',
    );
  }

  test('(b) never stored before: v3 runtime uploads the raw-backfill report and leaves head+ack', () async {
    final event = await rawBackfillEvent('R1');
    final outcome = await upload(runtime());
    await report('b', 'R1', event);
    // ignore: avoid_print
    print('PREMISE[b] outcome=$outcome');
    expect(sentFor('R1'), hasLength(1));
    final head = await f.state.read('head:R1');
    expect(head, isNotNull);
    final id = (head!['event'] as Map)['event_id'];
    expect(await f.state.read('receipt:$id'), isNotNull);
  });

  test('(a) stored by v2 before v3: what v3 does with it', () async {
    final event = await rawBackfillEvent('R1');
    // _applyAck 과 같은 흔적: journal ack + raw_receipt + outbox 삭제.
    await f.store.db.update(
      'source_journal',
      {
        'ack_status': 'stored',
        'receipt_id': legacy.kReceipt,
        'acked_at': '2026-11-01T00:00:00.000Z',
        'projection_status': 'published',
      },
      where: 'event_id=?',
      whereArgs: [event],
    );
    await f.store.setMeta('raw_receipt:$event', 'stored');
    await f.store.db.delete('outbox', where: 'event_id=?', whereArgs: [event]);
    final outcome = await upload(runtime());
    await report('a', 'R1', event);
    // ignore: avoid_print
    print('PREMISE[a] outcome=$outcome');
    final keys = await f.store.db.rawQuery("SELECT key FROM v3_client_state WHERE scope=?", [f.state.scope]);
    // ignore: avoid_print
    print('PREMISE[a] keys=${keys.map((r) => (r['key'] as String).split(':').first).toSet()}');
    expect(sentFor('R1'), hasLength(1), reason: 'v3는 v2 저장 이력과 무관하게 지금 원문을 올린다');
  });

  for (final pre in ['delivered', 'unavailable_exhausted', 'unavailable_exhausted_due']) {
    test('(c) queue already has $pre for the same identity', () async {
      final event = await rawBackfillEvent('R1');
      await f.store.db.insert('v3_source_queue', {
        'scope': f.queue.scope,
        'item_id': newUuidV4(),
        'source_id': 'R1',
        'identity': await identity('R1'),
        'source_state': pre == 'delivered' ? 'ready' : 'unavailable_exhausted',
        'input_json': null,
        'supersedes_id': null,
        'delivery': pre == 'delivered' ? 'delivered' : 'pending',
        'retry_count': 5,
        'next_retry_ms': pre == 'delivered'
            ? null
            : pre == 'unavailable_exhausted_due'
            ? DateTime.now().subtract(const Duration(minutes: 1)).millisecondsSinceEpoch
            : DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
      });
      final outcome = await upload(runtime());
      await report('c-$pre', 'R1', event);
      // ignore: avoid_print
      print('PREMISE[c-$pre] outcome=$outcome');
      // 미래 재시도 시각의 소진 행만 그 시각까지 미룬다(영구 차단이 아니다: _due 가 보낸다).
      expect(sentFor('R1'), hasLength(pre == 'unavailable_exhausted' ? 0 : 1));
    });
  }
}
