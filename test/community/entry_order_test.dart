// 진입 순서·게이트 가드 — F01·F05·F06·F12·F18, S-21 순서.
import 'dart:async';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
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
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/screens/permission_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/screens/client_retirement_screen.dart';
import 'package:safetyreport/screens/cloud_unavailable_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 네트워크 없이 고정된 게이트 결과만 주는 스텁.
class StubGate extends CommunityGate {
  StubGate({required this.enter}) : super(configStatus: () => 'ok');

  bool enter;
  String blockedState = 'verification_required';
  @override
  GateState get state =>
      GateState(state: enter ? 'ok' : blockedState, canEnter: enter);

  void setEnter(bool value) {
    enter = value;
    notifyListeners();
  }

  @override
  bool get canEnter => enter;

  @override
  bool get canBrowse => enter || blockedState == 'cloud_unavailable';

  @override
  bool get isChecked => true;

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;

  @override
  void startPolling() {}
}

/// 첫 계정 확인이 아직 끝나지 않은 게이트(실제 앱 진입의 `!gate.isChecked` 분기).
class _UncheckedGate extends StubGate {
  _UncheckedGate() : super(enter: false);

  @override
  bool get isChecked => false;
}

class _FailingResetProvider extends ReportProvider {
  @override
  Future<void> resetConfig() async => throw Exception('설정 저장 실패(합성)');
}

Future<ReportProvider> _providerWith(Map<String, Object> prefs) async {
  SharedPreferences.setMockInitialValues(prefs);
  final provider = ReportProvider();
  await provider.init();
  return provider;
}

Widget _app(
  ReportProvider provider,
  StubGate gate, {
  Future<ServerConnectionResult> Function(String, String)? serverVersionCheck,
}) => MultiProvider(
  providers: [
    ChangeNotifierProvider<ReportProvider>.value(value: provider),
    ChangeNotifierProvider<CommunityGate>.value(value: gate),
    ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
  ],
  child: SafetyReportApp(
    serverVersionCheck:
        serverVersionCheck ??
        (_, _) async => ServerConnectionResult.ok(normalizedUrl: 'http://test'),
    localOwnerIdentity: _entryIdentity,
  ),
);

/// 직접 주인 확인·기록을 메모리로: 실제 DB I/O는 account_owner_test가 맡는다.
String? _entryOwner;

/// 앱에 넘길 주인 확인자(앱 위젯 인자). 비우면 제품 확인자가 쓰인다.
LocalOwnerIdentity? _entryIdentity;

void _installOwnerSeams({String memberId = 'k1'}) {
  _entryOwner = null;
  _entryIdentity = FakeLocalOwnerIdentity(memberId: memberId);
  SetupScreen.ownerCheckOverride = (m) async =>
      _entryOwner == null ? 'empty' : (_entryOwner == m ? 'ok' : 'mismatch');
  SetupScreen.ownerAdoptOverride = (m) async {
    if (_entryOwner == null) {
      _entryOwner = m;
      return 'ok';
    }
    return _entryOwner == m ? 'ok' : 'mismatch';
  };
  addTearDown(() {
    _entryIdentity = null;
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.ownerAdoptOverride = null;
  });
}

final class _WritablePublicFixture extends IOOverrides {
  _WritablePublicFixture(this.root, {this.preparedDelay = Duration.zero});
  final Directory root;
  final Duration preparedDelay;
  @override
  Directory createDirectory(String path) {
    final directory = path.startsWith('/storage/emulated/0/')
        ? root
        : super.createDirectory(path);
    return path.endsWith('/prepared-imports') && preparedDelay > Duration.zero
        ? _SlowDirectory(directory, preparedDelay)
        : directory;
  }
}

/// Delay real host I/O, independently of WidgetTester's fake clock.
class _SlowDirectory implements Directory {
  _SlowDirectory(this.directory, this.delay);
  final Directory directory;
  final Duration delay;
  @override
  String get path => directory.path;
  @override
  Directory get absolute => directory.absolute;
  @override
  Future<Directory> create({bool recursive = false}) async {
    await Zone.root.run(() => Future<void>.delayed(delay));
    return directory.create(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// pump advances fake timers, not the host filesystem. Wait for the actual
/// observable outcome, with a real-time bound that still fails broken flows.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
}) async {
  final realTime = Stopwatch()..start();
  while (true) {
    if (realTime.elapsed >= const Duration(seconds: 10)) {
      fail('Timed out waiting for $reason (${realTime.elapsedMilliseconds}ms)');
    }
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

class _PrivatePaths extends PathProviderPlatform {
  _PrivatePaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  late List<String> permCalls;
  late Directory writableExports;
  IOOverrides? previousIO;
  late PathProviderPlatform previousPaths;

  setUp(() {
    // Legacy conversion flow uses a writable fixture. A storage failure now
    // stops instead of silently returning an unusable Download path.
    writableExports = Directory.systemTemp.createTempSync(
      'entry-order-exports-',
    );
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PrivatePaths(writableExports.path);
    previousIO = IOOverrides.current;
    IOOverrides.global = _WritablePublicFixture(writableExports);
    FlutterSecureStorage.setMockInitialValues({});
    permCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async {
            permCalls.add(call.method);
            return null;
          },
        );
  });

  tearDown(() {
    PathProviderPlatform.instance = previousPaths;
    IOOverrides.global = previousIO;
    writableExports.deleteSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    ReportProvider.scheduleLoginCheckHook = null;
    ReportProvider.drainAndRefreshHook = null;
    ReportProvider.startWsServiceHook = null;
    StandaloneAuthService.stopKeepAlive();
  });

  testWidgets(
    'cloud outage preserves browsing; confirmed account mismatch closes pushed routes',
    (tester) async {
      final provider = await _providerWith({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'user1',
      });
      final gate = StubGate(enter: true);
      addTearDown(gate.dispose);
      await tester.pumpWidget(_app(provider, gate));
      await tester.pumpAndSettle();
      final nav = tester.state<NavigatorState>(find.byType(Navigator).first);
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('private pushed route')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('private pushed route'), findsOneWidget);
      gate.blockedState = 'cloud_unavailable';
      gate.setEnter(false);
      await tester.pumpAndSettle();
      expect(find.text('private pushed route'), findsOneWidget);
      expect(find.byType(CloudUnavailableScreen), findsNothing);
      gate.blockedState = 'official_account_mismatch';
      gate.setEnter(false);
      await tester.pumpAndSettle();
      expect(find.text('private pushed route'), findsNothing);
      expect(find.byType(CloudUnavailableScreen), findsNothing);
      expect(
        tester.widget<SetupScreen>(find.byType(SetupScreen)).accountRecovery,
        isTrue,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SetupScreen), findsOneWidget);
      expect(find.byType(MainNavigationScreen), findsNothing);
    },
  );

  testWidgets(
    'pending import waits while first screen logs in and verifies owner',
    (tester) async {
      final provider = await _providerWith({
        AppPrefsKeys.pendingDbImport: 'copy:/synthetic/backup.db',
      });
      final gate = StubGate(enter: false);
      addTearDown(gate.dispose);
      SetupScreen.standaloneLoginOverride = (_, _) async {};
      addTearDown(() => SetupScreen.standaloneLoginOverride = null);
      _installOwnerSeams();
      await tester.pumpWidget(_app(provider, gate));
      await tester.pumpAndSettle();
      // 모바일 일원화(2026-10-24): 첫 화면이 곧 로그인 화면이다.
      // Play 심사 자격을 게이트 전에 입력할 수 있어야 한다. 일반 자격은
      // 첫 버튼에서 실제 로그인과 주인 확인을 마친 뒤 권한 화면으로 이동한다.
      expect(find.widgetWithText(TextField, '아이디'), findsOneWidget);
      await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
      await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
      await tester.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '010-1234-5678',
      );
      await tester.tap(find.text('로그인'));
      await tester.pumpAndSettle();
      expect(find.byType(PermissionScreen), findsOneWidget);
      expect(find.widgetWithText(TextField, '아이디'), findsNothing);
      expect(
        (await SharedPreferences.getInstance()).getString(
          AppPrefsKeys.pendingDbImport,
        ),
        'copy:/synthetic/backup.db',
      );
    },
  );

  testWidgets(
    'F01: fresh install opens login (no mode selection); login leads to permissions, not to an onboarding gate',
    (tester) async {
      final provider = await _providerWith({});
      final gate = StubGate(enter: false);
      addTearDown(gate.dispose);
      SetupScreen.standaloneLoginOverride = (_, _) async {};
      addTearDown(() => SetupScreen.standaloneLoginOverride = null);
      _installOwnerSeams();
      await tester.pumpWidget(_app(provider, gate));
      await tester.pumpAndSettle();
      expect(find.byType(SetupScreen), findsOneWidget);
      expect(find.widgetWithText(TextField, '아이디'), findsOneWidget);
      expect(find.text('Demo 보기'), findsOneWidget);
      expect(find.text('서버에 연결해 쓰기'), findsNothing);
      expect(find.byType(PermissionScreen), findsNothing);
      expect(find.byType(MainNavigationScreen), findsNothing);
      expect(
        permCalls,
        isEmpty,
        reason: '게이트 전 PermissionScreen·OS 권한 요청 호출 0',
      );
      await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
      await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
      await tester.enterText(
        find.widgetWithText(TextField, '휴대폰번호'),
        '010-1234-5678',
      );
      await tester.tap(find.text('로그인'));
      await tester.pumpAndSettle();
      expect(find.byType(PermissionScreen), findsOneWidget);
      expect(find.byType(CommunityOnboardingScreen), findsNothing);
    },
  );

  testWidgets('F05: configured user still gated', (tester) async {
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    expect(provider.isConfigured, isTrue);
    final gate = StubGate(enter: false);
    addTearDown(gate.dispose);
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    // 개인 접근이 막히면 공유 동의 화면이 아니라 공식 로그인·주인 확인부터 다시 한다.
    expect(find.byType(CommunityOnboardingScreen), findsNothing);
    expect(find.byType(MainNavigationScreen), findsNothing);
    expect(
      tester.widget<SetupScreen>(find.byType(SetupScreen)).accountRecovery,
      isTrue,
    );
  });

  testWidgets('F12: legacy completion flags do not bypass gate', (
    tester,
  ) async {
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
      'communityOnboardingDone': true,
      'communityGatePassed': true,
    });
    final gate = StubGate(enter: false);
    addTearDown(gate.dispose);
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    expect(find.byType(CommunityOnboardingScreen), findsNothing);
    expect(find.byType(MainNavigationScreen), findsNothing);
  });

  testWidgets('S-21: login entry precedes common permissions', (tester) async {
    final provider = await _providerWith({});
    final gate = StubGate(enter: true);
    addTearDown(gate.dispose);
    SetupScreen.standaloneLoginOverride = (_, _) async {};
    addTearDown(() => SetupScreen.standaloneLoginOverride = null);
    _installOwnerSeams();
    await tester.pumpWidget(_app(provider, gate));
    await tester.pumpAndSettle();
    expect(find.byType(SetupScreen), findsOneWidget);
    expect(find.byType(PermissionScreen), findsNothing);
    await tester.enterText(find.widgetWithText(TextField, '아이디'), 'user');
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'pw');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '010-1234-5678',
    );
    await tester.tap(find.text('로그인'));
    await tester.pumpAndSettle();
    expect(find.byType(PermissionScreen), findsOneWidget);
    expect(
      tester.widget<PermissionScreen>(find.byType(PermissionScreen)).phase,
      PermissionPhase.common,
    );
    expect(find.text('백그라운드 서버 연결 (WebSocket)'), findsNothing);
    expect(permCalls, isNot(contains('startWsService')));
  });

  testWidgets(
    'stored Client config shows the Standalone conversion notice and starts no PC connection',
    (tester) async {
      final provider = await _providerWith({
        AppPrefsKeys.appMode: 'server',
        AppPrefsKeys.baseUrl: 'http://127.0.0.1:9',
        AppPrefsKeys.apiKey: 'k',
      });
      final gate = StubGate(enter: true);
      addTearDown(gate.dispose);
      var versionChecks = 0;
      await tester.pumpWidget(
        _app(
          provider,
          gate,
          serverVersionCheck: (_, _) async {
            versionChecks++;
            return ServerConnectionResult.ok(normalizedUrl: 'http://test');
          },
        ),
      );
      await _pumpUntil(
        tester,
        () => find
            .widgetWithText(FilledButton, '확인')
            .hitTestable()
            .evaluate()
            .isNotEmpty,
        reason: 'Client 전환 화면의 확인 버튼',
      );
      expect(find.byType(ClientRetirementScreen), findsOneWidget);
      expect(find.textContaining('이제 끝났어요'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, '확인'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '나중에 하기'), findsOneWidget);
      expect(find.byType(PermissionScreen), findsNothing);
      expect(find.byType(MainNavigationScreen), findsNothing);
      expect(permCalls, isNot(contains('startWsService')));
      expect(versionChecks, 0);
    },
  );

  testWidgets('S-21: personal DB unavailable cannot bypass account binding', (
    tester,
  ) async {
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final gate = StubGate(enter: true);
    addTearDown(gate.dispose);
    await tester.pumpWidget(_app(provider, gate));
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 300));
      if (find.byType(MainNavigationScreen).evaluate().isNotEmpty) break;
    }
    expect(find.byType(MainNavigationScreen), findsNothing);
    expect(find.textContaining('저장된 신고 자료를 확인하지 못했어요'), findsOneWidget);
    expect(find.text('재시도'), findsOneWidget);
    expect(find.text('문의하기'), findsOneWidget); // 빠져나갈 길
    StandaloneAuthService.stopKeepAlive();
  });

  Future<ReportProvider> clientProvider() => _providerWith({
    AppPrefsKeys.appMode: 'server',
    AppPrefsKeys.baseUrl: 'http://pc-server',
    AppPrefsKeys.apiKey: 'k',
  });

  testWidgets(
    'Later: explains DB restore, clears Client config, opens login and leaves the post-login hint',
    (tester) async {
      final provider = await clientProvider();
      final gate = StubGate(enter: false);
      addTearDown(gate.dispose);
      await tester.pumpWidget(_app(provider, gate));
      await _pumpUntil(
        tester,
        () => find
            .widgetWithText(FilledButton, '확인')
            .hitTestable()
            .evaluate()
            .isNotEmpty,
        reason: 'Client 전환 화면의 확인 버튼',
      );
      await tester.tap(find.widgetWithText(OutlinedButton, '나중에 하기'));
      await tester.pumpAndSettle();
      expect(find.textContaining('DB 복원으로 가져와 주세요'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, '확인'),
        ),
      );
      await tester.pumpAndSettle();
      expect(provider.isConfigured, isFalse);
      expect(provider.baseUrl, isEmpty);
      expect(provider.apiKey, isEmpty);
      expect(find.byType(ClientRetirementScreen), findsNothing);
      expect(find.widgetWithText(TextField, '아이디'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AppPrefsKeys.pcRestoreHintPending), isTrue);
      expect(prefs.getString(AppPrefsKeys.pendingDbImport), isNull);
    },
  );

  testWidgets(
    'Confirm with an unreachable PC shows retry and keeps the Client config',
    (tester) async {
      final provider = await clientProvider();
      final gate = StubGate(enter: true);
      addTearDown(gate.dispose);
      ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
          ServerConnectionResult.networkError(
            normalizedUrl: url,
            message: '서버에 연결하지 못했어요.',
          );
      addTearDown(() => ClientRetirementScreen.connectionCheckOverride = null);
      await tester.pumpWidget(_app(provider, gate));
      await _pumpUntil(
        tester,
        () => find
            .widgetWithText(FilledButton, '확인')
            .hitTestable()
            .evaluate()
            .isNotEmpty,
        reason: 'Client 전환 화면의 확인 버튼',
      );
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      await _pumpUntil(
        tester,
        () => find.text('다시 시도').evaluate().isNotEmpty,
        reason: 'Client 전환 실패 안내',
      );
      expect(find.widgetWithText(FilledButton, '다시 시도'), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '나중에 하기'), findsOneWidget);
      expect(provider.isConfigured, isTrue);
      expect(provider.baseUrl, 'http://pc-server');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AppPrefsKeys.pendingDbImport), isNull);
    },
  );

  Future<void> confirmDownloadFlow(WidgetTester tester) async {
    final provider = await clientProvider();
    final gate = StubGate(enter: true);
    addTearDown(gate.dispose);
    final saved = <String>[];
    ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
        ServerConnectionResult.ok(normalizedUrl: url);
    ClientRetirementScreen.downloadOverride = (path) async => saved.add(path);
    ClientRetirementScreen.detectKindOverride = (_) async => 'server';
    final preflighted = <String>[];
    ClientRetirementScreen.preflightOverride = (path) async =>
        preflighted.add(path);
    addTearDown(() {
      ClientRetirementScreen.connectionCheckOverride = null;
      ClientRetirementScreen.downloadOverride = null;
      ClientRetirementScreen.detectKindOverride = null;
      ClientRetirementScreen.preflightOverride = null;
    });
    await tester.pumpWidget(_app(provider, gate));
    await _pumpUntil(
      tester,
      () => find
          .widgetWithText(FilledButton, '확인')
          .hitTestable()
          .evaluate()
          .isNotEmpty,
      reason: 'Client 전환 화면의 확인 버튼',
    );
    await tester.tap(find.widgetWithText(FilledButton, '확인'));
    await _pumpUntil(
      tester,
      () => find.byType(ClientRetirementScreen).evaluate().isEmpty,
      reason: 'Client 전환 완료',
    );
    expect(saved, hasLength(1));
    expect(preflighted, saved, reason: '설정을 지우기 전에 가져오기 사전 검사를 끝낸다');
    final prefs = await SharedPreferences.getInstance();
    // 변환·탑재는 로그인 직후 기존 대기 작업 경로에서 한다.
    expect(
      prefs.getString(AppPrefsKeys.pendingDbImport),
      'convert:${saved.single}',
    );
    expect(prefs.getBool(AppPrefsKeys.pcRestoreHintPending), isFalse);
    expect(provider.isConfigured, isFalse);
    expect(find.byType(ClientRetirementScreen), findsNothing);
    expect(find.widgetWithText(TextField, '아이디'), findsOneWidget);
  }

  testWidgets(
    'Confirm downloads the PC DB, keeps conversion for after login and opens login',
    confirmDownloadFlow,
  );
  testWidgets(
    'Confirm waits for real slow preparation I/O before checking the handoff',
    (tester) async {
      IOOverrides.global = _WritablePublicFixture(
        writableExports,
        preparedDelay: const Duration(milliseconds: 500),
      );
      await confirmDownloadFlow(tester);
    },
  );

  testWidgets(
    'a failure after queuing the import clears the queued import with the deleted file',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'server',
        AppPrefsKeys.baseUrl: 'http://pc-server',
        AppPrefsKeys.apiKey: 'k',
      });
      final provider = _FailingResetProvider();
      await provider.init();
      final gate = StubGate(enter: true);
      addTearDown(gate.dispose);
      ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
          ServerConnectionResult.ok(normalizedUrl: url);
      ClientRetirementScreen.downloadOverride = (_) async {};
      ClientRetirementScreen.detectKindOverride = (_) async => 'server';
      ClientRetirementScreen.preflightOverride = (_) async {};
      addTearDown(() {
        ClientRetirementScreen.connectionCheckOverride = null;
        ClientRetirementScreen.downloadOverride = null;
        ClientRetirementScreen.detectKindOverride = null;
        ClientRetirementScreen.preflightOverride = null;
      });
      await tester.pumpWidget(_app(provider, gate));
      await _pumpUntil(
        tester,
        () => find
            .widgetWithText(FilledButton, '확인')
            .hitTestable()
            .evaluate()
            .isNotEmpty,
        reason: 'Client 전환 화면의 확인 버튼',
      );
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      await _pumpUntil(
        tester,
        () => find.text('다시 시도').evaluate().isNotEmpty,
        reason: 'Client 전환 실패 안내',
      );
      expect(find.textContaining('설정 저장 실패'), findsOneWidget);
      expect(
        (await SharedPreferences.getInstance()).getString(
          AppPrefsKeys.pendingDbImport,
        ),
        isNull,
        reason: '지운 파일을 가리키는 대기 작업을 남기지 않는다',
      );
    },
  );

  testWidgets('Confirm refuses a downloaded file that is not a PC DB', (
    tester,
  ) async {
    final provider = await clientProvider();
    final gate = StubGate(enter: true);
    addTearDown(gate.dispose);
    ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
        ServerConnectionResult.ok(normalizedUrl: url);
    ClientRetirementScreen.downloadOverride = (_) async {};
    ClientRetirementScreen.detectKindOverride = (_) async => 'unknown';
    addTearDown(() {
      ClientRetirementScreen.connectionCheckOverride = null;
      ClientRetirementScreen.downloadOverride = null;
      ClientRetirementScreen.detectKindOverride = null;
    });
    await tester.pumpWidget(_app(provider, gate));
    await _pumpUntil(
      tester,
      () => find
          .widgetWithText(FilledButton, '확인')
          .hitTestable()
          .evaluate()
          .isNotEmpty,
      reason: 'Client 전환 화면의 확인 버튼',
    );
    await tester.tap(find.widgetWithText(FilledButton, '확인'));
    await _pumpUntil(
      tester,
      () => find.text('다시 시도').evaluate().isNotEmpty,
      reason: 'Client 전환 실패 안내',
    );
    expect(find.textContaining('신고 자료 파일이 아니에요'), findsOneWidget);
    expect(provider.isConfigured, isTrue);
    expect(
      (await SharedPreferences.getInstance()).getString(
        AppPrefsKeys.pendingDbImport,
      ),
      isNull,
    );
  });

  testWidgets(
    'Confirm keeps the Client config when the import preflight fails',
    (tester) async {
      final provider = await clientProvider();
      final gate = StubGate(enter: true);
      addTearDown(gate.dispose);
      ClientRetirementScreen.connectionCheckOverride = (url, _) async =>
          ServerConnectionResult.ok(normalizedUrl: url);
      ClientRetirementScreen.downloadOverride = (_) async {};
      ClientRetirementScreen.detectKindOverride = (_) async => 'server';
      ClientRetirementScreen.preflightOverride = (_) async =>
          throw Exception('더 새 버전 서버 DB(스키마 99)는 가져올 수 없습니다');
      addTearDown(() {
        ClientRetirementScreen.connectionCheckOverride = null;
        ClientRetirementScreen.downloadOverride = null;
        ClientRetirementScreen.detectKindOverride = null;
        ClientRetirementScreen.preflightOverride = null;
      });
      await tester.pumpWidget(_app(provider, gate));
      await _pumpUntil(
        tester,
        () => find
            .widgetWithText(FilledButton, '확인')
            .hitTestable()
            .evaluate()
            .isNotEmpty,
        reason: 'Client 전환 화면의 확인 버튼',
      );
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      await _pumpUntil(
        tester,
        () => find.text('다시 시도').evaluate().isNotEmpty,
        reason: 'Client 전환 실패 안내',
      );
      expect(find.textContaining('스키마 99'), findsOneWidget);
      expect(provider.isConfigured, isTrue);
      expect(provider.baseUrl, 'http://pc-server');
      expect(
        (await SharedPreferences.getInstance()).getString(
          AppPrefsKeys.pendingDbImport,
        ),
        isNull,
      );
    },
  );

  testWidgets('conversion notice comes before the Kakao consent gate', (
    tester,
  ) async {
    final provider = await clientProvider();
    final gate = StubGate(enter: false);
    addTearDown(gate.dispose);
    await tester.pumpWidget(_app(provider, gate));
    await _pumpUntil(
      tester,
      () => find
          .widgetWithText(FilledButton, '확인')
          .hitTestable()
          .evaluate()
          .isNotEmpty,
      reason: 'Client 전환 화면의 확인 버튼',
    );
    expect(find.byType(ClientRetirementScreen), findsOneWidget);
    expect(find.byType(CommunityOnboardingScreen), findsNothing);
    expect(find.byType(MainNavigationScreen), findsNothing);
  });

  /// MainNavigationScreen 은 유지 애니메이션 때문에 고정 pump 로 진행한다.
  Future<void> pumpMain(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  // 2.0.3에서 추가된 '데모도 게이트 필수/하위 화면 닫기' 기대를 정정한다.
  // 합성 자료는 카카오·클라우드·실계정 바인딩 상태와 무관하게 탐색한다.
  for (final blockedState in [
    'verification_required',
    'cloud_unavailable',
    'official_account_mismatch',
    'official_account_taken',
    'official_account_change_required',
  ]) {
    testWidgets('demo enters and keeps navigation despite $blockedState', (
      tester,
    ) async {
      final provider = await _providerWith({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'demo',
        AppPrefsKeys.standaloneDemoMode: true,
      });
      final gate = StubGate(enter: false)..blockedState = blockedState;
      addTearDown(gate.dispose);
      var serviceStarts = 0;
      ReportProvider.scheduleLoginCheckHook = () async => serviceStarts++;
      ReportProvider.drainAndRefreshHook = () async => serviceStarts++;
      ReportProvider.startWsServiceHook = () async {
        serviceStarts++;
        return true;
      };
      await tester.pumpWidget(_app(provider, gate));
      await pumpMain(tester);
      expect(find.byType(MainNavigationScreen), findsOneWidget);
      expect(find.byType(CommunityOnboardingScreen), findsNothing);
      expect(find.byType(CloudUnavailableScreen), findsNothing);
      expect(find.byType(PermissionScreen), findsNothing);
      expect(find.byType(SetupScreen), findsNothing);
      expect(
        communityNavAllowed(tester.element(find.byType(NavigationBar))),
        isTrue,
      );
      expect(serviceStarts, 0);
      expect(
        permCalls.where(
          (c) => c.startsWith('request') || c.startsWith('start'),
        ),
        isEmpty,
      );
      gate.setEnter(true);
      await pumpMain(tester);
      Navigator.of(tester.element(find.byType(MainNavigationScreen))).push(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('demo detail')),
        ),
      );
      await tester.pumpAndSettle();
      gate.setEnter(false);
      await tester.pumpAndSettle();
      expect(find.text('demo detail'), findsOneWidget);
      expect(find.byType(CommunityOnboardingScreen), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      await tester.pump(const Duration(seconds: 6));
    });
  }

  testWidgets('F06: navigation allowed again after gate passes', (
    tester,
  ) async {
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final gate = StubGate(enter: true);
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: const MaterialApp(home: MainNavigationScreen()),
      ),
    );
    await pumpMain(tester);
    expect(
      communityNavAllowed(tester.element(find.byType(NavigationBar))),
      isTrue,
    );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'com.fentanest.mysafetyreport/permissions',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('navigateToTab', {'tab': 4}),
          ),
          (_) {},
        );
    await pumpMain(tester);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      4,
    );
    // DashboardScreen 의 fetchSummary 5초 타임아웃 등 잔여 타이머를 비운다.
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('F06: navigateToTab and payload open ignored while gated', (
    tester,
  ) async {
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final gate = StubGate(enter: false);
    addTearDown(gate.dispose);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: const MaterialApp(home: MainNavigationScreen()),
      ),
    );
    await pumpMain(tester);
    final before = tester
        .widget<NavigationBar>(find.byType(NavigationBar))
        .selectedIndex;
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'com.fentanest.mysafetyreport/permissions',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('navigateToTab', {'tab': 4}),
          ),
          (_) {},
        );
    await pumpMain(tester);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      before,
      reason: '게이트 미충족이면 알림 탭 이동 무시',
    );
    expect(
      communityNavAllowed(tester.element(find.byType(NavigationBar))),
      isFalse,
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pump(const Duration(seconds: 6));
  });

  // S20 점검(2026-11-10): 계정 확인이 늦어질 때의 안내는 앱 진입점이 accountCheck 를 넘겨야만 보인다.
  testWidgets(
    'app entry: an unchecked gate shows the delayed account-check notice after 30s',
    (tester) async {
      final provider = await _providerWith({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'user1',
      });
      final gate = _UncheckedGate();
      addTearDown(gate.dispose);
      await tester.pumpWidget(_app(provider, gate));
      await tester.pump();
      expect(
        tester
            .widget<StartupLoadingScreen>(find.byType(StartupLoadingScreen))
            .accountCheck,
        isTrue,
      );
      await tester.pump(const Duration(seconds: 29));
      expect(find.text('계정 확인이 늦어지고 있어요…'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('계정 확인이 늦어지고 있어요…'), findsOneWidget);
      expect(find.textContaining('인터넷 연결을 확인해 주세요'), findsOneWidget);
      expect(find.textContaining('DB 준비가 늦어'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
    },
  );
}
