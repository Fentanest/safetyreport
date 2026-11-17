// RAW-BACKFILL-V3-FIX 수리 시험(D327, 2026-11-17).
// 원문 다시 올리기의 영수증을 v3가 켜진 설치에서는 v3 상태(normalCompletionReference)와 지금 원문
// 정체성(v3SourceIdentity)으로 판정한다. 실제 v3 실행부(V3AppRuntime.upload, 서버 대역)·실제
// RawBackfill.run·실제 backend 영수증 판정·실제 SQLite. 수리를 빼면(v3 판정 없이 v2 흔적만) 앞의
// 시험들은 queued 그대로라 실패한다.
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
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart' show mobileParserVersion;
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show ConflictAlgorithm;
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


  const run = 'run-fix';

  Future<void> contracts(List<int> list) => f.store.setMeta(
    'ingest_status',
    jsonEncode({
      'consent': {
        'state': 'active',
        'grant_id': f.context['consent_grant_id'],
        'policy_version': 'test',
      },
      'ingest': {'contracts': list, 'raw_policy_version': 'test'},
    }),
  );

  /// 원문 다시 올리기 run 하나를 `uploading` 단계, 항목 `queued`(실제 enqueue 의 v2 event_id)로 만든다.
  Future<String> queuedRun(String id) async {
    await DbOptimize.writeMeta({
      'target': mobileParserVersion,
      'cursor': '',
      'done': true,
      'holds': <String>[],
    });
    RawBackfillRuntimeBackend.generalWorkRunning = () => false;
    RawBackfillRuntimeBackend.optimizeStarter = () {};
    await rb.seed(id, f.store);
    final b = backfill();
    final scope = (await b.scope())!;
    final event = (await b.enqueue(id, run))!;
    await SqliteBackfillItems(f.store, () async {}).reset(run, {
      id: <String, dynamic>{
        'state': 'queued',
        'attempts': 0,
        'eligible': true,
        'was_missing': false,
        'raw_state': 'ready',
        'event_id': event,
      },
    });
    await f.store.setMeta(
      'raw_backfill',
      jsonEncode({
        'contract': 'v2',
        ...scope,
        'run_id': run,
        'run_started_at': 0,
        'state': 'uploading',
        'phase': 'uploading',
        'listing_complete': true,
        'cursor': 1,
        'stats': <String, dynamic>{},
        'holds': <String, dynamic>{},
        'failures': 0,
        'transient_failures': 0,
        'next_attempt_at': 0,
      }),
    );
    return event;
  }

  Future<Map<String, dynamic>> slice() async {
    final out = await RawBackfill(
      load: () async {
        final text = await f.store.meta('raw_backfill');
        return text == null
            ? null
            : (jsonDecode(text) as Map).cast<String, dynamic>();
      },
      save: (m, _) => f.store.setMeta('raw_backfill', jsonEncode(m)),
      backend: backfill(),
      items: SqliteBackfillItems(f.store, () async {}),
    ).run();
    return out!;
  }

  Future<Map<String, int>> counts() =>
      SqliteBackfillItems(f.store, () async {}).stateCounts(run);

  Future<void> legacyScan() async {
    final legacy = LegacyOutbox(
      db: f.store.db,
      scope: LegacyScope(
        owner: NormalSourceFixture.owner,
        dataset: f.context['dataset_key'] as String,
        local: NormalSourceFixture.local,
        fingerprint: f.context['contributor_fingerprint'] as String,
        binding: {
          for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
            k: f.context[k],
        },
      ),
      sqlState: (tx, s) => SqlV3State(tx, s),
      current: (_) async => true,
      load: loadStoredRawSnapshot,
    );
    await legacy.initialize();
    await legacy.scan();
  }

  tearDown(() {
    RawBackfillRuntimeBackend.generalWorkRunning = () => false;
    RawBackfillRuntimeBackend.optimizeStarter = () {};
  });

  test('v3 stores the report: the queued item becomes stored and the run done', () async {
    await queuedRun('R1');
    expect((await slice())['state'], 'uploading');
    expect((await counts())['queued'], 1);
    final outcome = await upload(runtime());
    expect(outcome['acked'], 1);
    final marker = await slice();
    expect(marker['state'], 'done');
    final c = await counts();
    expect(c['stored'], 1);
    expect(c['queued'] ?? 0, 0);
  });

  test('an already stuck install (old v2 event_id queued, outbox sealed by the handoff) is released after update', () async {
    final event = await queuedRun('R1');
    await f.store.setMeta(
      'v3_activation:${NormalSourceFixture.owner}/${f.context['dataset_key']}',
      jsonEncode({'contributor_fingerprint': f.context['contributor_fingerprint']}),
    );
    await legacyScan();
    final disposition = (jsonDecode(
      (await f.store.db.query('legacy_outbox_disposition')).single['value'] as String,
    ) as Map);
    expect(disposition['decision'], 'sealed');
    expect(disposition['reason'], 'raw_evidence_missing');
    for (var i = 0; i < 3; i++) {
      expect((await slice())['state'], 'uploading');
    }
    await upload(runtime());
    expect((await slice())['state'], 'done');
    expect((await counts())['stored'], 1);
    // 옛 v2 흔적은 그대로다: 덮어쓰지 않았다.
    expect(await f.store.meta('raw_receipt:$event'), isNull);
    expect(
      (await f.store.db.query('outbox', where: 'event_id=?', whereArgs: [event])).single['state'],
      'pending',
    );
  });

  test('not stored by v3 yet: stays queued however many slices run (no time/count completion)', () async {
    await queuedRun('R1');
    for (var i = 0; i < 6; i++) {
      final marker = await slice();
      expect(marker['state'], 'uploading', reason: 'slice $i');
      expect((await counts())['queued'], 1);
    }
    expect(f.server.sent, isEmpty);
  });

  test('raw changed after v3 stored the old content: pending, not stored', () async {
    await queuedRun('R1');
    await upload(runtime());
    final envelope = rb.envelopeFor('R1');
    (envelope['result'] as Map)['C_A_CONTENTS'] = '바뀐 원문';
    final raw = prepareRawDetail(envelope);
    await (await LocalDbService.db).insert('report_detail_raw', {
      'ID': 'R1',
      'raw_zlib': compressRawDetail(raw.canonical),
      'raw_sha256': raw.sha256,
      'raw_size': raw.canonical.length,
      'fetched_at': '2026-11-17T00:00:00.000Z',
      'source': 'crawl',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    expect((await slice())['state'], 'uploading');
    expect((await counts())['queued'], 1);
  });

  test('stored by v2 before v3 stays stored without any v3 evidence', () async {
    final event = await queuedRun('R1');
    await f.store.setMeta('raw_receipt:$event', 'stored');
    expect((await slice())['state'], 'done');
    expect((await counts())['stored'], 1);
    expect(f.server.sent, isEmpty);
  });

  test('v3 switched on mid-run ([1,2] -> [2,3]) finishes the run', () async {
    await contracts([1, 2]);
    await queuedRun('R1');
    expect((await slice())['state'], 'uploading');
    await contracts([2, 3]);
    await upload(runtime());
    expect((await slice())['state'], 'done');
  });

  test('advertisement withdrawn and restored: a stored item never flips back', () async {
    await queuedRun('R1');
    await upload(runtime());
    var marker = await slice();
    expect(marker['state'], 'done');
    const stored = 1;
    expect((await counts())['stored'], stored);
    for (final list in [
      [1, 2],
      [2, 3],
      [1, 2],
    ]) {
      await contracts(list);
      marker = await slice();
      expect((await counts())['stored'], stored, reason: 'contracts $list');
    }
    expect(marker['state'], 'done');
  });

  test('v3 rejected the event: the item is held with the server code (same meaning as v2 blocked)', () async {
    final event = await queuedRun('R1');
    await upload(runtime());
    final head = await f.state.read('head:R1');
    final id = (head!['event'] as Map)['event_id'] as String;
    // 서버가 그 사건을 rejected 로 답한 것과 같은 상태: 완료 근거(receipt)를 지우고 tracking 의 ack 를 rejected 로.
    final tracking = (await f.state.read('tracking:$id'))!;
    final ack = (tracking['ack'] as Map).cast<String, Object?>();
    final row = ((ack['results'] as List).single as Map).cast<String, Object?>();
    await f.state.write('tracking:$id', {
      ...tracking,
      'ack': {
        ...ack,
        'results': [
          {...row, 'status': 'rejected', 'error': {'code': 'policy_rejected'}},
        ],
      },
    });
    await f.state.remove('receipt:$id');
    final marker = await slice();
    expect(marker['state'], 'holds');
    final item = (await f.store.db.query('raw_backfill_items', where: 'run_id=?', whereArgs: [run])).single;
    expect(item['state'], 'hold');
    expect(jsonDecode(item['detail_json'] as String)['error'], 'policy_rejected');
    expect(await f.store.meta('raw_receipt:$event'), isNull);
  });
}
