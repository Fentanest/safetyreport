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
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';

class _Provider extends ReportProvider {
  _Provider({required this.demo});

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

Report _report(String number) => Report(
  id: number,
  reportNumber: number,
  name: '자동 별점 신고',
  date: '2026-12-01',
  responseDate: '2026-12-02',
  agency: '테스트 기관',
  manager: '김담당',
  status: '수용',
  result: '수용',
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

RatingBatchResult _success(Report report) => RatingBatchResult(
  id: 'test',
  timestamp: '',
  mode: 'standalone',
  score: 5,
  requestedCount: 1,
  eligibleCount: 1,
  items: [
    RatingBatchItem(
      reportNumber: report.reportNumber,
      name: report.name,
      status: RatingBatchItemStatus.success,
      message: '5점 별점을 보냈어요.',
    ),
  ],
);

Future<void> _pumpCrawl(WidgetTester tester, _Provider provider) async {
  await tester.binding.setSurfaceSize(const Size(500, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ChangeNotifierProvider<ReportProvider>.value(
      value: provider,
      child: MaterialApp(theme: AppTheme.light(), home: const CrawlScreen()),
    ),
  );
  await pumpUntil(
    tester,
    () =>
        find.byKey(const Key('crawl-auto-rating-submit')).evaluate().isNotEmpty,
    reason: '동기화 화면이 그려진다',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late _Provider provider;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_crawl_auto_rating_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    AutoRatingService.resetForTest();
  });

  tearDown(() {
    AutoRatingService.resetForTest();
    provider.dispose();
  });

  testWidgets('「자동 별점 제출하기」로 결과 요약을 보여 준다', (tester) async {
    const config = AutoRatingConfig(
      enabled: true,
      rules: [
        AutoRatingRule(disposition: AutoRatingDisposition.fine, score: 5),
      ],
    );
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      AppPrefsKeys.autoRatingConfig: jsonEncode(config.toJson()),
    });
    final target = _report('SPP-CRAWL-1');
    var submits = 0;
    AutoRatingService.reportPageLoaderForTest =
        ({required page, required pageSize}) async =>
            (reports: page == 0 ? [target] : <Report>[], total: 1);
    AutoRatingService.submitForTest =
        ({
          required appMode,
          required selectedReports,
          required score,
          required isStandaloneDemo,
          required stopOnFailure,
        }) async {
          submits++;
          return _success(selectedReports.single);
        };
    provider = _Provider(demo: false);
    await _pumpCrawl(tester, provider);

    final button = find.byKey(const Key('crawl-auto-rating-submit'));
    expect(button, findsOneWidget);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await pumpUntil(
      tester,
      () => find.text('자동 별점: 1건 보냈어요.').evaluate().isNotEmpty,
      reason: '자동 별점 결과가 보인다',
    );

    expect(submits, 1);
    expect(provider.refreshCount, 1);
    expect(find.byKey(const Key('crawl-auto-rating-summary')), findsOneWidget);
    expect(find.text('자동 별점: 1건 보냈어요.'), findsWidgets);
  });

  testWidgets('데모 모드에서는 「자동 별점 제출하기」가 비활성이다', (tester) async {
    provider = _Provider(demo: true);
    await _pumpCrawl(tester, provider);

    final button = tester.widget<OutlinedButton>(
      find.byKey(const Key('crawl-auto-rating-submit')),
    );
    expect(button.onPressed, isNull);
  });
}
