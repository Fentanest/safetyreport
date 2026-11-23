// 검수 1회차 P2(F16): 앱 화면 쪽 수집 시작점이 이 isolate의 공유 판정을 수집에
// 넘기는가를 값으로 본다(D235). 판정을 넘기지 않으면(null) 수집은 공유 쪽을
// '정해지지 않음'으로 두어 재시도 의도를 남기고, 판정 원천을 한 번도 읽지 않는다.
//
// - 앱 새로 고침 drain: `ReportProvider.onGatePassed()`의 실제 drain(훅 없음).
// - DB 최적화 보류 시작점: 같은 진입이 등록한 `DbOptimize.drainStarter`·
//   `manualStarter`(보류 실행).
// (선택 막대의 drain은 `test/widgets/selection_action_bar_judge_test.dart`.)
//
// 판정은 SharingScope에 설치한 기록용 판정이다: 선택한 폰이지만 동의 근거가
// 없음(none) — 수집은 개인 저장만 하고 공유는 '정해짐'으로 의도를 지운다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show mobileParserVersion;
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/default_community_store.dart';

/// 선택한 폰, 동의 근거 없음. 동의 근거 읽기 횟수를 센다. 서버는 묻지 않는다.
class _RecordingJudge extends SharingStatusService {
  int originReads = 0;

  @override
  Future<bool> mayQueryServer() async => true;

  @override
  Future<SharingStatus> check() async => const SharingStatus(
    mayQueryServer: true,
    server: SharingServerDecision.unknown,
  );

  /// DB 최적화가 도는 동안 읽은 횟수(같은 진입의 drain 읽기와 가른다).
  int optimizeReads = 0;

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async {
    originReads++;
    if (DbOptimize.isRunning) optimizeReads++;
    return const LocalCaptureOrigin.none();
  }
}

const _channelName = 'com.fentanest.mysafetyreport/permissions';

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<void> _configureOfficial() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
  await prefs.setString('official_session_epoch', 'e1');
  await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
  const storage = FlutterSecureStorage();
  await storage.write(
    key: 'official_session_v1',
    value: const OfficialSession(
      token: 't',
      username: 'user1',
      epoch: 'e1',
      cookies: {'JSESSIONID': 'j'},
    ).encode(),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late _RecordingJudge judge;
  late File retryFile;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('judge-wiring-');
    await databaseFactory.setDatabasesPath(dir.path);
    await prepareDefaultCommunityStore();
    await _resetPersonalDb();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    DbOptimize.resetForTest();
    MaintenanceService.resetForTest();
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    // DB 최적화는 끝난 폰(시작점 등록만 보고, 최적화 자체는 돌지 않는다).
    await DbOptimize.writeMeta({
      'target': mobileParserVersion,
      'cursor': '',
      'done': true,
    });
    retryFile = File('${dir.path}/capture_retry.json');
    SyncEngine.retryFileForTest = retryFile;
    SyncEngine.projectNamespaceForTest = 'judge-test';
    judge = _RecordingJudge();
    SharingScope.resetForTest();
    SharingScope.install(judge);
    // 개인 시작의 다른 단계(동기화 예약·업로드 작업)는 이 시험 밖이다.
    ReportProvider.scheduleLoginCheckHook = () async {};
    CommunityUploadHooks.cancelBackgroundJobs = () async {};
    StandaloneApiService.detailForTest = (id) async {
      final result = <String, dynamic>{
        'C_NO': id,
        'STTEMNT_NO': 'SPP-2611-$id',
        'C_NOW': 10,
        'C_A_TITLE': '(자동차·교통위반) 신호위반',
        'C_DATE': '2026-11-01 09:00:00',
        'C_A_CONTENTS': '신고합니다',
        'answers': [
          {
            'C_MANAGER_TYPE_NM': '수용',
            'C_MANAGE_CONTENTS': '과태료를 부과했어요.',
            'C_MANAGE_ORG_NAME': '시험 경찰서',
            'C_DATE': '2026-11-03',
          },
        ],
      };
      return (result: result, envelope: {'result': result});
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(_channelName),
          (call) async => null,
        );
  });

  tearDown(() async {
    ReportProvider.scheduleLoginCheckHook = null;
    ReportProvider.drainAndRefreshHook = null;
    CommunityUploadHooks.cancelBackgroundJobs = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.listForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SharingScope.resetForTest();
    StandaloneAuthService.stopKeepAlive();
    DbOptimize.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), null);
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> seedPendingReportRow(String id) async {
    await LocalDbService.upsertReport(
      Report(
        id: id,
        reportNumber: 'SPP-2611-$id',
        name: '(자동차·교통위반) 신호위반',
        date: '2026-11-01',
        responseDate: '',
        agency: '',
        manager: '',
        status: '처리중',
        result: '처리중',
        fineInfo: '',
        penaltyPoints: '',
        carNumber: '',
        law: '',
        location: '',
        occurrenceDate: '',
        occurrenceTime: '',
        reportContent: '',
        processContent: '',
      ),
      'traffic',
      '자동차·교통위반-신호위반',
    );
  }

  Future<void> seedPending(String id) async {
    await seedPendingReportRow(id);
    await StandalonePendingQueueStore.append(['SPP-2611-$id']);
  }

  /// 저장된 상세 원본(답변 '수용')과 다른 신고(처리중) — 최적화 재파싱이 바꾼다.
  Future<void> seedReparseTarget(String id) async {
    await seedPendingReportRow(id);
    final result = <String, dynamic>{
      'C_NO': id,
      'STTEMNT_NO': 'SPP-2611-$id',
      'C_NOW': 10,
      'C_A_TITLE': '(자동차·교통위반) 신호위반',
      'C_DATE': '2026-11-01 09:00:00',
      'C_A_CONTENTS': '신고합니다',
      'answers': [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_CONTENTS': '과태료를 부과했어요.',
          'C_MANAGE_ORG_NAME': '시험 경찰서',
          'C_DATE': '2026-11-03',
        },
      ],
    };
    final prepared = prepareRawDetail({'resultCode': '0000', 'result': result});
    await (await LocalDbService.db).insert('report_detail_raw', {
      'ID': id,
      'raw_zlib': compressRawDetail(prepared.canonical),
      'raw_sha256': prepared.sha256,
      'raw_size': prepared.canonical.length,
      'fetched_at': '2026-10-17T12:00:00.000Z',
      'source': 'crawl',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    // 옛 파서 세대에서 끝난 최적화 — 이번 세대로 다시 돈다.
    await DbOptimize.writeMeta({
      'target': 'mobile-parser-0',
      'cursor': '',
      'done': true,
    });
  }

  /// 상한 있는 실제 대기(값으로 떨어진다).
  Future<void> waitUntil(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<String?> personalResult(String id) async {
    final rows = await (await LocalDbService.db).query(
      'reports',
      where: 'ID=?',
      whereArgs: [id],
    );
    return rows.single['처리상태'] as String?;
  }

  Future<ReportProvider> passGate() async {
    final provider = ReportProvider();
    await provider.init();
    addTearDown(provider.dispose);
    await provider.onGatePassed();
    return provider;
  }

  test(
    'app refresh drain hands the installed judge to the collection',
    () async {
      await seedPending('A1');
      await passGate();
      expect(await personalResult('A1'), '수용', reason: '개인 수집이 실제로 돌았다');
      expect(
        judge.originReads,
        greaterThan(0),
        reason: '수집이 이 isolate의 판정을 읽었다',
      );
      expect(
        await CaptureRetryStore.captureRetryIds(retryFile),
        isNot(contains('A1')),
        reason: '공유 쪽이 원 결정으로 정해졌으면 재시도 의도를 지운다',
      );
    },
  );

  test(
    'deferred drain starter hands the installed judge to the collection',
    () async {
      await passGate();
      expect(DbOptimize.drainStarter, isNotNull, reason: '게이트 통과가 시작점을 등록한다');
      judge.originReads = 0;
      await seedPending('D1');
      await DbOptimize.markDrainDeferred();
      await DbOptimize.runDeferredStarters();
      expect(await personalResult('D1'), '수용');
      expect(judge.originReads, greaterThan(0));
      expect(
        await CaptureRetryStore.captureRetryIds(retryFile),
        isNot(contains('D1')),
      );
    },
  );

  test(
    'deferred manual starter hands the installed judge to the sync',
    () async {
      await passGate();
      expect(DbOptimize.manualStarter, isNotNull, reason: '게이트 통과가 시작점을 등록한다');
      judge.originReads = 0;
      await seedPending('M1');
      // 보류된 수동 동기화: 공식 목록 1건(M1).
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': 'M1', 'STTEMNT_NO': 'SPP-2611-M1', 'C_NOW': 10},
        ],
      };
      await DbOptimize.deferManualSync(
        fullSync: false,
        preserveDataset: false,
        backgroundWorker: false,
      );
      await DbOptimize.runDeferredStarters();
      expect(
        judge.originReads,
        greaterThan(0),
        reason: '동기화가 이 isolate의 판정을 읽었다',
      );
      expect(
        await CaptureRetryStore.captureRetryIds(retryFile),
        isNot(contains('M1')),
      );
    },
  );

  /// 최적화가 끝나기를(완료·오류) 상한 있게 기다린 뒤 그 기록을 돌려준다.
  Future<List<String>> optimizeLog() async {
    await waitUntil(
      () =>
          const {'completed', 'error'}.contains(DbOptimizeState.state) &&
          !DbOptimize.isRunning,
    );
    return [
      for (final l in (DbOptimizeState.jobForStatus()?['log'] as List?) ?? [])
        '$l',
    ];
  }

  // 최적화 재파싱이 이 isolate의 판정을 읽는가: 최적화가 도는 동안의 판정 읽기를 센다.
  // 판정이 빠지면(개인 전용 값) 최적화는 판정을 읽지 않는다.
  test(
    'DB optimize started at gate pass hands the installed judge to the reparse',
    () async {
      DbOptimize.requestInterval = Duration.zero;
      DbOptimize.waitInterval = const Duration(milliseconds: 1);
      await seedReparseTarget('O1');
      await passGate();
      final log = await optimizeLog();
      expect(DbOptimizeState.state, 'completed');
      expect(log, isNotEmpty);
      expect(
        judge.optimizeReads,
        greaterThan(0),
        reason: '최적화 재파싱이 이 isolate의 판정을 읽었다',
      );
    },
  );

  test(
    'raw backfill optimize starter hands the installed judge to the reparse',
    () async {
      DbOptimize.requestInterval = Duration.zero;
      DbOptimize.waitInterval = const Duration(milliseconds: 1);
      await seedReparseTarget('O2');
      RawBackfillRuntimeBackend.optimizeStarter();
      final log = await optimizeLog();
      expect(DbOptimizeState.state, 'completed');
      expect(log, isNotEmpty);
      expect(
        judge.optimizeReads,
        greaterThan(0),
        reason: '최적화 재파싱이 이 isolate의 판정을 읽었다',
      );
    },
  );

  test('the default rebuild engine reads the installed judge', () async {
    // 제품의 다시 불러오기는 엔진 판정을 비워 둔다(main.dart의 const RebuildEngine()).
    // 기본값이 이 isolate의 판정을 읽는지 실제 실행으로 본다.
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 0,
      'result': <Object>[],
    };
    try {
      await const RebuildEngine().run(runId: 'rebuild-run-1');
    } catch (_) {
      // 이 시험은 판정 배선만 본다(다시 불러오기 기록 표 없는 환경의 실패는 무관).
    }
    expect(
      judge.originReads,
      greaterThan(0),
      reason: '다시 불러오기 수집이 이 isolate의 판정을 읽었다',
    );
  });
}
