// 검수 1회차 P2(F16)·UPLOAD P2-2: 신고 선택 막대의 '동기화'와 동기화 화면의 '동기화'가 이 isolate의 공유 판정을
// 수집에 넘기는가를 값으로 본다(D235). 판정을 넘기지 않으면(null) 수집은 공유
// 쪽을 '정해지지 않음'으로 두어 재시도 의도를 남기고, 판정 원천을 읽지 않는다.
// 실제 화면 탭 → 실제 대기열·drain·개인 저장(공식 상세는 시험 응답).
import 'dart:async';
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
    // 탭과 그 탭이 시작한 수집을 실제 시간 영역에서 돌리고, 제품이 알리는 끝(S1의
    // 결과 기록 → 이 엔진의 drain 끝)을 직접 기다린다. 예전에는 탭을 가짜 시간
    // 영역에서 하고 '10ms 실제 대기 + 100ms 가짜 시간'을 300번 돌며 DB를 읽었다.
    // 그러면 (1) 기다릴 수 있는 실제 시간이 반복 횟수로 묶여 부하에서 수집이 덜
    // 끝난 채 떨어졌고, (2) 수집의 트랜잭션이 가짜 영역에서만 이어지는 단계
    // (compute 결과)에 걸린 채 시험이 runAsync로 같은 DB를 읽으면 서로 기다려
    // 멈췄으며, (3) 떨어진 뒤에는 가짜 영역이 다시 돌지 않아 tearDown의 DB 닫기가
    // 끝나지 않았다. 수집이 실제 영역에 있으면 셋 다 생기지 않는다.
    await tester.runAsync(() async {
      await tester.tap(find.text('동기화'));
      await StandaloneAutoSyncService.waitForOutcomes([
        'SPP-2611-S1',
      ], Completer<void>().future);
      await StandaloneAutoSyncService.idle;
    });
    await tester.pump();
    expect(
      StandaloneAutoSyncService.isRunning || SyncOperationAdmission.hasOwner,
      isFalse,
      reason: '수집이 끝나고 작업 소유권을 놓았다',
    );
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
    // 실제 시간 영역에서 만든다(아래 runAsync 안). 가짜 영역에서 만든 future는
    // 완료 알림이 가짜 영역 microtask로 가서 runAsync 안에서는 오지 않는다.
    late Completer<Future<SyncRunResult>> call;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        // 화면이 실제 엔진에 넘기는 인자를 그대로 넘기고, 그 실행의 끝을 잡는다.
        child: MaterialApp(
          home: CrawlScreen(
            startSync: ({
              required fullSync,
              required sharing,
              bool readAllFinished = false,
            }) {
              final run = SyncEngine.start(
                fullSync: fullSync,
                sharing: sharing,
                readAllFinished: readAllFinished,
              );
              call.complete(run);
              return run;
            },
          ),
        ),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    // 첫 시험과 같은 까닭으로, 탭이 시작한 동기화를 실제 시간 영역에서 돌리고
    // 그 실행이 돌려준 끝을 직접 기다린다(반복 횟수로 실제 시간을 묶지 않는다).
    final run = await tester.runAsync(() async {
      call = Completer<Future<SyncRunResult>>();
      await tester.tap(find.text('동기화'));
      return await (await call.future);
    });
    await tester.pump();
    expect(run?.started, isTrue, reason: '동기화가 실제로 시작됐다');
    expect(
      SyncEngine.isRunning || SyncOperationAdmission.hasOwner,
      isFalse,
      reason: '동기화가 끝나고 작업 소유권을 놓았다',
    );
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
