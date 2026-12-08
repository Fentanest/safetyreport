// B3: 상단 안내 띠는 상태 표시줄과 겹치지 않고, 띠 아래에 빈칸을 두지 않는다.
// B3 후속: 화면 맨 위의 상태 표시줄 아이콘 색은 테마 값으로 잡는다.
// 실제 제품 경로(MainNavigationScreen + 실제 띠 위젯 + 실제 알림 상태)로 그려 확인한다.
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/upload_pause.dart';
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
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_perm, (_) async => null);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    UserActionNotifier.items.value = const [];
    UploadPause.current.value = null;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_perm, null);
    StandaloneAuthService.stopKeepAlive();
    UserActionNotifier.items.value = const [];
    UploadPause.current.value = null;
  });

  Future<void> pumpMain(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 40);
    addTearDown(tester.view.reset);
    final provider = _StatsProvider();
    await provider.init();
    addTearDown(provider.dispose);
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
    await pumpUntil(
      tester,
      () =>
          find.byType(NavigationBar).evaluate().isNotEmpty &&
          find.byType(AppBar).evaluate().isNotEmpty,
      reason: 'main screen drawn',
    );
  }

  Finder appBar() => find.byType(AppBar).first;

  /// 상태 표시줄 한복판(위쪽 여백의 절반 높이)에 닿는 SystemUiOverlayStyle 주석.
  /// 프레임워크(RenderView.updateSystemChrome)가 같은 자리에서 같은 방식으로 읽는다.
  SystemUiOverlayStyle? topOverlayStyle(WidgetTester tester) {
    // ignore: invalid_use_of_protected_member
    final Layer? root = tester.binding.renderViews.first.layer;
    expect(root, isNotNull, reason: '레이어 트리가 아직 그려지지 않았다');
    final Size size =
        tester.view.physicalSize / tester.view.devicePixelRatio;
    return root!.find<SystemUiOverlayStyle>(
      Offset(size.width / 2, tester.view.padding.top / 2),
    );
  }

  testWidgets('B3: 띠가 보이면 글자가 상태 표시줄 아래에 있고 탭 화면에 빈칸이 없다', (tester) async {
    await pumpMain(tester);
    UserActionNotifier.items.value = const [
      UserActionItem(UserActionNotifier.reasonOfficialLogin),
    ];
    // 띠가 실제로 나타나고 크기·여백 애니메이션이 끝날 때까지 기다린다.
    await tester.pumpAndSettle();

    final text = find.byKey(const Key('user_action_banner_text'));
    expect(text, findsOneWidget);
    final textTop = tester.getTopLeft(text).dy;
    expect(
      textTop,
      greaterThanOrEqualTo(40),
      reason: '띠 글자가 상태 표시줄(높이 40)과 겹치면 안 된다',
    );
    expect(textTop, lessThan(80), reason: '위쪽 여백은 한 번만 둔다');

    final bar = tester.getRect(appBar());
    expect(bar.height, lessThan(60), reason: '띠 아래 탭 화면이 위 여백을 다시 두면 빈칸이 생긴다');
  });

  testWidgets('B3: 띠가 두 개여도 위쪽 여백은 한 번만 둔다', (tester) async {
    await pumpMain(tester);
    UploadPause.current.value = const UploadPause(
      paused: true,
      source: 'status',
      savedAt: 0,
    );
    UserActionNotifier.items.value = const [
      UserActionItem(UserActionNotifier.reasonOfficialLogin),
    ];
    // 띠가 실제로 나타나고 크기·여백 애니메이션이 끝날 때까지 기다린다.
    await tester.pumpAndSettle();

    final first = find.byKey(const Key('uploadPauseBanner'));
    final text = find.byKey(const Key('user_action_banner_text'));
    expect(first, findsOneWidget);
    expect(text, findsOneWidget);
    expect(tester.getTopLeft(first).dy, 40, reason: '첫 띠는 상태 표시줄 바로 아래부터 그린다');
    final gapBetween =
        tester.getTopLeft(text).dy - tester.getBottomLeft(first).dy;
    expect(gapBetween, lessThan(40), reason: '두 번째 띠가 위 여백을 또 두면 안 된다');

    final bar = tester.getRect(appBar());
    expect(bar.height, lessThan(60), reason: '띠 아래 탭 화면이 위 여백을 다시 두면 빈칸이 생긴다');
  });

  testWidgets('B3: 띠가 없으면 도구 모음 자리가 지금과 같다', (tester) async {
    await pumpMain(tester);

    expect(find.byKey(const Key('user_action_banner_text')), findsNothing);
    expect(find.byKey(const Key('uploadPauseBanner')), findsNothing);
    final bar = tester.getRect(appBar());
    expect(bar.top, 40, reason: '띠가 없을 때 상태 표시줄 여백은 그대로 둔다');
    expect(
      bar.bottom,
      40 + kToolbarHeight,
      reason: '띠가 없을 때 도구 모음 위치는 바뀌지 않는다',
    );
    expect(
      tester
          .getTopLeft(
            find.descendant(of: appBar(), matching: find.text('대시보드')),
          )
          .dy,
      greaterThanOrEqualTo(40),
      reason: '제목이 상태 표시줄과 겹치면 안 된다',
    );
  });

  testWidgets('B3: 가로 화면에서도 띠 글자가 상태 표시줄과 겹치지 않는다', (tester) async {
    tester.view.physicalSize = const Size(1920, 1080);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 40);
    addTearDown(tester.view.reset);
    final provider = _StatsProvider();
    await provider.init();
    addTearDown(provider.dispose);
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
    await pumpUntil(
      tester,
      () =>
          find.byType(NavigationBar).evaluate().isNotEmpty &&
          find.byType(AppBar).evaluate().isNotEmpty,
      reason: 'landscape main screen drawn',
    );
    UserActionNotifier.items.value = const [
      UserActionItem(UserActionNotifier.reasonOfficialLogin),
    ];
    // 띠가 실제로 나타나고 크기·여백 애니메이션이 끝날 때까지 기다린다.
    await tester.pumpAndSettle();

    final text = find.byKey(const Key('user_action_banner_text'));
    expect(text, findsOneWidget);
    expect(
      tester.getTopLeft(text).dy,
      greaterThanOrEqualTo(40),
      reason: '가로 화면에서도 띠 글자가 상태 표시줄과 겹치면 안 된다',
    );
    expect(tester.getRect(appBar()).height, lessThan(60));
  });

  testWidgets('B3 후속: 띠가 있어도 화면 맨 위의 상태 표시줄 스타일은 테마 값이다', (
    tester,
  ) async {
    await pumpMain(tester);
    UserActionNotifier.items.value = const [
      UserActionItem(UserActionNotifier.reasonOfficialLogin),
    ];
    // 띠가 실제로 나타나고 크기·여백 애니메이션이 끝날 때까지 기다린다.
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('user_action_banner_text')), findsOneWidget);
    expect(
      topOverlayStyle(tester),
      AppTheme.light().appBarTheme.systemOverlayStyle,
      reason: '화면 맨 위에서도 앱바 테마와 같은 상태 표시줄 스타일이 잡혀야 한다',
    );
  });

  testWidgets('B3 후속: 띠가 없어도 화면 맨 위의 상태 표시줄 스타일은 테마 값이다', (
    tester,
  ) async {
    await pumpMain(tester);

    expect(find.byKey(const Key('user_action_banner_text')), findsNothing);
    expect(
      topOverlayStyle(tester),
      AppTheme.light().appBarTheme.systemOverlayStyle,
      reason: '띠가 없을 때 빈 상단 자리에서도 테마 스타일이 잡혀야 한다',
    );
  });
}
