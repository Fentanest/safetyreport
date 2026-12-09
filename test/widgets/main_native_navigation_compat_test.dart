import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/screens/file_manager_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _DemoProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get isStandaloneDemo => true;

  @override
  bool get isConfigured => false;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> pump(WidgetTester tester, GlobalKey key) async {
    final provider = _DemoProvider();
    final gate = CommunityGate(
      sharingStartup: SharingStartupPhase.ready,
      appMode: () => 'standalone',
      configStatus: () => 'ok',
    );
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
  }

  NativeNavTarget target(GlobalKey key) => key.currentState! as NativeNavTarget;

  Future<void> navigate(
    WidgetTester tester,
    GlobalKey key,
    NativeNavRequest request,
  ) async {
    await target(key).handleNativeNavigation(request);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('옛 파일 탭(5)은 파일 화면을 연다', (tester) async {
    final key = GlobalKey();
    await pump(tester, key);
    await navigate(tester, key, const NativeNavRequest(tab: 5));
    expect(find.byType(FileManagerScreen), findsOneWidget);
  });

  testWidgets('옛 동기화 탭(6)은 동기화 화면을 연다', (tester) async {
    final key = GlobalKey();
    await pump(tester, key);
    await navigate(tester, key, const NativeNavRequest(tab: 6));
    expect(find.byType(CrawlScreen), findsOneWidget);
    await tester.pageBack();
    await tester.pump();
  });

  testWidgets('quick_crawl 바로가기도 동기화 화면으로 이어진다', (tester) async {
    final key = GlobalKey();
    await pump(tester, key);
    final pending = target(key).handleNativeNavigation(
      const NativeNavRequest(tab: 6, eventType: 'quick_crawl'),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(CrawlScreen).evaluate().isNotEmpty) break;
    }
    expect(find.byType(CrawlScreen), findsOneWidget);
    await pending;
    await tester.pump();
  });
}
