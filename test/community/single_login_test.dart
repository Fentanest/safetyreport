// 새 설치 Standalone: 계정을 한 번만 입력한다(2026-10-21).
// 첫 로그인 입력은 메모리에만 두었다가 게이트(카카오·동의)·권한 뒤 같은 로그인 경로로 자동 실행한다.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/screens/permission_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/pending_standalone_credentials.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Gate extends CommunityGate {
  _Gate() : super(configStatus: () => 'ok');

  bool enter = false;

  @override
  GateState get state =>
      GateState(state: enter ? 'ok' : 'verification_required', canEnter: enter);

  void setEnter(bool v) {
    enter = v;
    notifyListeners();
  }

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

class _Provider extends ReportProvider {
  _Provider(this.events);
  final List<String> events;

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) async {
    events.add('activate:$username:$phoneNumber:demo=$isDemoMode');
  }

  @override
  Future<void> refreshAll() async {}
}

Widget _app(ReportProvider p, CommunityGate g) => MultiProvider(
  providers: [
    ChangeNotifierProvider<ReportProvider>.value(value: p),
    ChangeNotifierProvider<CommunityGate>.value(value: g),
    ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
  ],
  child: SafetyReportApp(
    serverVersionCheck: (_, _) async =>
        ServerConnectionResult.ok(normalizedUrl: 'http://test'),
  ),
);


Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

String _text(WidgetTester tester, String label) => tester
    .widget<TextField>(find.widgetWithText(TextField, label))
    .controller!
    .text;

void main() {
  late List<String> events;
  late _Provider provider;
  late _Gate gate;
  late String? memoryOwner;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    events = [];
    provider = _Provider(events);
    await provider.init();
    gate = _Gate();
    memoryOwner = null;
    SetupScreen.standaloneLoginOverride = (u, p) async =>
        events.add('login:$u:$p');
    // 주인 확인·기록은 메모리로: 실제 DB I/O는 account_owner_test가 맡는다.
    SetupScreen.localOwnerOverride = FakeLocalOwnerIdentity(memberId: 'k1');
    SetupScreen.ownerCheckOverride = (m) async =>
        memoryOwner == null ? 'empty' : (memoryOwner == m ? 'ok' : 'mismatch');
    SetupScreen.ownerAdoptOverride = (m) async {
      if (memoryOwner == null) {
        memoryOwner = m;
        return 'ok';
      }
      return memoryOwner == m ? 'ok' : 'mismatch';
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => null,
        );
  });

  tearDown(() {
    SetupScreen.standaloneLoginOverride = null;
    SetupScreen.localOwnerOverride = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    StandaloneAuthService.stopKeepAlive();
    gate.dispose();
    provider.dispose();
  });

  Future<void> firstLogin(WidgetTester tester, {String pw = 'pw1'}) async {
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    // 모바일 일원화(2026-10-24): 모드 선택 없이 바로 로그인 화면이다.
    expect(find.text('서버에 연결해 쓰기'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), pw);
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
  }

  Future<void> passGateAndPermissions(WidgetTester tester) async {
    gate.setEnter(true);
    await tester.pumpAndSettle();
    expect(find.byType(PermissionScreen), findsOneWidget);
    final later = find.widgetWithText(FilledButton, '나중에 설정하기');
    await tester.ensureVisible(later);
    await tester.pumpAndSettle();
    tester.widget<FilledButton>(later).onPressed!();
  }

  testWidgets('first screen logs in for real; activation still waits for gate', (
    tester,
  ) async {
    await firstLogin(tester);
    // 새 순서: 첫 버튼에서 실제 공식 로그인 + 주인 확인까지 마친다. 설정 적용은
    // 게이트·권한 뒤에 한 번만 실행된다.
    expect(events, ['login:user:pw1']);
    expect(memoryOwner, 'k1');
    expect(find.byType(CommunityOnboardingScreen), findsOneWidget);

    await passGateAndPermissions(tester);
    await _settle(tester);

    expect(events, [
      'login:user:pw1',
      'activate:user:01012345678:demo=false',
    ], reason: '처음 입력한 값으로 설정 적용이 정확히 한 번 실행된다');
  });

  testWidgets(
    'former Client user who chose Later sees the restore hint before Standalone is enabled',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pcRestoreHintPending: true,
      });
      await firstLogin(tester);
      await passGateAndPermissions(tester);
      await _settle(tester);
      expect(find.text('신고 자료 복원'), findsOneWidget);
      expect(events, ['login:user:pw1'], reason: '안내를 닫기 전에는 Standalone 을 켜지 않는다');
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      await _settle(tester);
      expect(events.last, 'activate:user:01012345678:demo=false');
      expect(
        (await SharedPreferences.getInstance()).getBool(
          AppPrefsKeys.pcRestoreHintPending,
        ),
        isNull,
      );
    },
  );

  testWidgets('first-screen failure keeps the form prefilled with the error', (
    tester,
  ) async {
    SetupScreen.standaloneLoginOverride = (u, p) async {
      events.add('login:$u:$p');
      throw Exception('비밀번호가 올바르지 않습니다');
    };
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'wrong');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.tap(find.text('로그인'));
    await _settle(tester);

    expect(events, ['login:user:wrong']);
    expect(find.text('비밀번호가 올바르지 않습니다'), findsOneWidget);
    expect(_text(tester, '아이디'), 'user');
    expect(_text(tester, '비밀번호'), 'wrong');
    expect(_text(tester, '휴대폰번호'), '010-1234-5678');
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, '비밀번호'))
          .obscureText,
      isTrue,
    );

    // 고쳐서 한 번 제출하면 성공한다. 공식 로그인은 바뀐 값으로 한 번 더 돈다.
    SetupScreen.standaloneLoginOverride = (u, p) async =>
        events.add('login:$u:$p');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'right');
    await tester.tap(find.text('로그인'));
    await _settle(tester);
    expect(events, [
      'login:user:wrong',
      'login:user:right',
    ]);
    expect(find.byType(CommunityOnboardingScreen), findsOneWidget);
    await passGateAndPermissions(tester);
    await _settle(tester);
    expect(events.last, 'activate:user:01012345678:demo=false');
  });

  testWidgets('going back drops the verified carry and re-logs in', (
    tester,
  ) async {
    await firstLogin(tester);
    expect(find.byType(CommunityOnboardingScreen), findsOneWidget);
    tester
        .widget<IconButton>(
          find.ancestor(
            of: find.byTooltip('로그인으로 돌아가기'),
            matching: find.byType(IconButton),
          ),
        )
        .onPressed!();
    await tester.pumpAndSettle();
    // 돌아가면 입력이 비어 있다 — 확인된 메모리 자격을 다시 쓰지 않는다.
    expect(find.text('Demo 보기'), findsOneWidget);
    expect(_text(tester, '아이디'), isEmpty);
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'other');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw2');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '01099998888',
    );
    await tester.tap(find.text('로그인'));
    await _settle(tester);
    // 돌아가면 메모리 자격이 비어 있어 다시 로그인한다.
    expect(events, ['login:user:pw1', 'login:other:pw2']);
    await passGateAndPermissions(tester);
    await _settle(tester);
    expect(events.last, 'activate:other:01099998888:demo=false');
  });

  testWidgets('incomplete first login is rejected before the gate', (
    tester,
  ) async {
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    // 모바일 일원화(2026-10-24): 모드 선택 없이 바로 로그인 화면이다.
    expect(find.text('서버에 연결해 쓰기'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(find.byType(CommunityOnboardingScreen), findsNothing);
    expect(find.textContaining('모두 입력'), findsOneWidget);
  });

  testWidgets('demo/demo enters demo immediately without the gate', (
    tester,
  ) async {
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    // 모바일 일원화(2026-10-24): 모드 선택 없이 바로 로그인 화면이다.
    expect(find.text('서버에 연결해 쓰기'), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'demo');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'demo');
    await tester.tap(find.text('로그인'));
    await _settle(tester);
    expect(find.byType(CommunityOnboardingScreen), findsNothing);
    // 테스트 환경에서는 실제 데모 DB 시드가 실패할 수 있다. 그래도 데모 경로를 탔다는 증거(활성화 또는 시드 실패 안내)가 있어야 한다.
    expect(
      events.any((e) => e.endsWith('demo=true')) ||
          find.textContaining('데모 데이터를 준비하지 못했어요').evaluate().isNotEmpty,
      isTrue,
    );
    expect(events.any((e) => e.startsWith('login:')), isFalse);
  });

  test('PendingStandaloneCredentials is memory-only and clearable', () {
    final c = PendingStandaloneCredentials();
    expect(c.isEmpty, isTrue);
    c.set(username: 'a', password: 'b', phone: '010');
    expect(c.isEmpty, isFalse);
    expect(c.password, 'b');
    c.clear();
    expect(c.isEmpty, isTrue);
    expect(c.password, isEmpty);
  });
}
