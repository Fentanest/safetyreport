// 하네스는 main_navigation_back_test와 같다.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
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

// 삼킴 ②(OPTLINK-BACKFILL-3X): 상단 안내의 '다시 시도'가 실패하면 조용히 끝나지 않고
// 화면에 알린다(안내는 남아 다시 누를 수 있다).
void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_perm, (_) async => null);
    SharingScope.resetForTest();
  });
  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_perm, null);
    StandaloneAuthService.stopKeepAlive();
    UserActionNotifier.items.value = const [];
  });

  testWidgets('held-report retry failure is shown, not swallowed', (
    tester,
  ) async {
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
    // 완료 신호: 메인 화면이 탭 막대를 그려 냈다.
    await pumpUntil(
      tester,
      () => find.byType(NavigationBar).evaluate().isNotEmpty,
      reason: 'MainNavigationScreen 탭 막대 표시',
    );
    // 올리지 못한 신고 안내(다시 시도). 공유 판정 서비스는 설치되지 않은 상태.
    UserActionNotifier.items.value = const [
      UserActionItem(UserActionNotifier.reasonStaleHolds, count: 2),
    ];
    await tester.pump();
    expect(find.text('다시 시도'), findsOneWidget);
    await tester.tap(find.text('다시 시도'));
    // 완료 신호: 다시 시도가 실패하면 그 사실을 화면에 알린다.
    await pumpUntil(
      tester,
      () => find.textContaining('다시 시도하지 못했어요').evaluate().isNotEmpty,
      reason: '다시 시도 실패 안내',
    );
    expect(find.textContaining('다시 시도하지 못했어요'), findsOneWidget);
    expect(find.text('다시 시도'), findsOneWidget, reason: '안내는 남아 다시 누를 수 있다');
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 6));
  });
}
