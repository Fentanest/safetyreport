// 미공유 둘러보기 상태의 홈 진입: 다시 불러오기(개인 기능) 안내·실행이
// 공유 여부와 무관하게 도달한다. 수정 전에는 이 상태가 _PostGateFlow를
// 건너뛰고 bare MainNavigationScreen으로 가서, 다시 불러오기가 필요해도
// 안내·카드가 없고 일반 동기화만 막혔다.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/models/report_sort.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/rebuild_progress_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 메모리 상태기계(ffi zone 분리 — 상태기계 자체는 community 시험에서 검증).
class _MemRebuild extends CommunityRebuild {
  _MemRebuild(CommunityStore store)
    : acknowledged = false,
      super(
        store: store,
        localDatasetId: () async => 'ds',
        sourceNamespace: () async => 'ns',
        gateFresh: () async => false,
      );

  bool acknowledged;
  int acks = 0;
  final starts = <String>[];
  Completer<bool>? running;
  String memState = RebuildStates.required;
  bool memExecuting = false;
  bool hasJob = false;

  @override
  String get state => memState;
  @override
  bool get isExecuting => memExecuting;
  @override
  Map<String, Object?>? get job => hasJob
      ? {'run_id': 'run-1', 'state': memState, 'list_complete': 0}
      : null;
  @override
  Map<String, int> counts() => const {};

  @override
  Future<bool> guideAcknowledged() async => acknowledged;
  @override
  Future<void> acknowledgeGuide() async {
    acks++;
    acknowledged = true;
  }

  @override
  Future<void> load() async {}
  @override
  Future<void> refresh() async {}
  @override
  Future<bool> required() async => true;

  @override
  Future<bool> start({required String confirmedBy}) {
    starts.add(confirmedBy);
    hasJob = true;
    memExecuting = true;
    memState = RebuildStates.running;
    notifyListeners();
    running = Completer<bool>();
    return running!.future;
  }
}

/// 네트워크·DB 없이 빈 목록만.
class _QuietProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => false;

  @override
  Future<void> fetchSummary() async {}
  @override
  Future<void> fetchWatchlistNumbers() async {}
  @override
  Future<void> fetchAppConfig() async {}
  @override
  Future<void> fetchDuplicateReports() async {}
  @override
  Future<void> ensureCategoryReportsLoaded({bool forceRefresh = false}) async {}
  @override
  Future<bool> supportsServerSearch({bool Function()? isCancelled}) async =>
      false;
  @override
  Future<({List<Report> reports, int total})> readReportPage({
    String category = 'all',
    String scope = '',
    String? metric,
    String? missingAddress,
    String? answerYear,
    ReportFilter filter = const ReportFilter(),
    int page = 0,
    int pageSize = 200,
    bool Function()? isCancelled,
    bool excludeWithdraw = false,
    bool useRepresentativeRecords = false,
    ReportSort sort = ReportSort.defaults,
    bool groupPage = false,
    bool compact = false,
  }) async => (reports: const <Report>[], total: 0);
}

/// 공유하지 않지만 둘러볼 수 있는 게이트(공식 계정·주인·DB 범위만 통과).
class _UnsharedGate extends CommunityGate {
  _UnsharedGate() : super(configStatus: () => 'ok');

  @override
  bool get canEnter => false;
  @override
  bool get canBrowse => true;
  @override
  bool get isChecked => true;

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;

  @override
  void startPolling() {}
}

const _perm = MethodChannel('com.fentanest.mysafetyreport/permissions');

void main() {
  sqfliteFfiInit();
  late Directory tmp;
  late CommunityStore store;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('unshared_flow_test');
    store = await CommunityStore.open(
      scopeRoot: '${tmp.path}/community.db.scope',
      path: '${tmp.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });
  tearDownAll(() async {
    await CommunityStore.closeForTest('${tmp.path}/community.db');
    await tmp.delete(recursive: true);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_perm, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(_perm, null));
  });

  Future<void> pumpFlow(
    WidgetTester tester, {
    required Future<CommunityRebuild?> Function() prepare,
    required StandaloneRebuildRunner runner,
  }) async {
    final provider = _QuietProvider();
    addTearDown(provider.dispose);
    final gate = _UnsharedGate();
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: UnsharedRebuildFlow(prepare: prepare, runner: runner),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  testWidgets('rebuild needed: guide first, never a bare main', (tester) async {
    final rebuild = _MemRebuild(store);
    final runner = StandaloneRebuildRunner();
    addTearDown(runner.dispose);
    await pumpFlow(
      tester,
      prepare: () async => rebuild,
      runner: runner,
    );
    await tester.pump();
    expect(find.byType(StandaloneRebuildGuideScreen), findsOneWidget);
    expect(find.byType(MainNavigationScreen), findsNothing);
    // 새 문구를 만들지 않는다 — 기존 안내·사과 문구 그대로.
    expect(
      tester.widget<Text>(find.byKey(const Key('rebuildGuideText'))).data,
      communityRebuildGuideText,
    );
    expect(
      tester.widget<Text>(find.byKey(const Key('rebuildApologyText'))).data,
      communityRebuildStandaloneApologyText,
    );
  });

  testWidgets('no rebuild needed: straight to main', (tester) async {
    final runner = StandaloneRebuildRunner();
    addTearDown(runner.dispose);
    await pumpFlow(tester, prepare: () async => null, runner: runner);
    await tester.pump();
    expect(find.byType(StandaloneRebuildGuideScreen), findsNothing);
    expect(find.byType(MainNavigationScreen), findsOneWidget);
  });

  testWidgets('confirm: main with an attached running job', (tester) async {
    final rebuild = _MemRebuild(store);
    final runner = StandaloneRebuildRunner();
    addTearDown(runner.dispose);
    await pumpFlow(
      tester,
      prepare: () async => rebuild,
      runner: runner,
    );
    await tester.pump();
    final confirm = find.byKey(const Key('rebuildGuideConfirm'));
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(MainNavigationScreen), findsOneWidget);
    expect(rebuild.starts, ['user']);
    expect(rebuild.isExecuting, isTrue);
    expect(identical(runner.current, rebuild), isTrue);
    expect(runner.visible, isTrue);
    // 붙은 runner면 대시보드 카드가 그려진다(카드 자체 표시는 기존 카드 시험 범위).
    final provider = _QuietProvider();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(body: RebuildProgressCard(runner: runner)),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('rebuildProgressCard')), findsOneWidget);
  });
}
