import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/auto_rating_config.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _fgsChannel = MethodChannel(
  'com.fentanest.mysafetyreport/permissions',
);

Report _report(
  String number, {
  String manager = '담당자',
  String status = '답변완료',
  String fineInfo = '',
  String pollStatus = '참여 가능',
}) => Report(
  id: number,
  reportNumber: number,
  name: '테스트 신고',
  date: '2026-12-01',
  responseDate: '2026-12-02',
  agency: '테스트 기관',
  manager: manager,
  status: status,
  result: status,
  fineInfo: fineInfo,
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  pollStatus: pollStatus,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late List<(String, Map<String, Object?>)> fgsCalls;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sr_rating_char_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.standalonePhoneNumber: '01012345678',
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    StandaloneApiService.resetPacingForTest();
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    AutoRatingService.resetForTest();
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
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (delay) async {};
    AutoRatingService.resetForTest();
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  test('조회 → 제출 → 재조회 순서로 보내고 다음 신고는 1초 뒤에 시작한다', () async {
    final requests = <(String, String, DateTime)>[];
    final scores = <String, List<int?>>{
      'SPP-A': [null, 5],
      'SPP-B': [null, 5],
    };
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      final isPost = req.method == 'POST';
      requests.add((req.method, req.url.path, DateTime.now()));
      if (isPost) return http.Response('', 200);
      final segments = req.url.pathSegments;
      if (segments.isEmpty) return http.Response('{}', 200);
      if (req.url.path.endsWith('comptSatisfaction.html')) {
        return http.Response(
          '<textarea id="STSFDG_CAUSE">친절해요</textarea>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }
      final spp = segments[segments.length - 2];
      final next = scores[spp]!.removeAt(0);
      return http.Response(
        '{"result":${next == null ? '{"STSFDG_SCORE":0}' : '{"STSFDG_SCORE":$next}'}}',
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final result = await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [_report('SPP-A'), _report('SPP-B')],
      score: 5,
      isStandaloneDemo: false,
    );

    expect(result.successCount, 2);
    expect(requests.map((r) => r.$1), [
      'GET',
      'GET',
      'POST',
      'GET',
      'GET',
      'GET',
      'POST',
      'GET',
      'GET',
    ]);
    expect(requests[0].$2, '');
    expect(
      requests[1].$2,
      '/api/v1/portal/statistics/satisfactionstatistics/score/'
      'SPP-A/01012345678',
    );
    expect(requests[4].$2, '/html/common/popup/comptSatisfaction.html');
    final secondReportStart = requests[5].$3;
    final firstReportEnd = requests[4].$3;
    expect(
      secondReportStart.difference(firstReportEnd),
      greaterThanOrEqualTo(const Duration(milliseconds: 900)),
    );
  });

  test('같은 신고번호는 한 번만 보내고 이미 점수가 있으면 제출하지 않는다', () async {
    var posts = 0;
    final paths = <String>[];
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      if (req.method == 'POST') {
        posts++;
        return http.Response('', 200);
      }
      if (req.url.pathSegments.isEmpty) return http.Response('{}', 200);
      paths.add('${req.method} ${req.url.path}');
      return http.Response(
        '{"result":{"STSFDG_SCORE":5,"STSFDG_CAUSE":"친절해요"}}',
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final result = await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [
        _report('SPP-DUP'),
        _report('SPP-DUP'),
      ],
      score: 5,
      isStandaloneDemo: false,
    );

    expect(result.requestedCount, 1);
    expect(result.skipCount, 1);
    expect(posts, 0);
    expect(paths, [
      'GET /api/v1/portal/statistics/satisfactionstatistics/score/'
          'SPP-DUP/01012345678',
    ]);
  });

  test('제출 뒤 점수가 보이지 않으면 다시 보내지 않고 1초 간격으로 확인만 한다', () async {
    final requests = <(String, DateTime)>[];
    var posts = 0;
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      requests.add((req.method, DateTime.now()));
      if (req.method == 'POST') {
        posts++;
        return http.Response('', 200);
      }
      if (req.url.pathSegments.isEmpty) return http.Response('{}', 200);
      return http.Response(
        '{"result":{"STSFDG_SCORE":0}}',
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final result = await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [_report('SPP-NO-SCORE')],
      score: 5,
      isStandaloneDemo: false,
    );

    expect(result.failureCount, 1);
    expect(result.items.single.message, '제출한 뒤 안전신문고에서 점수를 확인하지 못했어요');
    expect(posts, 1);
    expect(requests.map((r) => r.$1), [
      'GET',
      'GET',
      'POST',
      'GET',
      'GET',
      'GET',
    ]);
    for (var i = 4; i < requests.length; i++) {
      expect(
        requests[i].$2.difference(requests[i - 1].$2),
        greaterThanOrEqualTo(const Duration(milliseconds: 900)),
      );
    }
  });

  test('조회 429는 더 조회하지 않고 남은 신고를 미시도로 채운다', () async {
    var lookups = 0;
    var posts = 0;
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      if (req.method == 'POST') {
        posts++;
        return http.Response('', 200);
      }
      if (req.url.pathSegments.isEmpty) return http.Response('{}', 200);
      lookups++;
      return http.Response('', 429);
    });

    final result = await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [
        _report('SPP-1'),
        _report('SPP-2'),
        _report('SPP-3'),
      ],
      score: 5,
      isStandaloneDemo: false,
    );

    expect(lookups, 1);
    expect(posts, 0);
    expect(result.items, hasLength(3));
    expect(result.items.first.message, RatingService.rateLimitedMessage);
    expect(
      result.items.skip(1).map((item) => item.message),
      everyElement(RatingService.rateLimitedNotAttemptedMessage),
    );
  });

  test('별점 제출은 FGS 를 잡고 같은 소유자로 놓는다', () async {
    StandaloneApiService.httpClientFactoryForTest = () => MockClient((req) async {
      if (req.method == 'POST') return http.Response('', 200);
      if (req.url.pathSegments.isEmpty) return http.Response('{}', 200);
      return http.Response(
        '{"result":{"STSFDG_SCORE":5,"STSFDG_CAUSE":"친절해요"}}',
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    await RatingService.submit(
      appMode: AppMode.standalone,
      selectedReports: [_report('SPP-FGS')],
      score: 5,
      isStandaloneDemo: false,
    );

    final syncFgs = fgsCalls.where((call) => call.$1.endsWith('SyncFgs'));
    expect(syncFgs.map((call) => call.$1), ['startSyncFgs', 'stopSyncFgs']);
    expect(syncFgs.first.$2['message'], '별점 주는 중...');
    expect(syncFgs.last.$2['owner'], syncFgs.first.$2['owner']);
  });

  group('자동 별점 계획과 제출', () {
    Future<void> saveConfig(AutoRatingConfig config) async {
      await config.save();
    }

    test('담당자 규칙이 위에 있으면 모두 규칙보다 먼저 적용된다', () async {
      await saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(
              manager: '김담당',
              disposition: AutoRatingDisposition.fine,
              score: 4,
            ),
            AutoRatingRule(
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              disposition: AutoRatingDisposition.acceptNoPenalty,
              score: 3,
            ),
          ],
        ),
      );

      final plan = await AutoRatingService.planBatch(
        isStandaloneDemo: false,
        selectedReports: [
          _report('SPP-1', manager: '김담당', fineInfo: '과태료'),
          _report('SPP-2', manager: '이다른', fineInfo: '과태료'),
          _report('SPP-3', status: '수용'),
        ],
      );

      expect(plan.summaryText, '5점 1건, 4점 1건, 3점 1건');
      expect(plan.groups.map((group) => group.score), [5, 4, 3]);
      expect(plan.groups[1].reports.single.reportNumber, 'SPP-1');
    });

    test('확인한 계획은 점수 내림차순으로 제출한다', () async {
      await saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(
              manager: '김오',
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              manager: '김사',
              disposition: AutoRatingDisposition.fine,
              score: 4,
            ),
            AutoRatingRule(
              disposition: AutoRatingDisposition.fine,
              score: 3,
            ),
          ],
        ),
      );
      final submitted = <int>[];
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async {
            submitted.add(score);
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
      final plan = await AutoRatingService.planBatch(
        isStandaloneDemo: false,
        selectedReports: [
          _report('SPP-3', manager: '이다른', fineInfo: '과태료'),
          _report('SPP-5', manager: '김오', fineInfo: '과태료'),
          _report('SPP-4', manager: '김사', fineInfo: '과태료'),
        ],
      );

      final summary = await AutoRatingService.executePlan(
        plan,
        isStandaloneDemo: false,
      );

      expect(plan.groups.map((group) => group.score), [5, 4, 3]);
      expect(submitted, [5, 4, 3]);
      expect(summary.sent, 3);
      expect(AutoRatingService.isRunning.value, isFalse);
    });

    test('제출이 429면 다음 점수 그룹을 보내지 않고 멈춘다', () async {
      var calls = 0;
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async {
            calls++;
            throw const OfficialRateLimitedException(httpStatus: 429);
          };
      final plan = AutoRatingBatchPlan(
        groups: [
          AutoRatingScoreGroup(score: 5, reports: [_report('SPP-5')]),
          AutoRatingScoreGroup(score: 3, reports: [_report('SPP-3')]),
        ],
        excluded: 0,
        unmatched: 0,
      );

      final summary = await AutoRatingService.executePlan(
        plan,
        isStandaloneDemo: false,
      );

      expect(calls, 1);
      expect(summary.stoppedByRateLimit, isTrue);
      expect(summary.message, contains('429'));
      expect(summary.sent, 0);
    });

    test('사용자 중지면 첫 그룹도 보내지 않고 중지로 끝난다', () async {
      var calls = 0;
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async {
            calls++;
            throw StateError('should not submit');
          };
      final plan = AutoRatingBatchPlan(
        groups: [
          AutoRatingScoreGroup(score: 5, reports: [_report('SPP-5')]),
        ],
        excluded: 0,
        unmatched: 0,
      );

      final summary = await AutoRatingService.executePlan(
        plan,
        isStandaloneDemo: false,
        shouldStop: () => true,
      );

      expect(calls, 0);
      expect(summary.stoppedByRequest, isTrue);
    });

    test('규칙이 꺼져 있으면 동기화 뒤 자동 별점을 실행하지 않는다', () async {
      await saveConfig(const AutoRatingConfig());
      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );
      expect(summary, isNull);
      expect(AutoRatingService.isRunning.value, isFalse);
    });
  });
}
