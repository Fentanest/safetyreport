import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart'
    show OfficialRateLimitedException;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/sync_status_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/pump_until.dart';

const _previous = '2000-01-02T03:04:05.000';
const _previousInDashboard = '마지막 동기화 2000-01-02 03:04';
const _previousInSync = '1/2 03:04';
const _reportId = 'SYNC-CLOCK-1';

Finder _dashboardText(String text, {bool skipOffstage = true}) =>
    find.descendant(
      of: find.byType(SyncStatusCard, skipOffstage: skipOffstage),
      matching: find.text(text, skipOffstage: skipOffstage),
      skipOffstage: skipOffstage,
    );

Finder _syncTime(String text) => find.descendant(
  of: find.ancestor(of: find.text('마지막 동기화'), matching: find.byType(Card)),
  matching: find.text(text),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory directory;
  late CommunityStore store;
  late ReportProvider provider;
  late List<SyncEvent> events;
  late StreamSubscription<SyncEvent> subscription;
  late Completer<void> allowDetailResponse;
  late List<String> detailRequests;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    directory = await Directory.systemTemp.createTemp('sr-sync-clock-');
    await databaseFactory.setDatabasesPath(directory.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'fixture',
    });
    store = await CommunityStore.open(
      path: '${directory.path}/$communityStoreFileName',
      scopeRoot: '${directory.path}/community.scope',
      factory: databaseFactoryFfi,
    );
    await stampOwner(await LocalDbService.db);
    await LocalDbService.setMeta('last_sync', _previous);
    provider = ReportProvider();
    await provider.init();

    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'sync-clock-fixture';
    SyncEngine.retryFileForTest = File('${directory.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    SyncEngine.beginOperation();
    events = [];
    subscription = SyncEngine.events.listen(events.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeCallRouter.channel, (call) async {
          if (call.method == 'startSyncFgs' || call.method == 'stopSyncFgs') {
            return true;
          }
          return null;
        });

    allowDetailResponse = Completer<void>();
    detailRequests = [];
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': 1,
      'result': [
        {'C_NO': _reportId, 'C_NOW': 0},
      ],
    };
    StandaloneApiService.detailForTest = (id) async {
      detailRequests.add(id);
      await allowDetailResponse.future;
      if (StandaloneApiService.abortWait?.call() == true) {
        // The real official request gate uses this exception on a stop.
        throw const OfficialRateLimitedException();
      }
      final detail = <String, dynamic>{
        'C_NO': id,
        'STTEMNT_NO': 'SPP-2609-0012345',
        'C_TITLE': '합성 신고',
        'C_NOW': 0,
        'C_DATE': '2026-09-01',
        'C_CONTENT': '합성 내용',
      };
      return (result: detail, envelope: {'result': detail});
    };
  });

  tearDown(() async {
    if (!allowDetailResponse.isCompleted) allowDetailResponse.complete();
    await subscription.cancel();
    provider.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeCallRouter.channel, null);
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  });

  Future<State<DashboardScreen>> openSyncScreen(WidgetTester tester) async {
    expect(provider.appMode, AppMode.standalone);
    await tester.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const DashboardScreen(),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () => _dashboardText(_previousInDashboard).evaluate().isNotEmpty,
      reason: 'the dashboard to display the previous SQLite timestamp',
    );
    expect(_dashboardText(_previousInDashboard), findsOneWidget);
    final dashboard = tester.state<State<DashboardScreen>>(
      find.byType(DashboardScreen),
    );
    final routeButton = _dashboardText('동기화 화면');
    await tester.ensureVisible(routeButton);
    await tester.tap(routeButton);
    await pumpUntil(
      tester,
      () => _syncTime(_previousInSync).evaluate().isNotEmpty,
      reason: 'the sync screen to display the previous SQLite timestamp',
    );
    expect(_syncTime(_previousInSync), findsOneWidget);
    return dashboard;
  }

  Future<void> startAndWaitForDetail(WidgetTester tester) async {
    final start = find.widgetWithText(FilledButton, '동기화');
    expect(start, findsOneWidget);
    await tester.runAsync(() => tester.tap(start));
    await pumpUntil(
      tester,
      () => detailRequests.isNotEmpty,
      reason: 'the manual sync engine to reach the detail request',
    );
    expect(detailRequests, [_reportId]);
    expect(SyncEngine.isRunning, isTrue);
    expect(provider.isSyncing, isTrue);
    expect(find.byTooltip('동기화 중지'), findsOneWidget);
    expect(_dashboardText('동기화 진행 중…', skipOffstage: false), findsOneWidget);
    expect(
      await tester.runAsync(() => LocalDbService.getMeta('last_sync')),
      _previous,
    );
  }

  Future<void> waitForTerminal(
    WidgetTester tester, {
    required String message,
  }) async {
    await pumpUntil(
      tester,
      () =>
          !SyncEngine.isRunning &&
          !provider.isSyncing &&
          events.any((event) => event.type == SyncEventType.done),
      reason: 'the engine to emit its terminal event and become idle',
    );
    final done = events.singleWhere((event) => event.type == SyncEventType.done);
    expect(done.message, message);
    expect(events.where((event) => event.type == SyncEventType.error), isEmpty);
    expect(find.byTooltip('동기화 중지'), findsNothing);
  }

  Future<void> expectDashboardTime(
    WidgetTester tester,
    State<DashboardScreen> dashboard,
    String text,
  ) async {
    await tester.binding.handlePopRoute();
    await pumpUntil(
      tester,
      () => _dashboardText(text).evaluate().isNotEmpty,
      reason: 'the same dashboard to display "$text"',
    );
    expect(tester.state(find.byType(DashboardScreen)), same(dashboard));
    expect(_dashboardText(text), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('manual completion displays the newly saved time on both screens', (
    tester,
  ) async {
    final dashboard = await openSyncScreen(tester);
    final startTime = DateTime.now();
    await startAndWaitForDetail(tester);
    allowDetailResponse.complete();
    await waitForTerminal(tester, message: '동기화를 마쳤어요: 1건 저장');
    expect(
      await tester.runAsync(() => LocalDbService.getReport(_reportId)),
      isNotNull,
    );
    final saved = await tester.runAsync(
      () => LocalDbService.getMeta('last_sync'),
    );
    expect(saved, isNotNull);
    expect(saved, isNot(_previous));
    final savedTime = DateTime.parse(saved!).toLocal();
    expect(savedTime.isBefore(startTime), isFalse);
    expect(savedTime.isAfter(DateTime.now()), isFalse);
    await pumpUntil(
      tester,
      () => _syncTime('방금 전').evaluate().isNotEmpty,
      reason: 'the sync screen to reload the newly saved timestamp',
    );
    expect(
      DateTime.now().difference(savedTime),
      lessThan(const Duration(minutes: 1)),
    );
    expect(_syncTime('방금 전'), findsOneWidget);
    expect(_syncTime(_previousInSync), findsNothing);

    final display = DateFormat('yyyy-MM-dd HH:mm').format(savedTime);
    await expectDashboardTime(tester, dashboard, '마지막 동기화 $display');
  });

  testWidgets('manual stop keeps the previous time on both screens', (
    tester,
  ) async {
    final dashboard = await openSyncScreen(tester);
    await startAndWaitForDetail(tester);
    await tester.tap(find.byTooltip('동기화 중지'));
    expect(SyncEngine.stopRequested, isTrue);
    allowDetailResponse.complete();
    await waitForTerminal(tester, message: '동기화를 멈췄어요: 0건 저장');
    expect(
      events.map((event) => event.message),
      contains('[주의] 중간에 멈춰서 마지막 동기화 시각은 바꾸지 않았어요.'),
    );
    expect(
      await tester.runAsync(() => LocalDbService.getMeta('last_sync')),
      _previous,
    );
    expect(_syncTime(_previousInSync), findsOneWidget);
    expect(_syncTime('방금 전'), findsNothing);

    await expectDashboardTime(tester, dashboard, _previousInDashboard);
  });
}
