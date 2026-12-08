// D274 R2 수리 1회차(검수 지적 6): 공유 새로 시작이 막힌 상태(확인 기록을 읽지 못함·시작 단계가 되풀이해 실패)에서도
// 개인 기능(신고 조회·동기화 진입)은 막히지 않는다. 화면 단위로 고정한다(공유 쪽 안내만 바뀐다).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';

class _OpenGate extends CommunityGate {
  _OpenGate() : super(configStatus: () => 'ok');

  @override
  bool get canEnter => true;

  @override
  bool get isChecked => true;

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;

  @override
  void startPolling() {}
}

/// 대시보드 본문(감시 목록 섹션)이 보이도록 요약을 고정한다.
class _StatsProvider extends ReportProvider {
  final DashboardStats _fixed = DashboardStats.fromJson({'total': 1});

  @override
  DashboardStats? get stats => _fixed;

  @override
  Future<void> fetchSummary() async {}

  @override
  Future<void> fetchWatchlistNumbers() async {}
}

const _perm = MethodChannel('com.fentanest.mysafetyreport/permissions');

void main() {
  late List<MethodCall> platformCalls;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    platformCalls = [];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_perm, (_) async => null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call);
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_perm, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    StandaloneAuthService.stopKeepAlive();
  });

  /// 화면이 요청한 상태(탭 선택·화면 표시)에 닿을 때까지 기다린다.
  Future<void> waitUntil(
    WidgetTester tester,
    bool Function() ready, {
    required String reason,
  }) => pumpUntil(tester, ready, reason: reason);

  Future<ReportProvider> pumpMain(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final provider = _StatsProvider();
    await provider.init();
    final gate = _OpenGate();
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
          home: const MainNavigationScreen(),
        ),
      ),
    );
    await waitUntil(
      tester,
      () => find.byType(NavigationBar).evaluate().isNotEmpty,
      reason: 'MainNavigationScreen 탭 막대 표시',
    );
    return provider;
  }

  int selectedTab(WidgetTester tester) =>
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;

  Future<void> drainTimers(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 6));
  }

  for (final (name, state) in const [
    ('request record unreadable', CommunityRestartRequestUnreadable()),
    ('start step keeps failing', CommunityRestartRepeatedFailure()),
  ]) {
    testWidgets('$name: report list and sync entry still open', (tester) async {
      final previous = SharingRestartService.instance.state.value;
      SharingRestartService.instance.state.value = state;
      addTearDown(() => SharingRestartService.instance.state.value = previous);
      await pumpMain(tester);
      await tester.tap(find.text('신고내역').last);
      await waitUntil(
        tester,
        () => selectedTab(tester) == 1,
        reason: '신고내역 탭 선택',
      );
      expect(selectedTab(tester), 1, reason: '신고 조회 탭으로 간다');
      await tester.tap(find.text('대시보드').last);
      await waitUntil(
        tester,
        () => selectedTab(tester) == 0,
        reason: '대시보드 탭 복귀',
      );
      await tester.tap(find.byTooltip('동기화').first);
      await waitUntil(
        tester,
        () => find.byType(CrawlScreen).evaluate().isNotEmpty,
        reason: '동기화 화면 표시',
      );
      expect(find.byType(CrawlScreen), findsOneWidget, reason: '동기화 화면이 열린다');
      // AppRoutes keeps the crawl route open state until the route completes: close it for the next case.
      Navigator.of(tester.element(find.byType(CrawlScreen))).pop();
      await waitUntil(
        tester,
        () => find.byType(CrawlScreen).evaluate().isEmpty,
        reason: '동기화 화면 닫힘',
      );
      await drainTimers(tester);
    });
  }
}
