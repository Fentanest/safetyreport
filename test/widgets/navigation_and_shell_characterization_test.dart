import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/rating_batch_result.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/client_retirement_screen.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/screens/file_manager_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/pending_changes_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/widgets/selection_action_bar.dart';
import 'package:safetyreport/widgets/sr_tab_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';

const _permChannel = MethodChannel('com.fentanest.mysafetyreport/permissions');

class _DemoProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => true;
  @override
  bool get isConfigured => false;
  @override
  bool get isLoading => false;
  @override
  Future<void> refreshAll() async {}
  @override
  Future<void> fetchSummary() async {}
}

class _StubGate extends CommunityGate {
  _StubGate() : super(configStatus: () => 'ok');

  final bool enter = true;

  @override
  GateState get state => GateState(state: enter ? 'ok' : 'blocked', canEnter: enter);
  @override
  bool get canEnter => enter;
  @override
  bool get canBrowse => enter;
  @override
  bool get isChecked => true;
  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
  @override
  void startPolling() {}
}

class _ServerConfiguredProvider extends _DemoProvider {
  @override
  bool get isInitialized => true;
  @override
  AppMode get appMode => AppMode.server;
  @override
  bool get isStandaloneDemo => false;
  @override
  bool get isConfigured => true;
  @override
  String get baseUrl => 'http://127.0.0.1:9';
  @override
  String get apiKey => 'fixture-key';
  @override
  bool get isLoading => false;
}

class _RatingProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Set<String> get watchlistNumbers => <String>{};
  @override
  bool get ratingCauseSupported => false;
  @override
  Future<void> refreshAll() async {}

  @override
  Future<RatingBatchResult> submitRatings(
    List<Report> reports, {
    required int score,
    String cause = '',
  }) async => RatingBatchResult(
    id: 'rating-fixture',
    timestamp: '2026-09-22 08:10:00',
    mode: 'server',
    score: score,
    requestedCount: reports.length,
    eligibleCount: reports.length,
    items: [
      for (final report in reports)
        RatingBatchItem(
          reportNumber: report.reportNumber,
          name: report.name,
          status: RatingBatchItemStatus.success,
          message: '완료',
        ),
    ],
  );
}

class _ResetProvider extends _ServerConfiguredProvider {
  int calls = 0;

  @override
  Future<void> resetConfig() async {
    calls++;
  }
}

Report _report(String id) => Report(
  id: id,
  reportNumber: 'SPP-2609-$id',
  name: '내비게이션 시험 신고 $id',
  date: '2026-09-01',
  responseDate: '',
  agency: '예시 기관',
  manager: '',
  status: '처리중',
  result: '',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '12가3456',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<MethodCall> nativeCalls;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr-rbase6-nav-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.db;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    nativeCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_permChannel, (call) async {
          nativeCalls.add(call);
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_permChannel, null);
  });

  tearDownAll(() async {
    try {
      await LocalDbService.closeDb().timeout(
        const Duration(seconds: 3),
        onTimeout: () {},
      );
    } catch (_) {}
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<GlobalKey> pumpMain(WidgetTester tester) async {
    final key = GlobalKey();
    final provider = _DemoProvider();
    final gate = _StubGate();
    addTearDown(provider.dispose);
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: MaterialApp(home: MainNavigationScreen(key: key)),
      ),
    );
    await tester.pump();
    return key;
  }

  NativeNavTarget target(GlobalKey key) => key.currentState! as NativeNavTarget;

  testWidgets('하단 5탭 순서와 하위 탭 이름, 옛 5·6 진입 경로를 지킨다', (tester) async {
    final key = await pumpMain(tester);
    final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(nav.destinations, hasLength(5));
    expect(
      [for (final d in nav.destinations) (d as NavigationDestination).label],
      ['대시보드', '신고내역', '신고관리', '통계', '알림'],
    );

    await tester.tap(find.text('신고내역'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<SrTabBar>(find.byType(SrTabBar).first).labels,
      ['교통위반', '주정차', '안전신고', '생활불편', '기타', '중복차량'],
    );

    await tester.tap(find.text('신고관리'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<SrTabBar>(find.byType(SrTabBar).first).labels,
      ['별점', '감시 목록', '중복 신고', '데이터 수정'],
    );

    await tester.tap(find.text('알림'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester.widget<SrTabBar>(find.byType(SrTabBar).first).labels,
      ['동기화 현황', '신고 결과', '별점 주기'],
    );

    await target(key).handleNativeNavigation(const NativeNavRequest(tab: 6));
    await pumpUntil(
      tester,
      () => find.text('데이터 동기화').evaluate().isNotEmpty,
      reason: '동기화 화면',
    );
    expect(find.byType(CrawlScreen), findsOneWidget);
    expect(find.text('동기화'), findsWidgets);
    expect(find.text('크롤링'), findsNothing);
    expect(find.text('크롤링 현황'), findsNothing);
    Navigator.of(tester.element(find.byType(CrawlScreen))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await target(key).handleNativeNavigation(const NativeNavRequest(tab: 5));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(FileManagerScreen), findsOneWidget);
    Navigator.of(tester.element(find.byType(FileManagerScreen))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    final quick = target(key).handleNativeNavigation(
      const NativeNavRequest(tab: 6, eventType: 'quick_crawl'),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(CrawlScreen).evaluate().isNotEmpty) break;
    }
    expect(find.byType(CrawlScreen), findsOneWidget);
    await quick;
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 12));
  });

  testWidgets('복귀 때 쌓인 변경은 변경 결과 시트로 보인다', (tester) async {
    await PendingChangesStore.append([
      {
        'notification_kind': 'report',
        'change_type': ChangeType.statusChanged,
        '신고번호': 'SPP-2609-0000777',
        '신고명': '변경 결과 시험 신고',
        '처리상태': '수용',
        '답변일': '2026-09-22',
      },
    ]);
    await pumpMain(tester);
    await pumpUntil(
      tester,
      () => find.text('변경 결과 1건').evaluate().isNotEmpty,
      reason: '변경 결과 시트',
    );
    expect(find.text('처리변경'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('선택 막대 버튼 순서와 별점 완료 알림 인자를 지킨다', (tester) async {
    final provider = _RatingProvider();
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
              selectedReports: [_report('0001')],
              onCancel: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final labels = ['번호 복사', '동기화', '별점 주기', '감시 추가'];
    final xs = [
      for (final label in labels) tester.getCenter(find.text(label)).dx,
    ];
    expect(xs, orderedEquals([...xs]..sort()));
    expect(xs.toSet(), hasLength(labels.length));

    await tester.tap(find.text('별점 주기'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('5점'), warnIfMissed: false);
    await tester.pump();
    await tester.tap(find.text('확인'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    final notifications = nativeCalls
        .where((call) => call.method == 'showNotification')
        .toList();
    expect(notifications, hasLength(1));
    final args = Map<String, dynamic>.from(notifications.single.arguments as Map);
    expect(args['title'], '⭐ 별점 5점 처리 완료');
    expect(args['body'], '성공 1건, 건너뜀 0건, 실패 0건');
    expect(args['nav_tab'], 4);
    expect(args['nav_subtab'], 2);
    expect(args['event_type'], 'rating_result');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('저장된 Client 설정으로 시작하면 Standalone 전환 화면을 보인다', (tester) async {
    final provider = _ServerConfiguredProvider();
    final gate = _StubGate();
    addTearDown(provider.dispose);
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: const SafetyReportApp(),
      ),
    );
    await pumpUntil(
      tester,
      () => find.byType(ClientRetirementScreen).evaluate().isNotEmpty,
      reason: 'Client 전환 화면',
    );
    expect(find.text('이 휴대폰에서 직접 쓰기로 바꾸기'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '확인'), findsOneWidget);
  });

  testWidgets('전환 확인은 예전 Client 설정을 지운다', (tester) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.pcRestoreHintPending: true,
    });
    final provider = _ResetProvider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: ClientRetirementScreen()),
      ),
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '확인'));
    await pumpUntil(
      tester,
      () => provider.calls == 1,
      reason: 'resetConfig 호출',
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(AppPrefsKeys.pcRestoreHintPending), isFalse);
  });

  test('resetConfig 는 예전 Client 설정을 지운다', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'server',
      AppPrefsKeys.baseUrl: 'http://127.0.0.1:9',
      AppPrefsKeys.apiKey: 'fixture-key',
    });
    FlutterSecureStorage.setMockInitialValues({});
    final provider = ReportProvider();
    addTearDown(provider.dispose);
    await provider.init();
    expect(provider.appMode, AppMode.server);
    expect(provider.isConfigured, isTrue);

    await provider.resetConfig();

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey(AppPrefsKeys.appMode), isFalse);
    expect(prefs.getString(AppPrefsKeys.baseUrl), isNull);
    expect(prefs.getString(AppPrefsKeys.apiKey), isNull);
    expect(provider.isConfigured, isFalse);
    expect(provider.baseUrl, isEmpty);
    expect(provider.apiKey, isEmpty);
  });
}
