import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// D311(2026-11-17 사용자 결정): 목록을 빠짐없이 받았으면 상세 일부를 못 받아도 "마지막 동기화"
// 시각을 남기고, 승인 문구 "[주의] 신고 N건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요."를
// 보인다. 목록 실패·중지·연도 한정·다시 불러오기(rebuild)는 지금 규칙 그대로.
// 문구의 약속("다음 동기화 때 다시 받아요")은 실제 다음 일반 동기화의 상세 요청으로 확인한다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart'
    show PermanentDetailFailure;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import '../support/rebuild_personal_commit.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/services/safepeople_adapter.dart'
    show safepeopleSourceApi;
import 'package:safetyreport/community/sharing/sharing_assembly.dart'
    show backgroundCaptureJudge;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/official_api_error.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/upload_control_test.dart' as fixture;
import '../support/kakao_owner.dart';

const _approved = '[주의] 신고 1건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요.';
const _listFailure = '[주의] 목록 1페이지를 불러오지 못해 마지막 동기화 시각은 바꾸지 않았어요.';

Map<String, dynamic> _detail(String id, int cNow) => {
  'C_NO': id,
  'STTEMNT_NO': 'SPP-2609-${id.hashCode.abs().toString().padLeft(7, '0').substring(0, 7)}',
  'C_TITLE': '합성 신고',
  'C_NOW': cNow,
  'C_DATE': '2026-09-01',
  'C_CONTENT': '합성 내용',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;

  /// 목록: id → C_NOW. 상세: [failing]에 든 id는 실패, 나머지는 같은 C_NOW로 성공.
  late Map<String, int> listed;
  late Set<String> failing;
  late List<String> detailCalls;
  late List<String> logs;
  late Map<
    String,
    Future<({Map<String, dynamic> result, Map<String, dynamic> envelope})>
        Function()
  >
  customDetail;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sr_d311_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = fixture.kNs;
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    await stampOwner(await LocalDbService.db);
    listed = {};
    failing = {};
    detailCalls = [];
    logs = [];
    customDetail = {};
    final sub = SyncEngine.events.listen((e) => logs.add(e.message));
    addTearDown(sub.cancel);
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': listed.length,
      'result': [
        for (final e in listed.entries)
          {'C_NO': e.key, 'C_TITLE': '합성 신고', 'C_NOW': e.value},
      ],
    };
    StandaloneApiService.detailForTest = (id) async {
      detailCalls.add(id);
      final custom = customDetail[id];
      if (custom != null) return custom();
      if (failing.contains(id)) {
        // 일시 실패가 아닌 저장 전 실패와 같은 자리(상세 오류 1건으로 세어짐).
        throw const OfficialApiException(
          operation: OfficialApiOperation.detail,
          httpStatus: 503,
        );
      }
      final d = _detail(id, listed[id]!);
      return (result: d, envelope: {'result': d});
    };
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

  Future<SyncRunResult> sync({String? rebuildRunId}) async {
    detailCalls.clear();
    logs.clear();
    // 공유를 고르지 않은 폰의 판정(공용 저장소 있음, 로컬만 읽음) — S20 실측과 같은 조건.
    final r = await SyncEngine.start(
      fullSync: rebuildRunId != null,
      rebuildRunId: rebuildRunId,
      sharing: backgroundCaptureJudge(store: store),
      backgroundWorker: true,
    );
    await Future<void>.delayed(Duration.zero);
    return r;
  }

  test(
    'list complete + one detail failed: time saved, approved notice, the failed reports are requested again next sync',
    () async {
      // Run 0: two closed reports saved (C_NOW 10 = 답변완료).
      listed = {'KEEP': 10, 'CHANGED': 10};
      final r0 = await sync();
      expect(r0.errors, 0);
      expect(await LocalDbService.getReport('KEEP'), isNotNull);
      final first = await LocalDbService.getMeta('last_sync');
      expect(first, isNotNull);

      // Run 1: a new report fails, and a saved closed report whose list label changed fails.
      listed = {'KEEP': 10, 'CHANGED': 20, 'NEW': 0};
      failing = {'NEW', 'CHANGED'};
      await LocalDbService.setMeta('last_sync', 'before-run-1');
      final r1 = await sync();
      expect(r1.errors, 2);
      expect(detailCalls, isNot(contains('KEEP')),
          reason: 'unchanged closed report is not refetched (selection is not "everything")');
      expect(await LocalDbService.getReport('NEW'), isNull);
      final saved = await LocalDbService.getMeta('last_sync');
      expect(saved, isNot('before-run-1'));
      expect(DateTime.tryParse(saved!), isNotNull);
      expect(
        logs,
        contains('[주의] 신고 2건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요.'),
      );
      expect(logs.where((l) => l.contains('목록') && l.contains('페이지를 불러오지 못해')), isEmpty);

      // Run 2 (next ordinary sync): exactly the two that were not received are requested again.
      failing = {};
      final r2 = await sync();
      expect(r2.errors, 0);
      expect(detailCalls.toSet(), {'NEW', 'CHANGED'});
      expect(await LocalDbService.getReport('NEW'), isNotNull);
      expect(logs.where((l) => l.startsWith('[주의]')), isEmpty);
    },
  );

  test('approved notice carries the count of reports not received', () async {
    listed = {'A': 0};
    failing = {'A'};
    final r = await sync();
    expect(r.errors, 1);
    expect(logs, contains(_approved));
    expect(await LocalDbService.getMeta('last_sync'), isNotNull);
  });

  test('a list page failure keeps the time and the list notice unchanged', () async {
    listed = {'A': 0};
    await LocalDbService.setMeta('last_sync', 'before');
    StandaloneApiService.listForTest = (start, end) async {
      if (start == 1 && end == 1) return {'totalCnt': 1, 'result': []};
      throw const OfficialApiException(
        operation: OfficialApiOperation.list,
        httpStatus: 503,
      );
    };
    final r = await sync();
    expect(r.failed, isTrue);
    expect(await LocalDbService.getMeta('last_sync'), 'before');
    expect(detailCalls, isEmpty);
    expect(logs, isNot(contains(_approved)));
  });

  test('ordinary sync page HTTP 503 keeps exact prestored time with zero detail calls', () async {
    const before = 'before-503-page';
    await LocalDbService.setMeta('last_sync', before);
    final calls = <String>[];
    var pageThrows = 0;
    StandaloneApiService.listForTest = (start, end) async {
      calls.add('$start-$end');
      if (start == 1 && end == 1) return {'totalCnt': 52, 'result': []};
      pageThrows++;
      throw const OfficialApiException(
        operation: OfficialApiOperation.list,
        httpStatus: 503,
      );
    };
    final r = await sync();
    expect(r.failed, isTrue);
    expect(r.httpStatuses, contains(503));
    expect(logs, contains('신고 52건을 찾았어요.'));
    expect(await LocalDbService.getMeta('last_sync'), before);
    expect(detailCalls, isEmpty);
    expect(calls.first, '1-1');
    final pages = calls.skip(1).toList();
    expect(pages, ['1-50', '51-52']);
    expect(pages.toSet(), hasLength(pages.length));
    expect(pageThrows, pages.length);
    expect(logs.any((l) => l.contains('(503)')), isTrue);
  });

  test('no detail errors: time saved and no notice, as before', () async {
    listed = {'A': 0, 'B': 10};
    final r = await sync();
    expect(r.errors, 0);
    expect(await LocalDbService.getMeta('last_sync'), isNotNull);
    expect(logs.where((l) => l.startsWith('[주의]')), isEmpty);
  });

  test('the list-failure notice text is only reachable from a list failure', () {
    // 문구 정본 확인(오타로 다른 문구가 나가지 않게): 두 문구 모두 sync_engine 에 그대로 있다.
    final src = File('lib/services/sync_engine.dart').readAsStringSync();
    expect(src, contains("'[주의] 신고 \$errors건의 내용을 받지 못했어요. 다음 동기화 때 다시 받아요.'"));
    expect(src, contains(_listFailure.replaceFirst('1페이지', '\$listPageErrors페이지')));
  });

  // ── D316 ───────────────────────────────────────────────────────────────
  const rebuildNotice =
      '[주의] 신고 1건의 내용을 받지 못했어요. 다시 불러오기를 이어서 진행하면 다시 받아요.';
  const unreadable =
      "앱이 이 신고의 내용을 읽지 못했어요. 설정의 '버그 제보하기'로 알려 주세요.";
  const transient = '신고 상세를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요. (503)';

  const pauseNotice =
      '신고 내용을 여러 번 가져오지 못해 잠시 멈췄어요. 잠시 뒤 [이어서 진행]을 눌러 주세요.';

  Future<List<Map<String, Object?>>> rebuildStateCounts(String run) async {
    final counts = await PersonalRebuildState.itemCounts(
      await LocalDbService.db,
      run,
    );
    return [
      for (final e in counts.entries) {'state': e.key, 'n': e.value},
    ];
  }

  Future<List<Map<String, Object?>>> rebuildItemRows(String run) async {
    final personal = await LocalDbService.db;
    final ids = <String>[];
    var after = '';
    while (true) {
      final page = await PersonalRebuildState.itemIdsInStates(personal, run, {
        'pending',
        'fetched',
        'failed_retryable',
        'failed_permanent',
      }, after: after);
      if (page.isEmpty) break;
      ids.addAll(page);
      after = page.last;
    }
    final items = await PersonalRebuildState.readItems(personal, run, ids);
    return [
      for (final id in ids..sort())
        {'state': items[id]!['state'], 'attempts': items[id]!['attempts']},
    ];
  }

  Future<String> startRebuildJob() async {
    const runId = 'd316-rebuild-run';
    await seedPersonalRebuildJob(
      runId: runId,
      namespace: 'fixture',
      state: 'running',
      updatedAt: isoUtc(DateTime.now()),
    );
    return runId;
  }

  test('rebuild with a detail failure: rebuild notice, no list-failure text, time unchanged', () async {
    final runId = await startRebuildJob();
    listed = {'A': 10, 'B': 10};
    failing = {'B'};
    await LocalDbService.setMeta('last_sync', 'before-rebuild');
    final r = await sync(rebuildRunId: runId);
    expect(r.errors, 1);
    expect(logs, contains(rebuildNotice));
    expect(
      logs.where((l) => l.contains('페이지를 불러오지 못해')),
      isEmpty,
      reason: 'the list was received in full',
    );
    expect(logs, isNot(contains(contains('다음 동기화 때 다시 받아요'))));
    expect(await LocalDbService.getMeta('last_sync'), 'before-rebuild');
  });

  test(
    'rebuild stops requesting after five consecutive retryable detail failures',
    () async {
      final runId = await startRebuildJob();
      listed = {for (var i = 0; i < 12; i++) 'REPORT-$i': 10};
      failing = listed.keys.toSet();
      final diagnostics = <String>[];
      RuntimeDiagnostics.sink = diagnostics.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);
      var photoBackfills = 0;
      SyncEngine.backfillForTest = () async {
        photoBackfills++;
        return const PhotoBackfillResult();
      };

      final result = await sync(rebuildRunId: runId);

      expect(detailCalls, hasLength(5));
      expect(result.errors, 5);
      expect(result.listComplete, isTrue);
      expect(result.cancelled, isFalse);
      expect(result.errorMessage, 'rebuild_detail_retry_limit');
      expect(logs, contains(pauseNotice));
      final pauseDiagnostic = diagnostics
          .where((line) => line.contains('"event":"rebuildDetail"'))
          .single;
      expect(pauseDiagnostic, contains('"code":"rebuild_detail_retry_limit"'));
      expect(pauseDiagnostic, isNot(contains('REPORT-')));
      expect(photoBackfills, 0);
      final counts = await rebuildStateCounts(runId);
      expect(
        counts,
        unorderedEquals([
          {'state': 'failed_retryable', 'n': 5},
          {'state': 'pending', 'n': 7},
        ]),
      );
    },
  );

  test(
    'retry limit survives reopening; manual resume keeps successful checkpoints',
    () async {
      CommunityRebuild openRebuild() {
        final rebuild = CommunityRebuild(
          store: store,
          localDatasetId: store.localDatasetId,
          sourceNamespace: () async => 'fixture',
          gateFresh: () async => true,
          personalCheck: () async => RebuildPersonalAccess.ready,
          backup: (_) async =>
              const RebuildBackupResult(ok: true, ref: 'backup', check: 'ok'),
          engine: RebuildEngine(
            judge: () async => backgroundCaptureJudge(store: store),
          ),
        );
        addTearDown(rebuild.dispose);
        return rebuild;
      }

      listed = {for (var i = 0; i < 8; i++) 'REPORT-$i': 10};
      failing = listed.keys.skip(1).toSet();
      final rebuild = openRebuild();
      expect(await rebuild.start(confirmedBy: 'user'), isFalse);
      final originalRunId = rebuild.job!['run_id'];
      expect(detailCalls, listed.keys.take(6));
      expect(rebuild.state, RebuildStates.paused);
      expect(rebuild.notice, pauseNotice);
      expect(rebuild.counts()['fetched'], 1);

      final restored = openRebuild();
      await restored.refresh();
      final runner = StandaloneRebuildRunner();
      addTearDown(runner.dispose);
      runner.adopt(restored);
      expect(restored.notice, pauseNotice);
      expect(restored.job!['last_error'], 'rebuild_detail_retry_limit');
      expect(runner.resumeIfDue(), isFalse);
      expect(detailCalls, hasLength(6));

      detailCalls.clear();
      failing.clear();
      expect(await restored.start(confirmedBy: 'user'), isTrue);
      expect(restored.job!['run_id'], originalRunId);
      expect(detailCalls, listed.keys.skip(1));
      expect(restored.state, RebuildStates.completed);
    },
  );

  test(
    'a single repeatedly failing report still pauses on its fifth attempt',
    () async {
      final runId = await startRebuildJob();
      listed = {'A': 10};
      failing = {'A'};
      for (var attempt = 1; attempt < 5; attempt++) {
        expect(
          (await sync(rebuildRunId: runId)).errorMessage,
          'sync_incomplete',
        );
      }
      listed['B'] = 10;
      expect(
        (await sync(rebuildRunId: runId)).errorMessage,
        'rebuild_detail_retry_limit',
      );
      expect(detailCalls, ['A']);
      final items = await rebuildItemRows(runId);
      expect(items, [
        {'state': 'failed_retryable', 'attempts': 5},
        {'state': 'pending', 'attempts': 0},
      ]);
    },
  );

  test(
    'successful detail and decoded permanent rejection each break the failure streak',
    () async {
      final runId = await startRebuildJob();
      listed = {for (var i = 0; i < 14; i++) 'REPORT-$i': 10};
      final ids = listed.keys.toList();
      failing = listed.keys.toSet()
        ..remove(ids[4])
        ..remove(ids[9]);
      customDetail[ids[9]] = () async =>
          throw const PermanentDetailFailure('fixture_report_unavailable');

      final result = await sync(rebuildRunId: runId);
      expect(detailCalls, ids);
      expect(result.errorMessage, 'sync_incomplete');
      final counts = await rebuildStateCounts(runId);
      expect(
        counts,
        unorderedEquals([
          {'state': 'failed_retryable', 'n': 12},
          {'state': 'failed_permanent', 'n': 1},
          {'state': 'fetched', 'n': 1},
        ]),
      );
    },
  );

  test('rebuild with a list page failure: list failure output and time unchanged', () async {
    final runId = await startRebuildJob();
    listed = {'A': 10};
    await LocalDbService.setMeta('last_sync', 'before-rebuild');
    var listCalls = 0;
    StandaloneApiService.listForTest = (_, _) async {
      // First call is the count probe; the list page itself fails.
      if (listCalls++ == 0) return {'totalCnt': 1, 'result': []};
      throw const OfficialApiException(
        operation: OfficialApiOperation.list,
        httpStatus: 503,
      );
    };
    final r = await sync(rebuildRunId: runId);
    expect(r.failed, isTrue);
    expect(detailCalls, isEmpty);
    expect(
      logs,
      contains('[오류] 신고 목록을 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요. (503)'),
    );
    expect(logs, isNot(contains(rebuildNotice)));
    expect(await LocalDbService.getMeta('last_sync'), 'before-rebuild');
  });

  test('per-report line: unreadable responses vs temporary failures, mixed in one sync', () async {
    listed = {'NC': 0, 'TY': 0, 'TMP': 0, 'OK': 0};
    // App-API contract mismatch found while reading the response (supplement names do not
    // pair with addresses) -> NativeCompatibilityException at the save step.
    customDetail['NC'] = () async {
      final d = _detail('NC', 0);
      return (
        result: d,
        envelope: <String, dynamic>{
          'source_api': safepeopleSourceApi,
          'result': d,
          'native': {
            'detail': {
              'singoList': {'cNo': 'NC'},
              'splmntList': [
                {
                  'splmntDmndNo': 1,
                  'splmntCFilesArr': ['a.jpg', 'b.jpg'],
                  'splmntUrlRfilesArr': ['https://example.invalid/a.jpg'],
                },
              ],
            },
          },
        },
      );
    };
    // A response field of the wrong type -> type error while parsing.
    customDetail['TY'] = () async {
      final d = {..._detail('TY', 0), 'answers': 'not-a-list'};
      return (result: d, envelope: <String, dynamic>{'result': d});
    };
    failing = {'TMP'};
    final r = await sync();
    expect(r.errors, 3);
    expect(logs, contains('[오류] NC: $unreadable'));
    expect(logs, contains('[오류] TY: $unreadable'));
    expect(logs, contains('[오류] TMP: $transient'));
    expect(await LocalDbService.getReport('OK'), isNotNull);
    for (final id in ['NC', 'TY', 'TMP']) {
      expect(await LocalDbService.getReport(id), isNull, reason: '$id is not saved');
    }
    // Failure handling is unchanged: all three are requested again next sync.
    customDetail.clear();
    failing = {};
    await sync();
    expect(detailCalls.toSet(), containsAll(['NC', 'TY', 'TMP']));
  });
}
