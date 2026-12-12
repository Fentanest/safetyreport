import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/auto_rating_config.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';
import '../support/kakao_owner.dart';

const _fgsChannel = MethodChannel(
  'com.fentanest.mysafetyreport/permissions',
);

Map<String, Object?> _item(String id) => {
  'C_NO': id,
  'STTEMNT_NO': 'SPP-SYNTHETIC-$id',
  'C_A_TITLE': '(테스트) 합성 신고',
  'C_NOW': 1,
  'C_DATE': '2026-12-01',
};

Map<String, dynamic> _detail(String id) => {
  ..._item(id),
  'C_A_CONTENTS': '합성 신고 내용',
};

http.Response _json(Map<String, Object?> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  late Directory dir;
  late CommunityStore store;
  late List<(String, Map<String, Object?>)> fgsCalls;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sr_sync_flow_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'sync-flow-fixture';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    AutoRatingService.resetForTest();
    StandaloneApiService.resetPacingForTest();
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    StandaloneApiService.nowForTest = null;
    await stampOwner(await LocalDbService.db);
    fgsCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, (call) async {
          fgsCalls.add((
            call.method,
            Map<String, Object?>.from(call.arguments as Map? ?? const {}),
          ));
          if (call.method == 'startSyncFgs') return true;
          return null;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, null);
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    StandaloneApiService.nowForTest = null;
    StandaloneApiService.resetPacingForTest();
    AutoRatingService.resetForTest();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await deleteDatabase(store.path);
    dir.deleteSync(recursive: true);
  });

  test('목록을 먼저 끝까지 읽고 상세를 2.2초·3초 간격으로 받는다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
    });
    FlutterSecureStorage.setMockInitialValues({});
    await StandaloneAuthService.saveToken(
      'portal-token',
      username: 'tester',
      cookies: const {'JSESSIONID': 'fixture'},
    );
    var now = DateTime.utc(2026, 12, 12, 9);
    final delays = <int>[];
    StandaloneApiService.nowForTest = () => now;
    StandaloneApiService.sleepForTest = (delay) async {
      delays.add(delay.inMilliseconds);
      now = now.add(delay);
    };
    final requests = <String>[];
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      requests.add(req.url.path);
      if (req.url.queryParameters.containsKey('startRowNum')) {
        final window = req.url.queryParameters['C_FRM_DATE']!.substring(0, 4);
        final total = window == '2026' ? 2 : 0;
        final start = int.parse(req.url.queryParameters['startRowNum']!);
        final end = int.parse(req.url.queryParameters['endRowNum']!);
        return _json({
          'result': [
            for (var row = start; row <= (total == 0 ? 0 : end); row++)
              _item('$row'),
          ],
          'totalCnt': total,
        });
      }
      final id = req.url.pathSegments.last;
      return _json({'result': _detail(id)});
    });

    final result = await SyncEngine.start(
      sharing: personalOnlyInTest,
      listYears: const {2026},
    );

    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(result.done, 2);
    expect(requests.first, '/api/v1/portal/mypage/mysafereport');
    expect(
      requests.where((path) => path.endsWith('/2')),
      hasLength(1),
    );
    expect(requests.last.endsWith('/2'), isTrue);
    expect(
      requests.sublist(0, requests.length - 2),
      everyElement('/api/v1/portal/mypage/mysafereport'),
    );
    expect(delays, [2200, 2200, 3000]);
    expect(requests, [
      '/api/v1/portal/mypage/mysafereport',
      '/api/v1/portal/mypage/mysafereport',
      '/api/v1/portal/mypage/mysafereport/1',
      '/api/v1/portal/mypage/mysafereport/2',
    ]);
    final syncFgs = fgsCalls
        .where((call) => call.$1.endsWith('SyncFgs'))
        .toList();
    expect(syncFgs.map((call) => call.$1), ['startSyncFgs', 'stopSyncFgs']);
    expect(syncFgs.first.$2['message'], '새 신고와 변경된 신고를 확인하는 중...');
    expect(syncFgs.first.$2['owner'], syncFgs.last.$2['owner']);
  });

  test('FGS 알림 갱신은 연 FGS 소유자로만 보낸다', () async {
    SharedPreferences.setMockInitialValues({});
    await SyncEngine.acquireFgs('시험 알림');
    await SyncEngine.updateFgsNotification(
      title: '제목',
      message: '내용',
      current: 3,
      total: 9,
    );
    await SyncEngine.releaseFgs();
    final syncFgs = fgsCalls
        .where((call) => call.$1.endsWith('SyncFgs'))
        .toList();
    expect(syncFgs.map((call) => call.$1), [
      'startSyncFgs',
      'updateSyncFgs',
      'stopSyncFgs',
    ]);
    final start = syncFgs[0].$2;
    final update = syncFgs[1].$2;
    expect(update['owner'], start['owner']);
    expect(update['title'], '제목');
    expect(update['message'], '내용');
    expect(update['current'], 3);
    expect(update['total'], 9);
    expect(syncFgs[2].$2['owner'], start['owner']);
  });

  test('목록 429는 상세를 한 건도 받지 않고 멈춘다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
    });
    FlutterSecureStorage.setMockInitialValues({});
    await StandaloneAuthService.saveToken(
      'portal-token',
      username: 'tester',
      cookies: const {'JSESSIONID': 'fixture'},
    );
    final requests = <String>[];
    final waits = <int>[];
    var now = DateTime.utc(2026, 12, 12, 9);
    StandaloneApiService.nowForTest = () => now;
    StandaloneApiService.sleepForTest = (delay) async {
      waits.add(delay.inMilliseconds);
      now = now.add(delay);
    };
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      requests.add(req.url.path);
      return http.Response(
        jsonEncode({'reason': 'list_rate_limited'}),
        429,
        headers: {'content-type': 'application/json'},
      );
    });

    final result = await SyncEngine.start(
      sharing: personalOnlyInTest,
      listYears: const {2026},
    );

    expect(result.failed, isTrue);
    expect(result.httpStatuses, contains(429), reason: result.errorMessage);
    expect(requests, hasLength(6));
    expect(
      requests,
      everyElement('/api/v1/portal/mypage/mysafereport'),
    );
    expect(result.done, 0);
    expect(result.errors, 0);
    expect(waits, [61000, 61000, 61000, 61000, 61000]);
    // 목록을 못 받았으니 상세·저장 요청이 없다.
    expect(
      requests.every((path) => !path.contains('/mysafereport/')),
      isTrue,
    );
  });

  test('직접 동기화에서만 자동 별점을 실행한다', () async {
    await const AutoRatingConfig(
      enabled: true,
      rules: [
        AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
      ],
    ).save();
    AutoRatingService.reportPageLoaderForTest =
        ({required page, required pageSize}) async => (
          reports: page == 0
              ? [
                  _report('SPP-AUTO-1'),
                ]
              : <Report>[],
          total: 1,
        );
    var submits = 0;
    AutoRatingService.submitForTest =
        ({
          required appMode,
          required selectedReports,
          required score,
          required isStandaloneDemo,
          required stopOnFailure,
        }) async {
          submits++;
          return RatingBatchResult(
            id: 'test',
            timestamp: '',
            mode: 'standalone',
            score: score,
            requestedCount: selectedReports.length,
            eligibleCount: selectedReports.length,
            items: [
              for (final report in selectedReports)
                RatingBatchItem(
                  reportNumber: report.reportNumber,
                  name: report.name,
                  status: RatingBatchItemStatus.success,
                  message: '$score점 별점을 보냈어요.',
                ),
            ],
          );
        };
    StandaloneApiService.listForTest = (start, end) async => {
      'totalCnt': 1,
      'result': start == 1 ? [_item('1')] : <dynamic>[],
    };
    StandaloneApiService.detailForTest = (id) async {
      final detail = _detail(id);
      return (result: detail, envelope: {'result': detail});
    };

    final direct = await SyncEngine.start(
      sharing: personalOnlyInTest,
      runAutoRating: true,
    );
    expect(direct.failed, isFalse);
    expect(submits, 1);

    final background = await SyncEngine.start(
      sharing: personalOnlyInTest,
      runAutoRating: true,
      backgroundWorker: true,
    );
    expect(background.failed, isFalse);
    expect(submits, 1);
  });
}


Report _report(String number) => Report(
  id: number,
  reportNumber: number,
  name: '테스트 신고',
  date: '2026-12-01',
  responseDate: '2026-12-02',
  agency: '테스트 기관',
  manager: '담당자',
  status: '답변완료',
  result: '답변완료',
  fineInfo: '과태료',
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  pollStatus: '참여 가능',
);
