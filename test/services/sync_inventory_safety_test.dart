import 'package:flutter/services.dart';
import 'package:safetyreport/community/gate/gate_state.dart'
    show datasetKeyForOfficialId;
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_api_error.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'dart:io';
import 'dart:convert';
import 'package:safetyreport/community/capture/community_capture.dart'
    as capture;
import '../community/upload_control_test.dart' as fixture;
import 'dart:async';
import '../support/kakao_owner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import '../support/capture_judge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_inventory_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = fixture.kNs;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    StandaloneApiService.detailForTest = (_) async =>
        throw const SocketException('synthetic offline');
    final db = await LocalDbService.db;
    await stampOwner(db);
    await db.insert('reports', {
      'ID': '001',
      '신고번호': 'SPP-synthetic',
      'category': 'traffic',
    });
    await db.insert('report_raw', {
      'ID': '001',
      'raw_content': '합성\n원문',
      'raw_type': 'json',
      'saved_at': 1,
    });
    await db.insert('report_override', {
      'ID': '001',
      'column_name': '신고명',
      'value': '',
      'updated_at': 1,
    });
  });
  tearDown(() async {
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  for (final stage in ['total', 'page', 'detail']) {
    for (final status in [401, 403, 429, 503]) {
      test(
        'HTTP display general $stage $status keeps control flow and hides raw errors',
        () async {
          final logs = <String>[];
          final sub = SyncEngine.events.listen((e) => logs.add(e.message));
          addTearDown(sub.cancel);
          final error = OfficialApiException(
            operation: stage == 'detail'
                ? OfficialApiOperation.detail
                : OfficialApiOperation.list,
            httpStatus: status,
            appCode: 'private_token_do_not_display',
          );
          var listCalls = 0;
          var detailCalls = 0;
          StandaloneApiService.listForTest = (_, _) async {
            listCalls++;
            if (stage == 'total' || (stage == 'page' && listCalls > 1)) {
              throw error;
            }
            return {
              'totalCnt': 1,
              'result': [
                {'C_NO': '002'},
              ],
            };
          };
          StandaloneApiService.detailForTest = (_) async {
            detailCalls++;
            throw error;
          };
          final result = await SyncEngine.start(
            sharing: personalOnlyInTest,
            backgroundWorker: true,
          );
          await Future<void>.delayed(Duration.zero);
          expect(result.failed, isTrue);
          final immediateLogin = stage == 'detail' && status == 401;
          expect(result.errors, stage == 'detail' && !immediateLogin ? 1 : 0);
          expect(detailCalls, stage == 'detail' ? 1 : 0);
          final shown = stage == 'total' || immediateLogin
              ? result.errorMessage!
              : logs.firstWhere((l) => l.contains('[오류]'));
          expect(shown, endsWith('($status)'));
          expect(result.httpStatuses, {status});
          expect(logs.join('\n'), isNot(contains('Exception')));
          expect(logs.join('\n'), isNot(contains('OfficialApiException')));
          expect(logs.join('\n'), isNot(contains('private_token')));
        },
      );
    }
  }

  test('HTTP display general timeout has no status or raw address', () async {
    final logs = <String>[];
    final sub = SyncEngine.events.listen((e) => logs.add(e.message));
    addTearDown(sub.cancel);
    StandaloneApiService.listForTest = (_, _) async =>
        throw TimeoutException('https://secret-host/token');
    final result = await SyncEngine.start(
      sharing: personalOnlyInTest,
      backgroundWorker: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(result.failed, isTrue);
    expect(result.errorMessage, isNot(matches(r'\(\d{3}\)$')));
    expect(logs.join('\n'), isNot(contains('secret-host')));
    expect(result.errorMessage, isNot(contains('Exception')));
  });

  for (final rebuild in [false, true]) {
    for (final responses in <List<int>>[
      [401, 0],
      [419, 0],
      [-1, 0],
      [403, 0],
      [403, 403, 403, 0],
      [503, 503, 503, 0],
      [403, 403, 0, 403, 403, 0],
      [403, 503, 403, 403, 0],
      [0, 401, 0],
      [0, 419, 0],
      [0, -1, 0],
      [0, 403, 403, 403, 0],
    ]) {
      test(
        'N7 general auth boundary $responses preserves saves and rebuild records (rebuild=$rebuild)',
        () async {
          const runId = 'n7-auth-run';
          if (rebuild) {
            await store.db.insert('rebuild_jobs', {
              'run_id': runId,
              'required_version': communityRebuildRequiredVersion,
              'local_dataset_id': await store.localDatasetId(),
              'source_account_namespace': 'fixture',
              'state': 'running',
              'updated_at': isoUtc(DateTime.now()),
            });
          }
          final ids = [
            for (var i = 0; i < responses.length; i++)
              'N7-${i.toString().padLeft(4, '0')}',
          ];
          StandaloneApiService.listForTest = (_, _) async => {
            'totalCnt': ids.length,
            'result': [
              for (final id in ids) {'C_NO': id, 'C_TITLE': '합성 신고'},
            ],
          };
          final calls = <String>[];
          final events = <SyncEvent>[];
          final sub = SyncEngine.events.listen(events.add);
          addTearDown(sub.cancel);
          StandaloneApiService.detailForTest = (id) async {
            calls.add(id);
            final i = ids.indexOf(id);
            final status = responses[i];
            if (status == -1) throw const TokenExpiredException();
            if (status != 0) {
              throw OfficialApiException(
                operation: OfficialApiOperation.detail,
                httpStatus: status,
              );
            }
            final detail = <String, dynamic>{
              'C_NO': id,
              'STTEMNT_NO': 'SPP-2609-22515${i.toString().padLeft(2, '0')}',
              'C_TITLE': '합성 신고',
              'C_NOW': 0,
              'C_DATE': '2026-09-01',
              'C_CONTENT': '합성 내용',
            };
            return (result: detail, envelope: {'result': detail});
          };
          var streak = 0;
          int? stopAt;
          for (var i = 0; i < responses.length; i++) {
            final status = responses[i];
            streak = status == 403 ? streak + 1 : 0;
            if ([-1, 401, 419].contains(status) || streak == 3) {
              stopAt = i;
              break;
            }
          }
          final attempted = stopAt == null ? ids.length : stopAt + 1;
          await LocalDbService.setMeta('last_sync', 'before-n7');
          final result = await SyncEngine.start(
            sharing: personalOnlyInTest,
            fullSync: rebuild,
            rebuildRunId: rebuild ? runId : null,
            backgroundWorker: true,
          );
          await Future<void>.delayed(Duration.zero);
          expect(calls, ids.take(attempted).toList());
          expect(result.failed, isTrue);
          expect(result.cancelled, isFalse);
          // D311(2026-11-17): a normal sync that received the whole list keeps the time even
          // when some details failed (they are refetched next sync). A login stop and a rebuild
          // run keep the old rule — the time stays as it was.
          final keepsOldTime = rebuild || stopAt != null;
          final syncTime = await LocalDbService.getMeta('last_sync');
          if (keepsOldTime) {
            expect(syncTime, 'before-n7');
          } else {
            expect(syncTime, isNot('before-n7'));
            expect(DateTime.tryParse(syncTime!), isNotNull);
          }
          final savedCount = responses
              .take(attempted)
              .where((s) => s == 0)
              .length;
          expect(
            result.done,
            stopAt == null ? savedCount : 0,
            reason: '로그인 중단의 기존 TokenExpiredException 결과와 같다',
          );
          expect(
            result.errors,
            stopAt == null ? responses.where((s) => s != 0).length : 0,
          );
          for (var i = 0; i < ids.length; i++) {
            expect(
              await LocalDbService.getReport(ids[i]),
              i < attempted && responses[i] == 0 ? isNotNull : isNull,
            );
          }
          if (stopAt != null) {
            final error = events.lastWhere(
              (e) => e.type == SyncEventType.error,
            );
            expect(error.message, contains('로그인'));
            if (responses[stopAt] != -1) {
              expect(error.message, endsWith('(${responses[stopAt]})'));
            }
            final progress = events.lastWhere(
              (e) => e.type == SyncEventType.progress,
            );
            expect(progress.current, savedCount);
            expect(events.any((e) => e.type == SyncEventType.done), isFalse);
          } else {
            expect(events.any((e) => e.type == SyncEventType.error), isFalse);
          }
          if (rebuild) {
            final rows = await store.db.query(
              'rebuild_items',
              orderBy: 'source_report_id',
            );
            expect(rows, hasLength(ids.length));
            for (var i = 0; i < ids.length; i++) {
              final row = rows.singleWhere(
                (r) => r['source_report_id'] == ids[i],
              );
              final fetched = i < attempted && responses[i] == 0;
              final itemFailed =
                  i < attempted &&
                  responses[i] != 0 &&
                  ![-1, 401, 419].contains(responses[i]);
              expect(
                row['state'],
                fetched
                    ? 'fetched'
                    : itemFailed
                    ? 'failed_retryable'
                    : 'pending',
              );
              if (!fetched) expect(row['attempts'], itemFailed ? 1 : 0);
            }
          }
        },
      );
    }
  }

  for (final scenario in [
    'empty',
    'complete',
    'stop',
    'unfinished',
    'preserve',
  ]) {
    test('full resync rebuild baseline: $scenario', () async {
      const account = 'synthetic-official-id';
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.standaloneUsername, account);
      final namespace = datasetKeyForOfficialId(account);
      final old = await store.localDatasetId();
      // Rotation is a sharing operation. These retained baseline cases model
      // a known same-grant phone; unselected phones do not rotate (D185/D212).
      const owner = '33333333-3333-4333-8333-333333333333';
      const grant = '66666666-6666-4666-8666-666666666666';
      const connection = '55555555-5555-4555-8555-555555555555';
      await prefs.setBool('sharing_selected_v1', true);
      await store.setMeta('db_incarnation', 'full-resync-db');
      await store.setContext({
        'dataset_key': namespace,
        'contributor_fingerprint': normalContributor(owner),
        'consent_grant_id': grant,
        'connection_id': connection,
        'writer_epoch': 7,
      });
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({
          'owner_id': owner,
          'dataset_key': namespace,
          'contributor_fingerprint': normalContributor(owner),
          'grant_id': grant,
          'connection_id': connection,
          'writer_epoch': 7,
          'local_dataset_id': old,
          'db_incarnation': 'full-resync-db',
          'revocation_revision': 0,
        }),
      );
      final sharing = SharingStatusService(
        store: store,
        serverCheck: () async => SharingServerDecision.allowed,
      );
      if (scenario != 'unfinished') {
        await store.db.insert('rebuild_jobs', {
          'run_id': 'previous-completion',
          'required_version': communityRebuildRequiredVersion,
          'local_dataset_id': old,
          'source_account_namespace': namespace,
          'state': RebuildStates.completed,
          'updated_at': isoUtc(DateTime.now()),
        });
      }
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': scenario == 'empty' ? 0 : 1,
        'result': scenario == 'empty'
            ? []
            : [
                {'C_NO': '002'},
              ],
      };
      var calls = 0;
      StandaloneApiService.detailForTest = (_) async {
        calls++;
        // 상세 완료/중지 전에 회전과 기준선이 이미 함께 저장돼 있어야 한다.
        final current = await store.db.query(
          'rebuild_jobs',
          where: 'local_dataset_id=?',
          whereArgs: [await store.localDatasetId()],
        );
        expect(current, scenario == 'unfinished' ? isEmpty : hasLength(1));
        if (scenario == 'stop') {
          SyncEngine.stop();
          throw const OfficialRateLimitedException();
        }
        final detail = <String, dynamic>{
          'C_NO': '002',
          'C_TITLE': '합성 신고',
          'C_NOW': 0,
          'C_DATE': '2026-09-01',
          'C_CONTENT': '합성 내용',
        };
        return (result: detail, envelope: {'result': detail});
      };
      final result = await SyncEngine.start(
        fullSync: true,
        preserveDataset: scenario == 'preserve',
        sharing: sharing,
      );
      expect(result.cancelled, scenario == 'stop');
      if (scenario != 'stop') {
        expect(result.failed, isFalse, reason: result.errorMessage);
      }
      expect(calls, scenario == 'empty' ? 0 : 1);
      final current = await store.localDatasetId();
      expect(current, scenario == 'preserve' ? old : isNot(old));
      await CommunityStore.closeForTest(store.path);
      store = await CommunityStore.open(scopeRoot: '${store.path}.scope', 
        path: store.path,
        factory: databaseFactoryFfi,
      );
      final rebuild = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => namespace,
        gateFresh: () async => false,
        personalDbFacts: () async => (reports: 1, legacyReset: null),
      );
      addTearDown(rebuild.dispose);
      expect(await rebuild.required(), scenario == 'unfinished');
      final rows = await store.db.query(
        'rebuild_jobs',
        where: 'local_dataset_id=?',
        whereArgs: [current],
      );
      if (scenario == 'unfinished') {
        expect(rows, isEmpty);
      } else if (scenario == 'preserve') {
        expect(rows.single['run_id'], 'previous-completion');
      } else {
        expect(rows.single['confirmed_at'], communityRebuildFullResyncBaseline);
      }
    });
  }

  test(
    'headless notification drain fetches without Activity FGS and keeps offline work',
    () async {
      await StandalonePendingQueueStore.append(['SPP-synthetic']);
      var calls = 0;
      var fgsCalls = 0;
      const channel = MethodChannel('com.fentanest.mysafetyreport/permissions');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'startSyncFgs') {
              fgsCalls++;
              throw PlatformException(code: 'NO_ACTIVITY');
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      StandaloneApiService.detailForTest = (_) async {
        calls++;
        throw const SocketException('synthetic offline');
      };
      await StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        backgroundWorker: true,
        validateScope: () async {},
      );
      expect(calls, 1);
      expect(fgsCalls, 0);
      expect(
        StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
        ['SPP-synthetic'],
      );
    },
  );

  for (final (number, years) in [
    ('SPP-2406-0000007', {2024}),
    ('2401-0000007', {2024, 2023}),
    ('SPP-2512-0000007', {2025, 2026}),
    ('SPP-partial', null),
  ]) {
    test(
      'report missing from DB reads only its year list ($number) and keeps last sync',
      () async {
        await StandalonePendingQueueStore.append([number]);
        StandaloneApiService.lastListYears = {-1};
        var listCalls = 0;
        StandaloneApiService.listForTest = (_, _) async {
          listCalls++;
          return {'totalCnt': 0, 'result': []};
        };
        await StandaloneAutoSyncService.drainIfPending(
          sharing: personalOnlyInTest,
          backgroundWorker: true,
          validateScope: () async {},
        );
        expect(listCalls, greaterThan(0));
        expect(StandaloneApiService.lastListYears, years);
        // 연도 한정 확인은 전체 동기화가 아니므로 마지막 동기화 시각을 남기지 않는다.
        expect(
          await LocalDbService.getMeta('last_sync'),
          years == null ? isNotNull : isNull,
        );
        // 그 연도 목록에도 없으면 큐를 유지한다.
        expect(
          StandalonePendingQueueStore.read(
            await SharedPreferences.getInstance(),
          ),
          [number],
        );
      },
    );
  }

  test(
    'headless drain stops before fetch when its account scope changes',
    () async {
      await StandalonePendingQueueStore.append(['SPP-synthetic']);
      var calls = 0;
      StandaloneApiService.detailForTest = (_) async {
        calls++;
        throw StateError('must not fetch');
      };
      await StandaloneAutoSyncService.drainIfPending(
        sharing: personalOnlyInTest,
        backgroundWorker: true,
        validateScope: () async => throw StateError('scope changed'),
      );
      expect(calls, 0);
      expect(
        StandalonePendingQueueStore.read(await SharedPreferences.getInstance()),
        ['SPP-synthetic'],
      );
    },
  );

  test(
    'duplicate source ID across pages fails inventory before any detail request',
    () async {
      var calls = 0;
      StandaloneApiService.listForTest = (start, end) async => {
        'totalCnt': 401,
        'result': end == 1
            ? [
                {'C_NO': 'id-0'},
              ]
            : List.generate(
                end - start + 1,
                (i) => {
                  'C_NO': start == 201 && i == 0
                      ? 'id-0'
                      : 'id-${start + i - 1}',
                },
              ),
      };
      StandaloneApiService.detailForTest = (_) async {
        calls++;
        throw StateError('must not fetch');
      };
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
      );
      expect(result.failed, isTrue);
      expect(result.listComplete, isFalse);
      expect(calls, 0);
      final db = await LocalDbService.db;
      expect(
        await db.rawQuery(
          "SELECT name FROM sqlite_temp_master WHERE name LIKE 'sr_sync_%'",
        ),
        isEmpty,
      );
    },
  );

  test(
    'stopping while an official request waits is a stop, not a rate-limit error',
    () async {
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 2,
        'result': [
          {'C_NO': '101'},
          {'C_NO': '102'},
        ],
      };
      var detailCalls = 0;
      StandaloneApiService.detailForTest = (_) async {
        detailCalls++;
        // 공식 요청 관문은 중지를 요청 제한 예외로 끊는다(SafepeopleApiService._checkStop).
        SyncEngine.stop();
        throw const OfficialRateLimitedException();
      };
      final errors = <SyncEvent>[];
      final sub = SyncEngine.events
          .where((e) => e.type == SyncEventType.error)
          .listen(errors.add);
      addTearDown(sub.cancel);
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(detailCalls, 1, reason: '중지 뒤 다음 신고를 읽지 않는다');
      expect(errors, isEmpty, reason: '중지를 요청 제한 오류로 알리지 않는다');
      expect(result.cancelled, isTrue);
      expect(result.errorMessage ?? '', isNot(contains('요청')));
    },
  );

  test(
    'stop during rebuild preflight remains cancelled and concurrent start is busy',
    () async {
      final entered = Completer<void>();
      final released = Completer<void>();
      SyncEngine.rebuildBlocks = () async {
        entered.complete();
        await released.future;
        return false;
      };
      addTearDown(() {
        SyncEngine.rebuildBlocks = null;
      });
      var calls = 0;
      StandaloneApiService.listForTest = (_, _) async {
        calls++;
        return {'totalCnt': 0, 'result': []};
      };
      final first = SyncEngine.start(sharing: personalOnlyInTest);
      await entered.future;
      expect(
        (await SyncEngine.start(sharing: personalOnlyInTest)).busy,
        isTrue,
      );
      SyncEngine.stop();
      released.complete();
      expect((await first).cancelled, isTrue);
      expect(calls, 0);
    },
  );
  for (final result in [
    null,
    <dynamic>[],
    [
      {'C_NO': '002'},
    ],
    [
      {'C_NO': '002'},
      {'C_NO': '002'},
      {'C_NO': '003'},
    ],
  ]) {
    test(
      'full sync preserves absent report/raw/override for malformed or incomplete HTTP 200: $result',
      () async {
        StandaloneApiService.listForTest = (start, end) async => {
          'totalCnt': 3,
          'result': end == 1
              ? [
                  {'C_NO': '002'},
                ]
              : result,
        };
        await SyncEngine.start(sharing: personalOnlyInTest, fullSync: true);
        final db = await LocalDbService.db;
        expect(
          (await db.query(
            'reports',
            where: 'ID=?',
            whereArgs: ['001'],
          )).single['ID'],
          '001',
        );
        expect((await db.query('report_raw')).single['raw_content'], '합성\n원문');
        expect((await db.query('report_override')).single['value'], '');
      },
    );
  }
  test(
    'offline full sync preserves capture scope, queued data and user edits',
    () async {
      final dataset = await store.localDatasetId();
      await store.setMeta(
        'offline_capture',
        jsonEncode({
          'account': fixture.ctxA['contributor_fingerprint'],
          'dataset_key': fixture.ctxA['dataset_key'],
          'local_dataset_id': dataset,
          'context': null,
          'blocked_reason': 'consent_denied',
        }),
      );
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 0,
        'result': [],
      };
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
      );
      expect(result.failed, false);
      expect(await store.localDatasetId(), dataset);
      final captured = await capture.capture(
        fixture.adapter(),
        scope: await capture.UploadScope.read(
          projectNamespace: fixture.kNs,
          store: store,
        ),
        sourceReportId: 'scope-check',
        trigger: 'realtime',
        store: store,
      );
      await capture.markPersonalSave(captured.eventId, true, store: store);
      final row = (await store.db.query('source_journal')).single;
      expect(
        row['contributor_fingerprint'],
        fixture.ctxA['contributor_fingerprint'],
      );
      expect(row['dataset_key'], fixture.ctxA['dataset_key']);
      expect(row['blocked_reason'], 'consent_denied');
      final db = await LocalDbService.db;
      expect((await db.query('report_raw')).single['raw_content'], '합성\n원문');
      expect((await db.query('report_override')).single['value'], '');
    },
  );
  test(
    'rebuild saves a real detail under admission and finishes without cloud delivery',
    () async {
      await store.db.insert('rebuild_jobs', {
        'run_id': 'fixture-run',
        'required_version': communityRebuildRequiredVersion,
        'local_dataset_id': await store.localDatasetId(),
        'source_account_namespace': 'fixture',
        'state': 'running',
        'updated_at': isoUtc(DateTime.now()),
      });
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': '002', 'C_TITLE': '합성 신고'},
        ],
      };
      StandaloneApiService.detailForTest = (_) async {
        final result = <String, dynamic>{
          'C_NO': '002',
          'C_TITLE': '합성 신고',
          'C_NOW': 0,
          'C_DATE': '2026-09-01',
          'C_CONTENT': '합성 내용',
        };
        return (result: result, envelope: {'result': result});
      };
      CommunityUploadHooks.uploadBeforeSync = () =>
          throw StateError('must not deliver');
      addTearDown(() => CommunityUploadHooks.uploadBeforeSync = null);
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
        rebuildRunId: 'fixture-run',
      );
      expect(result.failed, isFalse, reason: result.errorMessage);
      expect(result.done, 1);
      expect(
        (await store.db.query('rebuild_items')).single['state'],
        'fetched',
      );
      expect((await store.db.query('rebuild_jobs')).single['list_complete'], 1);
      expect(await LocalDbService.getReport('002'), isNotNull);
      expect(
        (await (await LocalDbService.db).query(
          'report_override',
        )).single['value'],
        '',
      );
    },
  );

  test(
    'late detail response after cancellation cannot publish a report',
    () async {
      await store.db.insert('rebuild_jobs', {
        'run_id': 'cancel-run',
        'required_version': communityRebuildRequiredVersion,
        'local_dataset_id': await store.localDatasetId(),
        'source_account_namespace': 'fixture',
        'state': 'running',
        'updated_at': isoUtc(DateTime.now()),
      });
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': '002'},
        ],
      };
      final entered = Completer<void>();
      final response =
          Completer<
            ({Map<String, dynamic> result, Map<String, dynamic> envelope})
          >();
      StandaloneApiService.detailForTest = (_) {
        entered.complete();
        return response.future;
      };
      final run = SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
        rebuildRunId: 'cancel-run',
      );
      await entered.future;
      SyncEngine.stop();
      response.complete((
        result: {
          'C_NO': '002',
          'C_NOW': 0,
          'C_CONTENT': 'late synthetic response',
        },
        envelope: {
          'result': {
            'C_NO': '002',
            'C_NOW': 0,
            'C_CONTENT': 'late synthetic response',
          },
        },
      ));
      final result = await run;
      expect(result.failed || result.cancelled, isTrue);
      expect(await LocalDbService.getReport('002'), isNull);
      expect(await store.db.query('source_journal'), isEmpty);
      expect(
        (await store.db.query('rebuild_items')).single['state'],
        'pending',
      );
    },
  );

  test('matching total does not authorize absence deletion', () async {
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': '002'},
      ],
    };
    await SyncEngine.start(sharing: personalOnlyInTest, fullSync: true);
    expect(
      (await (await LocalDbService.db).query('reports')).single['ID'],
      '001',
    );
  });
  test(
    'HTTP 200 missing total never becomes a successful empty inventory',
    () async {
      StandaloneApiService.listForTest = (_, _) async => {'result': null};
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
      );
      expect(result.failed, isTrue);
    },
  );
}
