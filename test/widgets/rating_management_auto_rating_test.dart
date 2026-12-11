import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/auto_rating_config.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/rating_management_panel.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';

class _Provider extends ReportProvider {
  _Provider({this.demo = false});

  final bool demo;
  int refreshCount = 0;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get isStandaloneDemo => demo;

  @override
  Future<void> refreshAll() async {
    refreshCount++;
  }
}

Report _report(
  String number, {
  required String manager,
  String fineInfo = '과태료',
  int? rating,
}) => Report(
  id: number,
  reportNumber: number,
  name: '신고$number',
  date: '2026-12-01',
  responseDate: '2026-12-02',
  agency: '테스트 기관',
  manager: manager,
  status: '수용',
  result: '수용',
  fineInfo: fineInfo,
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  pollStatus: '참여 가능',
  rating: rating,
);

void _mockConfig(List<AutoRatingRule> rules) {
  SharedPreferences.setMockInitialValues({
    'appMode': 'standalone',
    AppPrefsKeys.autoRatingConfig: jsonEncode(
      AutoRatingConfig(enabled: true, rules: rules).toJson(),
    ),
  });
}

Future<void> _seed() async {
  await LocalDbService.closeDb();
  await deleteDatabase(await LocalDbService.getDbPath());
  final reports = [
    _report('A', manager: '김담당'),
    _report('B', manager: '김담당'),
    _report('C', manager: '이담당', fineInfo: '경고'),
    _report('D', manager: '박담당', fineInfo: '경고'),
    _report('E', manager: '김담당', rating: 5),
  ];
  for (final report in reports) {
    await LocalDbService.upsertReport(report, 'traffic', '자동차·교통위반-신호위반');
  }
}

Future<void> _pumpPanel(WidgetTester tester, _Provider provider) async {
  await tester.binding.setSurfaceSize(const Size(500, 1100));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ChangeNotifierProvider<ReportProvider>.value(
      value: provider,
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const Scaffold(body: RatingManagementPanel()),
      ),
    ),
  );
  await pumpUntil(
    tester,
    () => find.text('신고A').evaluate().isNotEmpty,
    reason: '별점 탭 목록이 그려진다',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late _Provider provider;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_rating_panel_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
    await _seed();
    AutoRatingService.resetForTest();
  });

  tearDown(() {
    AutoRatingService.resetForTest();
    provider.dispose();
  });

  testWidgets('점수별 건수와 건너뜀을 확인하고 취소하면 0건 제출한다', (tester) async {
    _mockConfig(const [
      AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
      AutoRatingRule(
        manager: '이담당',
        disposition: AutoRatingDisposition.warning,
        score: 4,
      ),
    ]);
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
          return _success(selectedReports, score);
        };
    provider = _Provider();
    await _pumpPanel(tester, provider);

    await tester.tap(find.byKey(const ValueKey('rating-apply-auto-rules')));
    await pumpUntil(
      tester,
      () => find.text('취소').evaluate().isNotEmpty,
      reason: '확인 창이 열린다',
    );

    expect(
      find.text('규칙대로 별점을 보낼까요?\n5점 2건, 4점 1건, 규칙에 맞지 않아 건너뜀 1건'),
      findsOneWidget,
    );
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();

    expect(submits, 0);
  });

  testWidgets('보내면 확인 창의 점수별 대상만 그대로 제출한다', (tester) async {
    _mockConfig(const [
      AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
      AutoRatingRule(
        manager: '이담당',
        disposition: AutoRatingDisposition.warning,
        score: 4,
      ),
    ]);
    final submitted = <String, List<String>>{};
    AutoRatingService.submitForTest =
        ({
          required appMode,
          required selectedReports,
          required score,
          required isStandaloneDemo,
          required stopOnFailure,
        }) async {
          submitted['$score'] = selectedReports
              .map((report) => report.reportNumber)
              .toList();
          return _success(selectedReports, score);
        };
    provider = _Provider();
    await _pumpPanel(tester, provider);

    await tester.tap(find.byKey(const ValueKey('rating-apply-auto-rules')));
    await pumpUntil(
      tester,
      () => find.text('보내기').evaluate().isNotEmpty,
      reason: '확인 창이 열린다',
    );
    await tester.tap(find.text('보내기'));
    await pumpUntil(
      tester,
      () => submitted.length == 2,
      reason: '두 점수 묶음이 제출된다',
    );

    expect(submitted['5'], unorderedEquals(['A', 'B']));
    expect(submitted['4'], ['C']);
    expect(provider.refreshCount, 1);
  });

  testWidgets('선택 모드에서는 고른 신고에만 규칙을 적용한다', (tester) async {
    _mockConfig(const [
      AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
    ]);
    final submitted = <String>[];
    AutoRatingService.submitForTest =
        ({
          required appMode,
          required selectedReports,
          required score,
          required isStandaloneDemo,
          required stopOnFailure,
        }) async {
          submitted.addAll(
            selectedReports.map((report) => report.reportNumber),
          );
          return _success(selectedReports, score);
        };
    provider = _Provider();
    await _pumpPanel(tester, provider);

    await tester.longPress(find.text('신고A'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rating-apply-auto-rules')));
    await pumpUntil(
      tester,
      () => find.text('보내기').evaluate().isNotEmpty,
      reason: '선택 확인 창이 열린다',
    );
    expect(find.text('규칙대로 별점을 보낼까요?\n5점 1건'), findsOneWidget);
    await tester.tap(find.text('보내기'));
    await pumpUntil(tester, () => submitted.isNotEmpty, reason: '선택한 신고를 제출한다');

    expect(submitted, ['A']);
  });

  testWidgets('규칙에 맞는 신고가 없으면 규칙 설정 바로가기를 보여 준다', (tester) async {
    _mockConfig(const []);
    provider = _Provider();
    await _pumpPanel(tester, provider);

    await tester.tap(find.byKey(const ValueKey('rating-apply-auto-rules')));
    await pumpUntil(
      tester,
      () => find.text('규칙 설정').evaluate().isNotEmpty,
      reason: '규칙 없음 안내가 열린다',
    );

    expect(find.text('규칙에 맞는 신고가 없어요.'), findsOneWidget);
    expect(find.text('규칙 설정'), findsOneWidget);
    expect(find.text('닫기'), findsOneWidget);
  });

  testWidgets('데모 모드에서는 규칙 실행 버튼이 비활성이다', (tester) async {
    _mockConfig(const [
      AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
    ]);
    provider = _Provider(demo: true);
    await _pumpPanel(tester, provider);

    final button = tester.widget<OutlinedButton>(
      find.byKey(const ValueKey('rating-apply-auto-rules')),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('계획 계산 예외는 쉬운 말로 안내한다', (tester) async {
    _mockConfig(const [
      AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
    ]);
    AutoRatingService.reportPageLoaderForTest =
        ({required page, required pageSize}) async {
          throw Exception('boom');
        };
    provider = _Provider();
    await _pumpPanel(tester, provider);

    await tester.tap(find.byKey(const ValueKey('rating-apply-auto-rules')));
    await pumpUntil(
      tester,
      () => find.text('자동 별점을 실행하는 중에 문제가 생겼어요').evaluate().isNotEmpty,
      reason: '예외 안내가 보인다',
    );

    expect(find.text('자동 별점을 실행하는 중에 문제가 생겼어요'), findsOneWidget);
    expect(find.textContaining('boom'), findsNothing);
  });
}

RatingBatchResult _success(List<Report> reports, int score) =>
    RatingBatchResult(
      id: 'test',
      timestamp: '',
      mode: 'standalone',
      score: score,
      requestedCount: reports.length,
      eligibleCount: reports.length,
      items: [
        for (final report in reports)
          RatingBatchItem(
            reportNumber: report.reportNumber,
            name: report.name,
            status: RatingBatchItemStatus.success,
            message: '$score점 별점을 보냈어요.',
          ),
      ],
    );
