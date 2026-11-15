// 검수 1회차 P2(F16)·UPLOAD P2-2: 신고 선택 막대의 '동기화'와 동기화 화면의 '동기화'가 이 isolate의 공유 판정을
// 수집에 넘기는가를 값으로 본다(D235). 판정을 넘기지 않으면(null) 수집은 공유
// 쪽을 '정해지지 않음'으로 두어 재시도 의도를 남기고, 판정 원천을 읽지 않는다.
// 실제 화면 탭 → 실제 대기열·drain·개인 저장(공식 상세는 시험 응답).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/widgets/selection_action_bar.dart';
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

  @override
  Future<LocalCaptureOrigin> readLocalCaptureOrigin({
    String? currentOwnerId,
    String? currentLocalDatasetId,
  }) async {
    originReads++;
    return const LocalCaptureOrigin.none();
  }
}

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

class _Provider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;

  @override
  Future<void> refreshAll() async {}
}

Report _report(String id) => Report(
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
);

void main() {
  late Directory dir;
  late _RecordingJudge judge;
  late File retryFile;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // DB는 시험 본문(가짜 시간) 밖에서 연다(정적 열기 캐시가 가짜 시간에 묶이지 않게).
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('judge-bar-');
    await databaseFactory.setDatabasesPath(dir.path);
    await prepareDefaultCommunityStore();
    await _resetPersonalDb();
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    await LocalDbService.upsertReport(
      _report('S1'),
      'traffic',
      '자동차·교통위반-신호위반',
    );
    await CommunityStore.open();
    retryFile = File('${dir.path}/capture_retry.json');
    SyncEngine.retryFileForTest = retryFile;
    SyncEngine.projectNamespaceForTest = 'judge-test';
    judge = _RecordingJudge();
    SharingScope.resetForTest();
    SharingScope.install(judge);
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
  });

  tearDown(() async {
    StandaloneApiService.detailForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SharingScope.resetForTest();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  testWidgets('selection sync hands the installed judge to the collection', (
    tester,
  ) async {
    final provider = _Provider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SelectionActionBar(
              selectedReports: [_report('S1')],
              onCancel: () {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('동기화'));
    Future<String?> result() async => (await tester.runAsync<String?>(() async {
      final rows = await (await LocalDbService.db).query(
        'reports',
        where: 'ID=?',
        whereArgs: ['S1'],
      );
      return rows.single['처리상태'] as String?;
    }));
    Future<Set<String>> pending() async => (await tester.runAsync(
      () => CaptureRetryStore.captureRetryIds(retryFile),
    ))!;
    // 실제 I/O와 가짜 시간을 함께 보내며 수집(개인 저장 → 의도 정리)이 끝나기를
    // 기다린다. 상한이 있다: 의도가 끝내 남으면 아래 값 단언에서 떨어진다.
    for (var i = 0; i < 300; i++) {
      if (await result() == '수용' &&
          !(await pending()).contains('S1') &&
          !StandaloneAutoSyncService.isRunning &&
          !SyncOperationAdmission.hasOwner) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(await result(), '수용', reason: '개인 수집이 실제로 돌았다');
    expect(judge.originReads, greaterThan(0), reason: '수집이 이 isolate의 판정을 읽었다');
    expect(
      await pending(),
      isNot(contains('S1')),
      reason: '공유 쪽이 정해졌으면 재시도 의도를 지운다',
    );
    // 화면을 내리고 남은 안내·대기 타이머(가짜 시간)를 흘려 보낸다.
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(minutes: 1));
    }
  });

  testWidgets('sync screen hands the installed judge to the sync', (
    tester,
  ) async {
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': 'S1', 'STTEMNT_NO': 'SPP-2611-S1', 'C_NOW': 10},
      ],
    };
    addTearDown(() => StandaloneApiService.listForTest = null);
    final provider = _Provider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: const MaterialApp(home: CrawlScreen()),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.tap(find.text('동기화'));
    var started = false;
    for (var i = 0; i < 300; i++) {
      started = started || SyncEngine.isRunning;
      if (started &&
          judge.originReads > 0 &&
          !SyncEngine.isRunning &&
          !SyncOperationAdmission.hasOwner) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(started, isTrue, reason: '동기화가 실제로 시작됐다');
    expect(
      judge.originReads,
      greaterThan(0),
      reason: '동기화가 이 isolate의 판정을 읽었다',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(minutes: 1));
    }
  });
}
