import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:safetyreport/services/rating_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';
import '../support/kakao_owner.dart';

Report _report(
  String number, {
  String manager = '담당자',
  String status = '수용',
  String fineInfo = '과태료',
  String pollStatus = '참여 가능',
  int? rating,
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
  rating: rating,
);

RatingBatchResult _result(
  List<Report> reports, {
  int score = 5,
  int successes = 0,
  int skips = 0,
}) {
  final items = <RatingBatchItem>[
    for (var i = 0; i < successes; i++)
      RatingBatchItem(
        reportNumber: reports[i].reportNumber,
        name: reports[i].name,
        status: RatingBatchItemStatus.success,
        message: '$score점 별점을 보냈어요.',
      ),
    for (var i = 0; i < skips; i++)
      RatingBatchItem(
        reportNumber: reports[successes + i].reportNumber,
        name: reports[successes + i].name,
        status: RatingBatchItemStatus.skip,
        message: '이미 만족도 조사에 참여한 신고예요.',
      ),
  ];
  return RatingBatchResult(
    id: 'test',
    timestamp: '',
    mode: 'standalone',
    score: score,
    requestedCount: reports.length,
    eligibleCount: reports.length,
    items: items,
  );
}

Future<void> _saveConfig(AutoRatingConfig config) async {
  SharedPreferences.setMockInitialValues({});
  await config.save();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  setUp(() {
    AutoRatingService.resetForTest();
  });

  tearDown(() {
    AutoRatingService.resetForTest();
  });

  group('AutoRatingConfig 규칙 매칭', () {
    test('겹치는 규칙은 목록 위쪽 규칙이 먼저 적용되고 순서를 바꾸면 결과도 바뀐다', () {
      const config = AutoRatingConfig(
        enabled: true,
        rules: [
          AutoRatingRule(
            manager: '이미숙',
            disposition: AutoRatingDisposition.fine,
            score: 4,
          ),
          AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
        ],
      );

      final report = _report('SPP-1', manager: '이미숙');
      expect(config.matchScore(report), 4);

      final moved = config.moveRule(0, 1);
      expect(moved.rules.map((rule) => rule.managerKey), ['', '이미숙']);
      expect(moved.matchScore(report), 5);
    });

    test('새 특정 담당자 규칙은 첫 모두 규칙 바로 위에 들어간다', () {
      const config = AutoRatingConfig(
        rules: [
          AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
        ],
      );

      final added = config.upsertRule(
        const AutoRatingRule(
          manager: '김담당',
          disposition: AutoRatingDisposition.warning,
          score: 4,
        ),
      );
      expect(added.rules.map((rule) => rule.managerKey), ['김담당', '']);

      final allAdded = added.upsertRule(
        const AutoRatingRule(
          disposition: AutoRatingDisposition.reject,
          score: 3,
        ),
      );
      expect(allAdded.rules.map((rule) => rule.managerKey), ['김담당', '', '']);
    });

    test('같은 담당자에 처분 결과가 다른 규칙이 여럿이면 처분에 맞는 규칙을 쓴다', () {
      const config = AutoRatingConfig(
        rules: [
          AutoRatingRule(
            manager: '김담당',
            disposition: AutoRatingDisposition.warning,
            score: 4,
          ),
          AutoRatingRule(
            manager: '김담당',
            disposition: AutoRatingDisposition.fine,
            score: 5,
          ),
        ],
      );

      expect(config.matchScore(_report('SPP-A', manager: '김담당')), 5);
      expect(
        config.matchScore(_report('SPP-B', manager: '김담당', fineInfo: '경고')),
        4,
      );
    });

    test('처분 결과가 다르면 매칭하지 않고 미완료 상태는 null 이다', () {
      const config = AutoRatingConfig(
        rules: [
          AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
        ],
      );

      expect(config.matchScore(_report('SPP-3', fineInfo: '경고')), isNull);
      expect(
        config.matchScore(_report('SPP-4', status: '처리중', fineInfo: '')),
        isNull,
      );
    });

    test('같은 담당자와 처분 결과 조합은 중복으로 본다', () {
      const config = AutoRatingConfig(
        rules: [
          AutoRatingRule(
            manager: ' 김담당 ',
            disposition: AutoRatingDisposition.warning,
            score: 4,
          ),
        ],
      );

      expect(config.hasRule('김담당', AutoRatingDisposition.warning), isTrue);
      expect(config.hasRule('김담당', AutoRatingDisposition.fine), isFalse);
      expect(
        config.hasRule('김담당', AutoRatingDisposition.warning, exceptIndex: 0),
        isFalse,
      );
    });
  });

  group('AutoRatingService.runAfterSync', () {
    test('꺼져 있으면 후보 조회도 제출도 하지 않는다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      var pageCalls = 0;
      var submitCalls = 0;
      AutoRatingService.reportPageLoaderForTest =
          ({required page, required pageSize}) async {
            pageCalls++;
            return (reports: <Report>[], total: 0);
          };
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async {
            submitCalls++;
            return _result(selectedReports);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(summary, isNull);
      expect(pageCalls, 0);
      expect(submitCalls, 0);
    });

    test('데모 모드이면 규칙이 켜져 있어도 API 를 부르지 않는다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      var pageCalls = 0;
      AutoRatingService.reportPageLoaderForTest =
          ({required page, required pageSize}) async {
            pageCalls++;
            return (reports: <Report>[], total: 0);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: true,
      );

      expect(summary, isNull);
      expect(pageCalls, 0);
    });

    test('이미 별점이 있는 신고는 제외하고 새 신고만 보낸다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      final rated = _report('SPP-5', rating: 4);
      final completed = _report('SPP-6', pollStatus: '참여 완료');
      final fresh = _report('SPP-7');
      AutoRatingService.reportPageLoaderForTest =
          ({required page, required pageSize}) async => (
            reports: page == 0 ? [rated, completed, fresh] : <Report>[],
            total: 3,
          );
      final submitted = <String>[];
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async {
            expect(stopOnFailure, isTrue);
            submitted.addAll(
              selectedReports.map((report) => report.reportNumber),
            );
            return _result(selectedReports, successes: selectedReports.length);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(submitted, ['SPP-7']);
      expect(summary!.sent, 1);
      expect(summary.excluded, 2);
      expect(summary.message, '자동 별점: 1건 보냈어요 (이미 별점 준 2건 제외).');
    });

    test('429 에서는 재시도 없이 다음 점수 묶음도 보내지 않는다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(
              manager: '가담당',
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              manager: '나담당',
              disposition: AutoRatingDisposition.warning,
              score: 4,
            ),
            AutoRatingRule(
              manager: '다담당',
              disposition: AutoRatingDisposition.reject,
              score: 3,
            ),
          ],
        ),
      );
      final first = _report('SPP-8', manager: '가담당');
      final second = _report('SPP-9', manager: '나담당', fineInfo: '경고');
      final third = _report(
        'SPP-10',
        manager: '다담당',
        fineInfo: '',
        status: '불수용',
      );
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [first, second, third], total: 3);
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
            if (calls == 1) {
              return _result(
                selectedReports,
                score: score,
                successes: selectedReports.length,
              );
            }
            throw const OfficialRateLimitedException(httpStatus: 429);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(calls, 2);
      expect(summary!.sent, 1);
      expect(summary.stoppedByRateLimit, isTrue);
      expect(
        summary.message,
        "자동 별점: 1건 보낸 뒤 요청이 많아 멈췄어요 (429). "
        "남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요.",
      );
    });

    test('원시 네트워크 예외는 영문 내부 문자열 없이 쉬운 말로 보여 준다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [_report('SPP-NET')], total: 1);
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async => throw const SocketException(
            'Failed host lookup: www.safetyreport.go.kr',
          );

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(summary!.stoppedByError, isTrue);
      expect(summary.message, contains('알 수 없는 오류예요'));
      expect(summary.message, isNot(contains('SocketException')));
      expect(summary.message, isNot(contains('Failed host lookup')));
    });

    test('찾지 못한 신고 하나는 건너뛰고 뒤 신고와 다음 점수 묶음을 계속 보낸다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(
              manager: '가담당',
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              manager: '나담당',
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              manager: '다담당',
              disposition: AutoRatingDisposition.warning,
              score: 4,
            ),
          ],
        ),
      );
      final missing = _report('SPP-MISS', manager: '가담당');
      final normal = _report('SPP-NORMAL', manager: '나담당');
      final nextGroup = _report('SPP-NEXT', manager: '다담당', fineInfo: '경고');
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [missing, normal, nextGroup], total: 3);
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
            if (submits == 1) {
              return RatingBatchResult(
                id: 'first',
                timestamp: '',
                mode: 'standalone',
                score: score,
                requestedCount: 2,
                eligibleCount: 2,
                items: [
                  RatingBatchItem(
                    reportNumber: missing.reportNumber,
                    name: missing.name,
                    status: RatingBatchItemStatus.failure,
                    message: RatingService.notFoundMessage,
                  ),
                  RatingBatchItem(
                    reportNumber: normal.reportNumber,
                    name: normal.name,
                    status: RatingBatchItemStatus.success,
                    message: '5점 별점을 보냈어요.',
                  ),
                ],
              );
            }
            return _result(selectedReports, successes: selectedReports.length);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(submits, 2, reason: '다음 점수 묶음도 계속 보낸다');
      expect(summary!.sent, 2);
      expect(summary.notFound, 1);
      expect(summary.stoppedByError, isFalse);
      expect(summary.stoppedByRateLimit, isFalse);
      expect(summary.message, '자동 별점: 2건 보냈어요 (찾지 못한 신고 1건).');
    });

    test('동기화 중지 요청이 있으면 남은 점수 묶음을 보내지 않는다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(
              manager: '가담당',
              disposition: AutoRatingDisposition.fine,
              score: 5,
            ),
            AutoRatingRule(
              manager: '나담당',
              disposition: AutoRatingDisposition.warning,
              score: 4,
            ),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest =
          ({required page, required pageSize}) async => (
            reports: [
              _report('SPP-STOP-1', manager: '가담당'),
              _report('SPP-STOP-2', manager: '나담당', fineInfo: '경고'),
            ],
            total: 2,
          );
      var stop = false;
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
            stop = true;
            return _result(selectedReports, successes: selectedReports.length);
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
        shouldStop: () => stop,
      );

      expect(submits, 1);
      expect(summary!.stoppedByRequest, isTrue);
      expect(summary.sent, 1);
    });

    test('별점 결과의 429 실패 항목도 중단으로 판별한다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [_report('SPP-LIMIT')], total: 1);
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) async => RatingBatchResult(
            id: 'test',
            timestamp: '',
            mode: 'standalone',
            score: score,
            requestedCount: 1,
            eligibleCount: 1,
            items: [
              RatingBatchItem(
                reportNumber: selectedReports.single.reportNumber,
                name: selectedReports.single.name,
                status: RatingBatchItemStatus.failure,
                message: RatingService.rateLimitedMessage,
              ),
            ],
          );

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(summary!.stoppedByRateLimit, isTrue);
      expect(summary.stoppedByError, isFalse);
      expect(summary.sent, 0);
      expect(summary.message, contains('(429)'));
    });

    test('오류 사유 끝의 마침표가 괄호 뒤 마침표와 겹치지 않는다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [_report('SPP-PERIOD')], total: 1);
      AutoRatingService.submitForTest = ({
        required appMode,
        required selectedReports,
        required score,
        required isStandaloneDemo,
        required stopOnFailure,
      }) async => throw Exception('연결이 끊겼어요.');

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(summary!.message, contains('(연결이 끊겼어요).'));
      expect(summary.message, isNot(contains('(연결이 끊겼어요.).')));
    });

    test('일반 오류도 즉시 멈추고 쉬운 말과 코드를 남긴다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest = ({
        required page,
        required pageSize,
      }) async => (reports: [_report('SPP-11')], total: 1);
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
            throw Exception('서버 응답이 이상해요 (500)');
          };

      final summary = await AutoRatingService.runAfterSync(
        isStandaloneDemo: false,
      );

      expect(calls, 1);
      expect(summary!.sent, 0);
      expect(summary.stoppedByError, isTrue);
      expect(
        summary.message,
        "자동 별점: 오류가 생겨 멈췄어요 (서버 응답이 이상해요 (500)). "
        "남은 신고는 나중에 별점 탭에서 '규칙대로 별점 주기'를 누르면 이어서 보내요.",
      );
    });
  });

  group('AutoRatingService.executePlan 동시 실행', () {
    test('실행 중 두 번째 계획은 API를 더 부르지 않고 안내를 돌려준다', () async {
      final report = _report('SPP-CONCURRENT');
      final plan = AutoRatingBatchPlan(
        groups: [
          AutoRatingScoreGroup(score: 5, reports: [report]),
        ],
        excluded: 0,
        unmatched: 0,
      );
      var calls = 0;
      final firstResult = Completer<RatingBatchResult>();
      AutoRatingService.submitForTest =
          ({
            required appMode,
            required selectedReports,
            required score,
            required isStandaloneDemo,
            required stopOnFailure,
          }) {
            calls++;
            return firstResult.future;
          };

      final first = AutoRatingService.executePlan(
        plan,
        isStandaloneDemo: false,
      );
      await Future<void>.delayed(Duration.zero);
      final second = await AutoRatingService.executePlan(
        plan,
        isStandaloneDemo: false,
      );

      expect(second.notice, '자동 별점이 이미 실행 중이에요.');
      expect(calls, 1);
      expect(AutoRatingService.isRunning.value, isTrue);

      firstResult.complete(_result([report], successes: 1));
      final summary = await first;
      expect(summary.sent, 1);
      expect(AutoRatingService.isRunning.value, isFalse);
    });
  });

  group('RatingService 수동 별점 429·중지·오류 문구', () {
    late Directory dir;

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      dir = Directory.systemTemp.createTempSync('sr_rating_batch_');
      await databaseFactory.setDatabasesPath(dir.path);
    });

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await LocalDbService.closeDb();
      await deleteDatabase(await LocalDbService.getDbPath());
    });

    tearDownAll(() async {
      await LocalDbService.closeDb();
      dir.deleteSync(recursive: true);
    });

    test('429 에서는 재시도 없이 멈추고 시도하지 않은 신고도 결과에 채운다', () async {
      final reports = [_report('SPP-12'), _report('SPP-13'), _report('SPP-14')];
      var lookups = 0;
      var posts = 0;
      final items = await RatingService.submitStandaloneForTest(
        reports,
        5,
        '',
        lookup: (_) async {
          lookups++;
          throw const OfficialRateLimitedException(httpStatus: 429);
        },
        post: (_, _, _) async => posts++,
      );

      expect(lookups, 1, reason: '첫 신고에서 429가 나면 더 조회하지 않는다');
      expect(posts, 0);
      expect(items, hasLength(3));
      expect(items.first.status, RatingBatchItemStatus.failure);
      expect(items.first.message, RatingService.rateLimitedMessage);
      expect(items[1].status, RatingBatchItemStatus.failure);
      expect(items[1].message, RatingService.rateLimitedNotAttemptedMessage);
      expect(items[2].status, RatingBatchItemStatus.failure);
      expect(items[2].message, RatingService.rateLimitedNotAttemptedMessage);
    });

    test('자동 별점은 찾지 못한 신고만 실패로 남기고 다음 신고를 계속한다', () async {
      final missing = _report('SPP-LOST');
      final normal = _report('SPP-FOUND');
      var lookups = 0;
      var posts = 0;
      final items = await RatingService.submitStandaloneForTest(
        [missing, normal],
        5,
        '',
        lookup: (spp) async {
          lookups++;
          if (spp == missing.reportNumber) {
            return (score: null, cause: '', confirmed: true, exists: false);
          }
          if (lookups < 3) {
            return (score: null, cause: '', confirmed: true, exists: true);
          }
          return (score: 5, cause: '', confirmed: true, exists: true);
        },
        post: (_, _, _) async => posts++,
        stopOnFailure: true,
      );

      expect(items, hasLength(2));
      expect(items[0].status, RatingBatchItemStatus.failure);
      expect(items[0].message, RatingService.notFoundMessage);
      expect(items[1].status, RatingBatchItemStatus.success);
      expect(posts, 1, reason: '찾지 못한 신고 뒤 정상 신고는 계속 제출한다');
    });

    test('원시 네트워크 예외도 실패 항목에 영문 내부 문자열을 남기지 않는다', () async {
      final items = await RatingService.submitStandaloneForTest(
        [_report('SPP-14')],
        5,
        '',
        lookup: (_) async =>
            (score: null, cause: '', confirmed: true, exists: true),
        post: (_, _, _) async => throw const SocketException(
          'Failed host lookup: www.safetyreport.go.kr',
        ),
        stopOnFailure: true,
      );

      expect(items, hasLength(1));
      expect(items.single.status, RatingBatchItemStatus.failure);
      expect(items.single.message, contains('알 수 없는 오류예요'));
      expect(items.single.message, isNot(contains('SocketException')));
      expect(items.single.message, isNot(contains('Failed host lookup')));
    });

    test('자동 별점도 POST 뒤 점수 확인 지연은 중복 제출 없이 다시 확인한다', () async {
      var lookups = 0;
      var posts = 0;
      final items = await RatingService.submitStandaloneForTest(
        [_report('SPP-RECHECK')],
        5,
        '',
        lookup: (_) async {
          lookups++;
          return lookups < 3
              ? (score: null, cause: '', confirmed: true, exists: true)
              : (score: 5, cause: '', confirmed: true, exists: true);
        },
        post: (_, _, _) async => posts++,
        stopOnFailure: true,
      );

      expect(posts, 1, reason: '확인 지연은 중복 POST를 만들지 않는다');
      expect(lookups, 3);
      expect(items.single.status, RatingBatchItemStatus.success);
    });

    test('중지 요청이 있으면 다음 신고를 제출하지 않는다', () async {
      final reports = [_report('SPP-15'), _report('SPP-16')];
      var stop = false;
      var lookups = 0;
      var posts = 0;
      final items = await RatingService.submitStandaloneForTest(
        reports,
        5,
        '',
        lookup: (_) async {
          lookups++;
          return lookups == 1
              ? (score: null, cause: '', confirmed: true, exists: true)
              : (score: 5, cause: '', confirmed: true, exists: true);
        },
        post: (_, _, _) async {
          posts++;
          stop = true;
        },
        shouldStop: () => stop,
        stopOnFailure: true,
      );

      expect(lookups, 2);
      expect(posts, 1);
      expect(items, hasLength(1));
      expect(items.single.reportNumber, 'SPP-15');
    });
  });

  group('StandaloneApiService 만족도 429', () {
    tearDown(() {
      StandaloneApiService.httpClientFactoryForTest = null;
    });

    test('warmUpSatisfaction 이 429 응답을 삼키지 않는다', () async {
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((_) async => http.Response('', 429));

      await expectLater(
        StandaloneApiService.warmUpSatisfaction(),
        throwsA(isA<OfficialRateLimitedException>()),
      );
    });

    test('RatingService 는 warmUp 429 를 예외 대신 실패 결과로 돌려준다', () async {
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((_) async => http.Response('', 429));

      final reports = [
        _report('SPP-WARM-1'),
        _report('SPP-WARM-2'),
        _report('SPP-WARM-3'),
      ];
      final items = await RatingService.submitStandaloneForTest(reports, 5, '');

      expect(items, hasLength(3));
      expect(
        items.map((item) => item.status),
        everyElement(RatingBatchItemStatus.failure),
      );
      expect(
        items.map((item) => item.message),
        everyElement(RatingService.rateLimitedNotAttemptedMessage),
      );
    });

    test('점수 조회 뒤 사유 팝업 429 도 중단으로 올린다', () async {
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((request) async {
            if (request.url.path.contains(
              '/statistics/satisfactionstatistics/score/',
            )) {
              return http.Response(
                jsonEncode({
                  'result': {'STSFDG_SCORE': 5, 'STSFDG_CAUSE': ''},
                }),
                200,
                headers: {'content-type': 'application/json'},
              );
            }
            if (request.url.path.contains('comptSatisfaction.html')) {
              return http.Response('', 429);
            }
            return http.Response('', 200);
          });

      await expectLater(
        StandaloneApiService.fetchSatisfaction('SPP-429', '01012345678'),
        throwsA(isA<OfficialRateLimitedException>()),
      );
    });
  });

  group('동기화 뒤 자동 별점 실행 시점', () {
    late Directory dir;
    late CommunityStore store;
    late Map<String, dynamic> item;
    late bool probe;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      dir = await Directory.systemTemp.createTemp('sr_auto_rating_sync_');
      await databaseFactory.setDatabasesPath(dir.path);
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      store = await CommunityStore.open(
        scopeRoot: '${dir.path}/community.db.scope',
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      SyncEngine.openCommunityStoreForTest = () async => store;
      SyncEngine.projectNamespaceForTest = 'auto-rating-fixture';
      SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
      SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
      await stampOwner(await LocalDbService.db);
      item = {
        'C_NO': '1',
        'STTEMNT_NO': 'SPP-2612-0000001',
        'C_A_TITLE': '(자동차·교통위반) 합성 신고',
        'C_NOW': 1,
        'C_DATE': '2026-12-01',
      };
      probe = true;
      StandaloneApiService.listForTest = (start, end) async {
        if (probe) {
          probe = false;
          return {
            'totalCnt': 1,
            'result': [item],
          };
        }
        return {
          'totalCnt': 1,
          'result': start == 1 ? [item] : <dynamic>[],
        };
      };
      StandaloneApiService.detailForTest = (id) async {
        final detail = {
          'C_NO': item['C_NO'],
          'STTEMNT_NO': item['STTEMNT_NO'],
          'C_A_TITLE': item['C_A_TITLE'],
          'C_NOW': item['C_NOW'],
          'C_DATE': item['C_DATE'],
          'C_A_CONTENTS': '합성 신고 내용',
        };
        return (result: detail, envelope: {'result': detail});
      };
    });

    tearDown(() async {
      AutoRatingService.resetForTest();
      StandaloneApiService.listForTest = null;
      StandaloneApiService.detailForTest = null;
      StandaloneApiService.httpClientFactoryForTest = null;
      SyncEngine.openCommunityStoreForTest = null;
      SyncEngine.projectNamespaceForTest = null;
      SyncEngine.retryFileForTest = null;
      SyncEngine.backfillForTest = null;
      await LocalDbService.closeDb();
      await CommunityStore.closeForTest(store.path);
      await dir.delete(recursive: true);
    });

    test('상세 저장 중 만족도 조회 429 는 동기화를 멈추고 다음 신고를 받지 않는다', () async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
        AppPrefsKeys.standalonePhoneNumber: '01011111111',
      });
      final items = [
        {
          'C_NO': '1',
          'STTEMNT_NO': 'SPP-2612-0000011',
          'C_A_TITLE': '(자동차·교통위반) 합성 신고',
          'C_NOW': 1,
          'C_DATE': '2026-12-01',
        },
        {
          'C_NO': '2',
          'STTEMNT_NO': 'SPP-2612-0000012',
          'C_A_TITLE': '(자동차·교통위반) 합성 신고',
          'C_NOW': 1,
          'C_DATE': '2026-12-01',
        },
      ];
      var probe = true;
      StandaloneApiService.listForTest = (start, end) async {
        if (probe) {
          probe = false;
          return {'totalCnt': 2, 'result': items};
        }
        return {'totalCnt': 2, 'result': start == 1 ? items : <dynamic>[]};
      };
      final detailCalls = <String>[];
      StandaloneApiService.detailForTest = (id) async {
        detailCalls.add(id);
        final source = items.firstWhere((item) => item['C_NO'] == id);
        final detail = {
          ...source,
          'C_A_CONTENTS': '합성 신고 내용',
          'STSFDG_SCORE': 5,
          'STSFDG_CAUSE': '',
        };
        return (result: detail, envelope: {'result': detail});
      };
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((_) async => http.Response('', 429));
      final logs = <String>[];
      final subscription = SyncEngine.events.listen(
        (event) => logs.add(event.message),
      );
      addTearDown(subscription.cancel);

      final result = await SyncEngine.start(sharing: personalOnlyInTest);
      await Future<void>.delayed(Duration.zero);

      expect(result.failed, isTrue);
      expect(result.httpStatuses, contains(429));
      expect(detailCalls, ['1'], reason: '429 뒤 다음 신고를 받지 않는다');
      expect(result.errorMessage, contains('(429)'));
      expect(result.errorMessage, contains('요청이 많'));
      expect(logs.join('\n'), contains('(429)'));
    });

    test('직접 동기화(runAutoRating: true)에서만 자동 별점을 실행한다', () async {
      await _saveConfig(
        const AutoRatingConfig(
          enabled: true,
          rules: [
            AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
          ],
        ),
      );
      AutoRatingService.reportPageLoaderForTest =
          ({required page, required pageSize}) async => (
            reports: page == 0 ? [_report('SPP-SYNC-1')] : <Report>[],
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
            return _result(selectedReports, successes: selectedReports.length);
          };

      final direct = await SyncEngine.start(
        sharing: personalOnlyInTest,
        runAutoRating: true,
      );
      await Future<void>.delayed(Duration.zero);

      expect(direct.failed, isFalse, reason: direct.errorMessage);
      expect(submits, 1);
      expect(AutoRatingService.lastSummary.value?.sent, 1);

      final background = await SyncEngine.start(sharing: personalOnlyInTest);
      await Future<void>.delayed(Duration.zero);

      expect(background.failed, isFalse, reason: background.errorMessage);
      expect(submits, 1, reason: '기본값(false)은 백그라운드 동기화다');
    });
  });

  group('AutoRatingService.loadDistinctManagers', () {
    late Directory dir;

    setUpAll(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      dir = Directory.systemTemp.createTempSync('sr_auto_rating_');
      await databaseFactory.setDatabasesPath(dir.path);
    });

    tearDownAll(() async {
      await LocalDbService.closeDb();
      dir.deleteSync(recursive: true);
    });

    test('공백을 정리하고 빈 값·미지정을 빼고 가나다 정렬한다', () async {
      SharedPreferences.setMockInitialValues({});
      await LocalDbService.closeDb();
      await deleteDatabase(await LocalDbService.getDbPath());
      for (var i = 0; i < 5; i++) {
        await LocalDbService.upsertReport(
          _report(
            'SPP-M$i',
            manager: switch (i) {
              0 => ' 김담당 ',
              1 => '이담당',
              2 => '미지정',
              3 => '',
              _ => '김담당',
            },
          ),
          'traffic',
          '자동차·교통위반-신호위반',
        );
      }

      expect(await AutoRatingService.loadDistinctManagers(), ['김담당', '이담당']);
    });
  });
}
