import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/services/auto_rating_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';

class _Provider extends ReportProvider {
  _Provider({required this.demo});

  final bool demo;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get isStandaloneDemo => demo;
}

Future<void> _pumpCrawl(
  WidgetTester tester,
  _Provider provider, {
  CrawlScreen screen = const CrawlScreen(),
}) async {
  await tester.binding.setSurfaceSize(const Size(500, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ChangeNotifierProvider<ReportProvider>.value(
      value: provider,
      child: MaterialApp(theme: AppTheme.light(), home: screen),
    ),
  );
  await pumpUntil(
    tester,
    () => find.widgetWithText(FilledButton, '동기화').evaluate().isNotEmpty,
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

  testWidgets('동기화 화면에는 일괄 제출 버튼 없이 최근 결과만 보여 준다', (tester) async {
    provider = _Provider(demo: false);
    AutoRatingService.lastSummary.value = const AutoRatingRunSummary(sent: 1);
    await _pumpCrawl(tester, provider);

    expect(find.byKey(const Key('crawl-auto-rating-submit')), findsNothing);
    expect(find.text('자동 별점 제출하기'), findsNothing);
    expect(find.byKey(const Key('crawl-auto-rating-summary')), findsOneWidget);
    expect(find.text('자동 별점: 1건 보냈어요.'), findsOneWidget);
  });

  testWidgets('직접 동기화는 runAutoRating: true 를 엔진에 전달한다', (tester) async {
    provider = _Provider(demo: false);
    bool? seenRunAutoRating;
    bool? seenDemo;
    await _pumpCrawl(
      tester,
      provider,
      screen: CrawlScreen(
        startSyncWithAutoRating:
            ({
              required bool fullSync,
              required sharing,
              bool readAllFinished = false,
              bool runAutoRating = false,
              bool isStandaloneDemo = false,
            }) async {
              seenRunAutoRating = runAutoRating;
              seenDemo = isStandaloneDemo;
              return const SyncRunResult(done: 0, errors: 0, started: true);
            },
      ),
    );

    await tester.tap(find.widgetWithText(FilledButton, '동기화'));
    await pumpUntil(
      tester,
      () => seenRunAutoRating != null,
      reason: '직접 동기화가 엔진에 전달된다',
    );

    expect(seenRunAutoRating, isTrue);
    expect(seenDemo, isFalse);
  });
}
