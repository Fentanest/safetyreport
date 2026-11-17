// RAW-BACKFILL-V3-STUCK 재현(2026-11-17): 원인 조사용 시험. 제품 코드를 바꾸지 않는다.
//
// 운영에서 본 것: 2.7.x 설치 몇 곳에서 "원문 다시 올리기"가 `uploading`인 채 `queued` 값이
// 며칠째 그대로이고 서버에 저장 요청이 오지 않는다.
//
// 이 시험이 실제 코드로 보이는 것:
// - 원문 다시 올리기는 v2 사건을 옛 보낼 함(source_journal + outbox)에 넣는다(enqueue).
// - 서버가 계약 3을 알리면 업로더는 v3 실행부만 돌고 옛 보낼 함을 보내지 않는다.
// - 옛 보낼 함 → v3 넘김 장치는 이 사건(client_observation 이 든 원문)을 `sealed`/
//   `raw_evidence_missing` 으로 닫고 outbox 행은 그대로 둔다.
// - 원문 다시 올리기의 영수증 판정은 v2 흔적(raw_receipt 메타·ack_status·outbox 상태)만 읽으므로
//   몇 번을 돌려도 `pending` → 항목은 `queued`, run 은 `uploading` 그대로다.
// - 대조: 같은 상태에서 서버가 계약 2만 알리면(v3 미활성) 업로더가 v2로 보내고 항목이 `stored`,
//   run 이 `done` 이 된다.
//
// 대역은 서버 응답(HTTP)과 v3 실행부의 결과(업로드 0건)뿐이다. SQLite·업로더 분기·넘김 장치·
// 원문 다시 올리기 run/영수증 판정은 실제 코드다.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show mobileParserVersion;
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'optlink_sharing_fake.dart';
import 'raw_backfill_review_test.dart' show seed;
import 'sharing_fixture.dart';
import 'uploader_test.dart' as u;

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic-token');
}

const _owner = 'owner-1';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dbDir;
  late CommunityStore store;
  late Map<String, Object?> ctx;
  late String localId;
  final v2Requests = <Map<String, dynamic>>[];
  final advertisements = <Map<String, Object?>?>[];
  var v3RuntimeCalls = 0;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_raw_v3_stuck_');
    await databaseFactory.setDatabasesPath(dbDir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (dbDir.existsSync()) dbDir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 'synthetic-token',
        'refresh_token': 'synthetic-refresh',
        'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        'user_id': _owner,
        'display_name': 'synthetic',
        'has_email': false,
        'connected_at': null,
        'state': 'active',
      }),
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (_) async => null);
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await u.openStore();
    ctx = (await store.activeContext())!;
    localId = await store.localDatasetId();
    v2Requests.clear();
    advertisements.clear();
    v3RuntimeCalls = 0;
    RawBackfillRuntimeBackend.satisfactionForTest = null;
    RawBackfillRuntimeBackend.totalCountForTest = null;
    RawBackfillRuntimeBackend.generalWorkRunning = () => false;
    RawBackfillRuntimeBackend.optimizeStarter = () {};
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      expect(advertisements, isNotEmpty, reason: 'unexpected capability fetch');
      return advertisements.removeAt(0);
    };
    // v3 실행부의 결과만 대역: 이 실행에서 올린 것 0건(4명의 "v3 세션 0건"과 같은 바깥 모양).
    CommunityUploader.v3RuntimeUploadForTest = (_, _, _, _, _) async {
      v3RuntimeCalls++;
      return {
        'sent': 0,
        'acked': 0,
        'blocked': 0,
        'waiting': 0,
        'published': 0,
        'not_public': 0,
      };
    };
  });
  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = null;
    CommunityUploader.v3RuntimeUploadForTest = null;
    RawBackfillRuntimeBackend.satisfactionForTest = null;
    RawBackfillRuntimeBackend.totalCountForTest = null;
    RawBackfillRuntimeBackend.generalWorkRunning = () => false;
    RawBackfillRuntimeBackend.optimizeStarter = () {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, null);
    await u.closeStore(store);
  });

  Future<void> advertise(List<int> contracts) async {
    await store.setMeta(
      'ingest_status',
      jsonEncode({
        'consent': {
          'state': 'active',
          'grant_id': ctx['consent_grant_id'],
          'policy_version': ctx['policy_version'],
        },
        'ingest': {
          'contracts': contracts,
          'raw_policy_version': ctx['policy_version'],
        },
      }),
    );
  }

  FakeBackfillSharing sharing() => FakeBackfillSharing(
    active: true,
    mayQuery: true,
    origin: originFor(
      grant: ctx['consent_grant_id'] as String,
      owner: _owner,
      contributor: ctx['contributor_fingerprint'] as String?,
      dataset: ctx['dataset_key'] as String,
      local: localId,
    ),
  );

  RawBackfillRuntimeBackend backend() => RawBackfillRuntimeBackend(
    store,
    () => true,
    projectNamespaceOverride: u.kNs,
    slice: const Duration(minutes: 5),
    sharing: sharing(),
  );

  CommunityUploader uploader() => CommunityUploader(
    sharing: AllowedSharing(),
    gate: _Gate(),
    tokens: _Tokens(),
    appMode: () async => AppMode.standalone,
    supabaseUrl: 'https://example.supabase.co',
    publishableKey: 'synthetic-public-key',
    clientVersion: '2.7.5',
    openStore: () async => store,
    random: Random(8),
    sleep: (_) async {},
    httpClient: MockClient((request) async {
      final bytes = request.headers['content-encoding'] == 'gzip'
          ? gzip.decode(request.bodyBytes)
          : request.bodyBytes;
      final body = (jsonDecode(utf8.decode(bytes)) as Map)
          .cast<String, dynamic>();
      v2Requests.add(body);
      return http.Response(
        jsonEncode({
          'protocol': body['protocol'],
          'request_id': 'synthetic-request-${v2Requests.length}',
          'results': [
            for (final event in body['events'] as List)
              {
                'event_id': event['event_id'],
                'status': 'stored',
                'durable': true,
                'receipt_id': u.kReceipt,
                'projection_status': 'published',
              },
          ],
        }),
        200,
      );
    }),
  );

  /// 원문 다시 올리기 run 하나를 `uploading` 단계로 만든다: 실제 backend.enqueue 로 v2 사건을
  /// 옛 보낼 함에 넣고, 항목 표에 `queued` 로 적는다(운영의 묶인 run 과 같은 모양).
  Future<({String run, String event})> queuedRun(String id) async {
    await seed(id, store);
    final b = backend();
    final scope = (await b.scope())!;
    const run = 'run-stuck';
    final event = (await b.enqueue(id, run))!;
    final repo = SqliteBackfillItems(store, () async {});
    await repo.reset(run, {
      id: <String, dynamic>{
        'state': 'queued',
        'attempts': 0,
        'eligible': true,
        'was_missing': false,
        'raw_state': 'ready',
        'event_id': event,
      },
    });
    await store.setMeta(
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
    return (run: run, event: event);
  }

  /// 실제 RawBackfill.run 한 조각(실제 backend 의 영수증 판정).
  Future<Map<String, dynamic>> backfillSlice() async {
    final b = backend();
    final out = await RawBackfill(
      load: () async {
        final text = await store.meta('raw_backfill');
        return text == null
            ? null
            : (jsonDecode(text) as Map).cast<String, dynamic>();
      },
      save: (m, _) => store.setMeta('raw_backfill', jsonEncode(m)),
      backend: b,
      items: SqliteBackfillItems(store, () async {}),
    ).run();
    return out!;
  }

  /// 실제 넘김 장치(옛 보낼 함 → v3)를 앱 실행부(consumeLegacy)와 같은 scope 로 한 번 훑는다.
  Future<void> legacyScan() async {
    final scope = LegacyScope(
      owner: _owner,
      dataset: ctx['dataset_key'] as String,
      local: localId,
      fingerprint: ctx['contributor_fingerprint'] as String,
      binding: {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: ctx[k],
      },
    );
    final legacy = LegacyOutbox(
      db: store.db,
      scope: scope,
      sqlState: (tx, s) => SqlV3State(tx, s),
      current: (_) async => true,
      load: loadStoredRawSnapshot,
    );
    await legacy.initialize();
    await legacy.scan();
  }

  // DB 최적화가 끝난 기기(원문 다시 올리기가 uploading 단계까지 온 기기의 상태).
  Future<void> optimized() => DbOptimize.writeMeta({
    'target': mobileParserVersion,
    'cursor': '',
    'done': true,
    'holds': <String>[],
  });

  Future<Map<String, int>> counts(String run) =>
      SqliteBackfillItems(store, () async {}).stateCounts(run);

  test(
    'v3 advertised: a raw-backfill event stays queued forever — no v2 send, legacy handoff seals it, receipt stays pending',
    () async {
      await optimized();
      await advertise([2, 3]);
      final q = await queuedRun('R1');
      final outboxBefore = await store.db.query(
        'outbox',
        where: 'event_id=?',
        whereArgs: [q.event],
      );
      expect(outboxBefore, hasLength(1));
      expect(outboxBefore.single['state'], 'pending');
      final rawJson =
          (await store.db.query(
                'source_journal',
                columns: ['raw_event_json'],
                where: 'event_id=?',
                whereArgs: [q.event],
              )).single['raw_event_json']
              as String;
      expect(
        (jsonDecode(rawJson) as Map).containsKey('client_observation'),
        isTrue,
        reason: '원문 다시 올리기 사건은 v2 관측(client_observation)을 싣는다',
      );

      for (var round = 0; round < 5; round++) {
        advertisements.add({
          'ingest': {
            'contracts': [2, 3],
          },
        });
        final result = await uploader().requestCommunityUpload('raw_backfill');
        expect(result.counts['sent'], 0, reason: 'round $round');
        await legacyScan();
        final marker = await backfillSlice();
        expect(marker['state'], 'uploading', reason: 'round $round');
        final c = await counts(q.run);
        expect(c['queued'], 1, reason: 'round $round');
        expect(c['stored'] ?? 0, 0, reason: 'round $round');
      }
      expect(v3RuntimeCalls, 5, reason: '업로더는 매번 v3 실행부로 갔다');
      expect(v2Requests, isEmpty, reason: '옛 보낼 함은 한 번도 보내지 않았다');
      expect(
        await store.meta('v3_activation:$_owner/${ctx['dataset_key']}'),
        isNotNull,
      );
      // 넘김 장치의 판정: 넘기지 않고 닫았다. outbox 행은 그대로.
      final disposition = await store.db.query('legacy_outbox_disposition');
      expect(disposition, hasLength(1));
      final value =
          (jsonDecode(disposition.single['value'] as String) as Map)
              .cast<String, Object?>();
      expect(value['decision'], 'sealed');
      expect(value['reason'], 'raw_evidence_missing');
      final outboxAfter = await store.db.query(
        'outbox',
        where: 'event_id=?',
        whereArgs: [q.event],
      );
      expect(outboxAfter.single['state'], 'pending');
      expect(await store.meta('raw_receipt:${q.event}'), isNull);
      final journal = await store.db.query(
        'source_journal',
        columns: ['ack_status'],
        where: 'event_id=?',
        whereArgs: [q.event],
      );
      expect(journal.single['ack_status'], isNull);
    },
  );

  test(
    'control: v3 not advertised ([2]) — the same queued run gets a v2 receipt and finishes',
    () async {
      await optimized();
      await advertise([1, 2]);
      final q = await queuedRun('R1');
      advertisements.add({
        'ingest': {
          'contracts': [1, 2],
        },
      });
      final result = await uploader().requestCommunityUpload('raw_backfill');
      expect(v3RuntimeCalls, 0);
      expect(v2Requests, hasLength(1), reason: '${result.result}/${result.errorCode}');
      expect(await store.meta('raw_receipt:${q.event}'), 'stored');
      final marker = await backfillSlice();
      expect(marker['state'], 'done');
      final c = await counts(q.run);
      expect(c['stored'], 1);
      expect(c['queued'] ?? 0, 0);
    },
  );
}
