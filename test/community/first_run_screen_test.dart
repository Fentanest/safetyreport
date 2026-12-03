// 첫 실행 화면 — 운영 flavor에서 사람마다 어느 로그인 화면을 보는가.
//
// 앱 루트(SafetyReportApp)와 앱이 쓰는 것과 같은 모양의 실제 CommunityGate
// (officialAccountId·appMode를 main.dart와 같이 ReportProvider에서 읽음)로
// 화면을 고른다. 개인 접근 판정(checkPersonalAccess)은 실제 로컬 DB·저장소를 읽는다.
//
// ① 새로 설치한 사람, ② 2.7.5를 로그인 없이 쓰다 올라온 사람은 처음 로그인하는
//    사람이다 → 평소의 첫 로그인 화면(Demo 보기 있음, 뒤로 가기 막지 않음,
//    "다시 로그인" 안내 없음).
// ③ 예전에 로그인했다가 공식 세션이 사라진 사람만 계정 복구 화면과
//    "안전신문고에 다시 로그인해 주세요." 안내를 본다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart'
    show sharedScopeChangeRecordKey;
import 'package:safetyreport/community/client_notice.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/first_run_mode.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart' show SharingScope;
import 'package:safetyreport/main.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/secure_storage_recovery_screen.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/screens/permission_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/screens/update_required_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/app_version.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/widgets/selection_action_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/link.dart';

import '../support/pump_until.dart';
import 'fake_account.dart';

const _relogin = '안전신문고에 다시 로그인해 주세요.';
const _syncWaiting = '공유 준비를 확인하는 중이라 동기화를 잠시 미뤘어요. 확인이 끝나면 다시 눌러 주세요.';
const _starterPrefs = <String, Object>{
  AppPrefsKeys.appMode: 'standalone',
  AppPrefsKeys.standaloneUsername: 'user1',
  AppPrefsKeys.standalonePhoneNumber: '01000000000',
  AppPrefsKeys.officialSessionEpoch: 'fixture',
};

class _PersonalStartProvider extends ReportProvider {
  Future<void>? _first;
  bool settled = false;

  @override
  Future<void> onPersonalGatePassed() => _first ??= super
      .onPersonalGatePassed()
      .whenComplete(() => settled = true);
}

// Run the real settings save and root routing. Keep post-entry background
// maintenance out of the setup test's storage lifetime.
class _InitialSetupProvider extends ReportProvider {
  Future<void> Function()? pendingSave;

  @override
  Future<void> onPersonalGatePassed() async {}

  @override
  Future<void> setStandaloneConfig(
    String username, {
    required String phoneNumber,
    bool isDemoMode = false,
    Future<bool> Function()? confirmAccountReset,
  }) {
    final result = Completer<void>();
    pendingSave = () {
      final write = super.setStandaloneConfig(
        username,
        phoneNumber: phoneNumber,
        isDemoMode: isDemoMode,
        confirmAccountReset: confirmAccountReset,
      );
      result.complete(write);
      return write;
    };
    return result.future;
  }
}

class _InquiryLauncher extends UrlLauncherPlatform {
  final opened = <Uri>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(Uri.parse(url));
    return true;
  }
}

class _SharedOpenProbe {
  int opens = 0, transferChecks = 0;
  bool transferComplete = false;
  final methods = <String>[];

  void install() {
    final old = DatabaseStorage.debugNativeBridge;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    DatabaseStorage.debugNativeBridge = true;
    var nextLease = 0;
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      methods.add(call.method);
      switch (call.method) {
        case 'dbResolve':
          final path = (call.arguments as Map)['path'] as String;
          if (path.endsWith('/community.db')) opens++;
          return {'path': path, 'family': path};
        case 'transferCommunityOpenAllowed':
          transferChecks++;
          return transferComplete;
        case 'dbConnect':
        case 'dbBorrow':
        case 'dbDrain':
        case 'dbExchange':
        case 'dbWrite':
          return 'fixture-lease-${++nextLease}';
        case 'dbCheck':
        case 'dbCheckExclusiveOpen':
        case 'dbTag':
        case 'dbRelease':
          return null;
        case 'dbEnsureDatabaseParent':
          return Directory((call.arguments as Map)['path'] as String).existsSync();
        default:
          throw StateError('unexpected storage call: ${call.method}');
      }
    });
    addTearDown(() {
      DatabaseStorage.debugNativeBridge = old;
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
    });
  }
}

Report _parkingFixture() => Report(
  id: 'fixture-parking',
  reportNumber: 'SPP-2611-0000031',
  name: '불법주정차신고',
  date: DateTime.now().toIso8601String().substring(0, 10),
  responseDate: '',
  agency: '',
  manager: '',
  status: '처리중',
  result: '처리중',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  attachedPhotos: 'https://example.invalid/photo.jpg',
);

Future<void> _resetDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

void main() {
  sqfliteFfiInit();
  // This widget fixture exercises SQLite on the host without a second
  // isolate competing for scheduling between fake-clock frames.
  databaseFactory = databaseFactoryFfiNoIsolate;
  late Directory dbDir;
  late CommunityAuthService previousAuth;

  setUp(() async {
    previousAuth = CommunityAuthService.instance;
    SharedPreferences.setMockInitialValues({});
    dbDir = await Directory.systemTemp.createTemp('first-run-screen-');
    await databaseFactory.setDatabasesPath(dbDir.path);
    await _resetDb();
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => null,
        );
  });

  tearDown(() async {
    CommunityAuthService.instance = previousAuth;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    StandaloneAuthService.stopKeepAlive();
    FirstRunMode.choice.value = null;
    await _resetDb();
    await dbDir.delete(recursive: true);
  });

  CommunityGate? liveGate;

  /// 화면 판정이 끝나면 앱을 내리고 게이트 확인 주기를 멈춘다(남은 타이머 0).
  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    liveGate?.stopPolling();
    liveGate = null;
    StandaloneAuthService.stopKeepAlive();
  }

  /// main.dart와 같은 배선의 실제 게이트로 앱 루트를 띄운다.
  Future<ReportProvider> pumpApp(
    WidgetTester tester,
    Map<String, Object> prefs, {
    SharingStartupPhase? sharingStartup,
    bool personalHome = false,
    Finder? expectedRoot,
    ReportProvider? personalProvider,
    Future<void> Function()? beforeMount,
    CommunityStore? sharedStore,
    bool wireModeChanges = false,
    CommunityAuthService? authService,
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    final provider = personalProvider ?? ReportProvider();
    await tester.runAsync(provider.init);
    final auth = authService ??
        (StubAuthService()
          ..setPhase(CommunityAccountPhase.disconnected)
          ..kakaoId = null);
    CommunityAuthService.instance = auth;
    final server = FakeAccountServer();
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: sharedStore,
      sharingStartup: sharingStartup,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      datasetGeneration: () => provider.accountConfigEpoch,
      officialAccountId: () async => provider.standaloneUsername.isEmpty
          ? null
          : provider.standaloneUsername,
      appMode: () => FirstRunMode.gateMode(
        demo: provider.isStandaloneDemo,
        configured: provider.isConfigured,
        savedMode: provider.appMode,
      ),
    );
    addTearDown(gate.dispose);
    if (wireModeChanges) {
      FirstRunMode.choice.addListener(gate.onAppModeChanged);
      addTearDown(() => FirstRunMode.choice.removeListener(gate.onAppModeChanged));
      void accountChanged() => gate.onAppModeChanged(
        reauthenticatedGeneration: provider.reauthenticatedAccountEpoch,
        onPersonalReauthenticated: provider.onPersonalGatePassed,
      );
      provider.addListener(accountChanged);
      addTearDown(() => provider.removeListener(accountChanged));
      unawaited(gate.refreshPersonal());
    }
    liveGate = gate;
    if (beforeMount != null) await tester.runAsync(beforeMount);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
          ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
        ],
        child: SafetyReportApp(
          serverVersionCheck: (_, _) async =>
              ServerConnectionResult.ok(normalizedUrl: 'http://test'),
          localOwnerIdentity: FakeLocalOwnerIdentity(memberId: 'k1'),
        ),
      ),
    );
    final root = expectedRoot ??
        (personalHome ? find.byType(MainNavigationScreen) : find.byType(SetupScreen));
    await pumpUntil(
      tester,
      () => root.evaluate().isNotEmpty &&
          (sharingStartup == null ? gate.isChecked : gate.personalChecked),
      reason: 'first screen chosen',
    );
    // 게이트의 개인 판정이 끝난 뒤 화면을 한 번 더 고르게 한다.
    await pumpUntil(
      tester,
      () => root.evaluate().isNotEmpty,
      reason: 'settled first screen',
    );
    return provider;
  }

  SetupScreen setup(WidgetTester tester) =>
      tester.widget<SetupScreen>(find.byType(SetupScreen));

  void expectFirstLogin(WidgetTester tester) {
    expect(setup(tester).accountRecovery, isFalse);
    expect(find.text(_relogin), findsNothing);
    expect(find.text('Demo 보기'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('personal-access-recovery')),
      findsNothing,
    );
    final pop = tester.widget<PopScope>(
      find
          .ancestor(of: find.byType(Scaffold).first, matching: find.byType(PopScope))
          .first,
    );
    expect(pop.canPop, isTrue, reason: '첫 로그인 화면은 뒤로 가기를 막지 않는다');
  }

  testWidgets('① 새로 설치: 평소의 첫 로그인 화면(다시 로그인 안내 없음)', (tester) async {
    final provider = await pumpApp(tester, {});
    expect(provider.isConfigured, isFalse);
    expectFirstLogin(tester);
    await closeApp(tester);
  });

  Future<void> submitOfficialLogin(WidgetTester tester, String user) async {
    await tester.enterText(find.widgetWithText(TextField, '아이디'), user);
    await tester.enterText(find.widgetWithText(TextField, '비밀번호'), 'synthetic');
    await tester.enterText(
      find.widgetWithText(TextField, '휴대폰번호'),
      '01012345678',
    );
    await tester.tap(find.text('로그인'));
    await pumpUntil(
      tester,
      () => FirstRunMode.choice.value != null,
      reason: 'official login and personal owner finish',
    );
    expect(await tester.runAsync(LocalDbService.dbOwner), 'k1');
  }

  Future<void> finishFirstSetup(
    WidgetTester tester,
    _InitialSetupProvider provider,
    String user,
  ) async {
    final proceed = find.descendant(
      of: find.byType(PermissionScreen),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Text &&
            (widget.data == '완료' || widget.data == '나중에 설정하기'),
      ),
    );
    await pumpUntil(
      tester,
      () => proceed.evaluate().isNotEmpty,
      reason:
          'the setup permissions open after readiness and owner confirmation',
    );
    await tester.ensureVisible(proceed);
    await tester.tap(proceed);
    const setupTimeout = Duration(seconds: 10);
    final elapsed = Stopwatch()..start();
    await pumpUntil(
      tester,
      () => provider.pendingSave != null,
      reason: 'the setup screen requests the settings save',
      timeout: setupTimeout - elapsed.elapsed,
    );
    final save = provider.pendingSave!;
    provider.pendingSave = null;
    // The real SQLite save can process its I/O completions continuously in
    // runAsync. Pump widget frames again once the save has finished.
    final saved = await tester.runAsync(() async {
      await save().timeout(setupTimeout - elapsed.elapsed);
      return true;
    });
    expect(saved, isTrue);
    await pumpUntil(
      tester,
      () =>
          provider.isConfigured &&
          find.byType(MainNavigationScreen).evaluate().isNotEmpty,
      reason: 'the existing settings save and dashboard opens',
      timeout: setupTimeout - elapsed.elapsed,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(AppPrefsKeys.standaloneUsername), user);
    expect(prefs.getString(AppPrefsKeys.standalonePhoneNumber), '01012345678');
    expect(liveGate!.canEnter, isFalse);
  }

  void mockFirstSetupLogin(List<String> loginAttempts) {
    SetupScreen.standaloneLoginOverride = (user, _) async {
      loginAttempts.add(user);
      StandaloneAuthService.invalidateOperations();
      final prefs = await SharedPreferences.getInstance();
      final sessionEpoch = 'fixture-login-${loginAttempts.length}';
      await prefs.setString(
        AppPrefsKeys.officialSessionEpoch,
        sessionEpoch,
      );
      await const FlutterSecureStorage().write(
        key: StandaloneAuthService.sessionStorageKey,
        value: OfficialSession(
          username: user,
          token: 'fixture',
          cookies: const {'JSESSIONID': 'fixture'},
          epoch: sessionEpoch,
        ).encode(),
      );
    };
    addTearDown(() => SetupScreen.standaloneLoginOverride = null);
    final oldOwner = LocalDbService.currentKakaoId;
    LocalDbService.currentKakaoId = () async => 'k1';
    addTearDown(() => LocalDbService.currentKakaoId = oldOwner);
  }

  testWidgets(
    'unavailable setup offers a real retry and opens the inquiry with available metadata',
    (tester) async {
      final launcher = _InquiryLauncher();
      final oldLauncher = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = launcher;
      final previousVersion = AppVersion.value;
      final previousPlatform = PermissionService.platformOverrideForTest;
      final messenger = tester.binding.defaultBinaryMessenger;
      const packageChannel = MethodChannel(
        'dev.fluttercommunity.plus/package_info',
      );
      const deviceChannel = MethodChannel(
        'com.fentanest.mysafetyreport/permissions',
      );
      var metadataAvailable = false;
      messenger.setMockMethodCallHandler(packageChannel, (_) async {
        if (!metadataAvailable) {
          throw PlatformException(code: 'metadata_unavailable');
        }
        return {'version': '2.8.0', 'buildNumber': '282'};
      });
      messenger.setMockMethodCallHandler(deviceChannel, (call) async {
        if (call.method != 'getDeviceModel') return null;
        if (!metadataAvailable) {
          throw PlatformException(code: 'metadata_unavailable');
        }
        return {
          'model': 'Fixture Phone',
          'release': '15',
          'name': 'Private name',
        };
      });
      addTearDown(() {
        UrlLauncherPlatform.instance = oldLauncher;
        AppVersion.value = previousVersion;
        PermissionService.platformOverrideForTest = previousPlatform;
        messenger.setMockMethodCallHandler(packageChannel, null);
        messenger.setMockMethodCallHandler(deviceChannel, null);
      });
      mockFirstSetupLogin([]);
      final probe = _SharedOpenProbe();
      try {
        final provider = await pumpApp(
          tester,
          {},
          sharingStartup: SharingStartupPhase.unavailable,
          wireModeChanges: true,
          beforeMount: () async => probe.install(),
        );
        var retries = 0;
        final gate = liveGate!;
        gate.retrySharingStartup = () async {
          retries++;
          gate.publishSharingStartup(SharingStartupPhase.preparing);
        };
        await submitOfficialLogin(tester, 'user1');
        expect(find.text('다시 확인'), findsOneWidget);
        expect(find.byType(StartupLoadingScreen), findsNothing);

        AppVersion.value = '2.7.9';
        PermissionService.platformOverrideForTest = TargetPlatform.android;
        final contact = find.text('문의하기');
        await tester.tap(contact);
        await pumpUntil(
          tester,
          () => launcher.opened.length == 1,
          reason: 'open inquiry with fallback metadata',
        );
        expect(launcher.opened.first.queryParameters, {
          'template': 'bug_report.yml',
          'title': '[버그] ',
          'app-version': '2.7.9',
          'mode': 'Standalone 모드',
          'platform': 'Android',
        });
        metadataAvailable = true;
        await tester.tap(contact);
        await pumpUntil(
          tester,
          () => launcher.opened.length == 2,
          reason: 'open inquiry with available metadata',
        );
        expect(launcher.opened.last.host, 'github.com');
        expect(
          launcher.opened.last.path,
          '/Fentanest/safetyreport-mobile/issues/new',
        );
        expect(launcher.opened.last.queryParameters, {
          'template': 'bug_report.yml',
          'title': '[버그] ',
          'app-version': '2.8.0 (빌드 282)',
          'mode': 'Standalone 모드',
          'platform': 'Android',
          'os-version': 'Android 15',
          'device-model': 'Fixture Phone',
        });
        expect(retries, 0);
        await tester.tap(find.text('다시 확인'));
        await tester.pump();
        expect(retries, 1);
        expect(gate.sharingStartup, SharingStartupPhase.preparing);
        expect(provider.isConfigured, isFalse);
        expect(probe.opens, 0);
      } finally {
        await closeApp(tester);
      }
    },
  );

  for (final (phase, reset) in [
    (SharingStartupPhase.waitingForWorker, false),
    (SharingStartupPhase.unavailable, false),
    (SharingStartupPhase.changedFamily, false),
    (SharingStartupPhase.ready, false),
    (SharingStartupPhase.ready, true),
  ]) {
    testWidgets(
      '${reset ? 'login after settings reset' : 'first login'} with sharing startup ${phase.name}',
      (tester) async {
        final probe = _SharedOpenProbe();
        final loginAttempts = <String>[];
        mockFirstSetupLogin(loginAttempts);
        final oldSchedule = ReportProvider.scheduleLoginCheckHook;
        ReportProvider.scheduleLoginCheckHook = () async {};
        addTearDown(() => ReportProvider.scheduleLoginCheckHook = oldSchedule);
        DbOptimize.resetForTest();
        MaintenanceService.resetForTest();
        addTearDown(DbOptimize.resetForTest);
        addTearDown(MaintenanceService.resetForTest);
        DbOptimize.startAllowed = () => false;
        SharingScope.resetForTest();
        addTearDown(SharingScope.resetForTest);
        final path = '${dbDir.path}/community.db';
        probe.install();
        Future<CommunityStore?> openPreparedStore() => tester.runAsync(
          () =>
              CommunityStore.open(path: path, scopeRoot: '${dbDir.path}/scope'),
        );
        CommunityStore? store;
        if (phase == SharingStartupPhase.ready) {
          probe.transferComplete = true;
          store = await openPreparedStore();
          SharingScope.install(SharingStatusService());
        }
        try {
          final provider = _InitialSetupProvider();
          await pumpApp(
            tester,
            {},
            sharingStartup: phase,
            sharedStore: store,
            wireModeChanges: true,
            personalProvider: provider,
          );
          expectFirstLogin(tester);
          await submitOfficialLogin(tester, 'user1');
          if (phase != SharingStartupPhase.ready) {
            expect(provider.isConfigured, isFalse);
            expect(probe.opens, 0);
            expect(probe.transferChecks, 0);
            expect(liveGate!.readySharedStore, isNull);
            expect(liveGate!.canEnter, isFalse);
            expect(find.byType(PermissionScreen), findsNothing);
            expect(find.byType(MainNavigationScreen), findsNothing);
          }
          if (phase == SharingStartupPhase.unavailable) {
            expect(
              find.text('이 휴대폰에서 지도 공유 준비를 마치지 못해 앱 설정을 저장하지 못했어요.'),
              findsOneWidget,
            );
            expect(find.byType(StartupLoadingScreen), findsNothing);
            expect(find.text('문의하기'), findsOneWidget);
            expect(find.text('다시 확인'), findsNothing);
            expect(
              (await SharedPreferences.getInstance()).getString(
                AppPrefsKeys.standaloneUsername,
              ),
              isNull,
            );
            await tester.tap(find.text('로그인 화면으로'));
            await pumpUntil(
              tester,
              () => find.byType(SetupScreen).evaluate().isNotEmpty,
              reason: 'return to the initial login from a closed setup',
            );
            expectFirstLogin(tester);
            expect(probe.opens, 0);
            return;
          }
          if (phase != SharingStartupPhase.ready) {
            expect(find.byType(StartupLoadingScreen), findsOneWidget);
            // The foreground assembly owns the open after successful F6.
            probe.transferComplete = true;
            store = await openPreparedStore();
            SharingScope.install(SharingStatusService());
            await liveGate!.attachStore(store!, refresh: false);
            liveGate!.publishSharingStartup(SharingStartupPhase.ready);
            unawaited(liveGate!.refreshNow());
          }
          await finishFirstSetup(tester, provider, 'user1');
          expect(loginAttempts, ['user1']);
          if (reset) {
            var resetFinished = false;
            unawaited(provider.resetConfig().then((_) => resetFinished = true));
            await pumpUntil(
              tester,
              () =>
                  resetFinished &&
                  find.byType(SetupScreen).evaluate().isNotEmpty,
              reason: 'settings reset returns to the first login',
            );
            expectFirstLogin(tester);
            await submitOfficialLogin(tester, 'user2');
            await finishFirstSetup(tester, provider, 'user2');
            expect(loginAttempts, ['user1', 'user2']);
          }
        } finally {
          await closeApp(tester);
          await pumpUntil(
            tester,
            () =>
                !LocalDbService.hasBackgroundWork &&
                !LocalDbService.fileOperationInProgress,
            reason: 'personal screen database work has drained',
          );
          await tester.runAsync(LocalDbService.closeDb);
          if (store != null) {
            await tester.runAsync(() => CommunityStore.closeForTest(path));
          }
        }
      },
    );
  }

  testWidgets(
    '② 2.7.5를 로그인 없이 쓰다 올라옴: 평소의 첫 로그인 화면',
    (tester) async {
      // 2.7.5는 공식 로그인에 성공한 뒤에만 아이디·실행 방식을 저장한다
      // (v2.7.5 setup_screen.dart _loginStandalone → setStandaloneConfig).
      // 로그인 없이 첫 화면만 본 사람은 둘 다 없고, 테마 등 다른 설정만 있을 수 있다.
      final provider = await pumpApp(tester, {
        AppPrefsKeys.themeMode: 'dark',
        AppPrefsKeys.showMapAddressLabels: true,
      });
      expect(provider.isConfigured, isFalse);
      expectFirstLogin(tester);
      await closeApp(tester);
    },
  );

  testWidgets(
    '③ 예전에 로그인했고 공식 세션이 사라짐: 계정 복구 화면과 "다시 로그인" 안내',
    (tester) async {
      final provider = await pumpApp(tester, {
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'user1',
        AppPrefsKeys.standalonePhoneNumber: '01000000000',
      });
      expect(provider.isConfigured, isTrue);
      expect(
        find.byKey(const ValueKey('personal-access-recovery')),
        findsOneWidget,
      );
      expect(setup(tester).accountRecovery, isTrue);
      expect(find.text(_relogin), findsOneWidget);
      expect(find.text('Demo 보기'), findsNothing);
      await closeApp(tester);
    },
  );

  testWidgets('personal owner mismatch does not enter home while sharing waits', (tester) async {
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        username: 'user1', token: 'fixture', cookies: {'JSESSIONID': 'fixture'}, epoch: 'fixture',
      ).encode(),
    });
    await tester.runAsync(() => LocalDbService.adoptOwnerIfEmpty('old-owner'));
    await pumpApp(tester, {
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
      AppPrefsKeys.standalonePhoneNumber: '01000000000',
      AppPrefsKeys.officialSessionEpoch: 'fixture',
      'local_owner_kakao_member_id_v1': 'different-owner',
    }, sharingStartup: SharingStartupPhase.waitingForWorker);
    expect(liveGate!.personalAllowed, isFalse);
    expect(liveGate!.personalStatus, PersonalAccessStatus.ownerQuarantined);
    expect(liveGate!.isChecked, isFalse);
    expect(find.byType(MainNavigationScreen), findsNothing);
    expect(setup(tester).accountRecovery, isTrue);
    await closeApp(tester);
  });

  for (final phase in [SharingStartupPhase.waitingForWorker, SharingStartupPhase.changedFamily, SharingStartupPhase.unavailable]) {
    testWidgets('checked personal data opens independently of shared ${phase.name}', (tester) async {
      var scheduled = 0;
      final drainCaptures = <PersonalOnlyCapture?>[];
      final previousSchedule = ReportProvider.scheduleLoginCheckHook;
      final previousDrain = ReportProvider.drainAndRefreshHook;
      addTearDown(() {
        ReportProvider.scheduleLoginCheckHook = previousSchedule;
        ReportProvider.drainAndRefreshHook = previousDrain;
      });
      ReportProvider.scheduleLoginCheckHook = () async => scheduled++;
      ReportProvider.drainAndRefreshHook = (capture) async => drainCaptures.add(capture);
      FlutterSecureStorage.setMockInitialValues({
        StandaloneAuthService.sessionStorageKey: const OfficialSession(
          username: 'user1', token: 'fixture', cookies: {'JSESSIONID': 'fixture'}, epoch: 'fixture',
        ).encode(),
      });
      await tester.runAsync(() => LocalDbService.adoptOwnerIfEmpty('local-owner'));
      final provider = await pumpApp(tester, {
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: 'user1',
        AppPrefsKeys.standalonePhoneNumber: '01000000000',
        AppPrefsKeys.officialSessionEpoch: 'fixture',
      }, sharingStartup: phase, personalHome: true);
      expect(liveGate!.personalAllowed, isTrue);
      expect(liveGate!.isChecked, isFalse);
      expect(liveGate!.canEnter, isFalse);
      expect(liveGate!.readySharedStore, isNull);
      await pumpUntil(tester, () => drainCaptures.isNotEmpty, reason: 'personal services started');
      expect(scheduled, 1);
      expect(drainCaptures.single?.reason, phase == SharingStartupPhase.unavailable
          ? PersonalOnlyReason.sharingStartupUnavailable
          : PersonalOnlyReason.sharingStartupWaiting);

      var openAttempts = 0;
      final previousOpen = SyncEngine.openCommunityStoreForTest;
      addTearDown(() => SyncEngine.openCommunityStoreForTest = previousOpen);
      SyncEngine.openCommunityStoreForTest = () async {
        openAttempts++;
        throw StateError('sync tried to read the shared store before F6');
      };
      await tester.runAsync(() async {
        final capture = drainCaptures.single!;
        final result = await SyncEngine.start(sharing: capture);
        expect(result.started, isFalse);
        final notice = await result.startNotice();
        expect(notice?.message, phase == SharingStartupPhase.unavailable
            ? "공유 준비를 마치지 못해 동기화를 시작할 수 없어요. 설정의 '버그 제보하기'로 알려 주세요."
            : '공유 준비를 확인하는 중이라 동기화를 잠시 미뤘어요. 확인이 끝나면 다시 눌러 주세요.');
        if (phase == SharingStartupPhase.unavailable) {
          var retries = 0;
          final gate = liveGate!;
          gate.retrySharingStartup = () async => retries++;
          final retry = await SyncEngine.start(sharing: capture);
          expect(retry.started, isFalse);
          expect(
            (await retry.startNotice())?.message,
            '공유 준비를 마치지 못해 동기화를 시작하지 못했어요. 다른 앱으로 갔다가 이 앱으로 돌아오면 공유 준비를 다시 확인해요. 그 뒤에 다시 눌러 주세요.',
          );
          expect(retries, 0);
          gate.didChangeAppLifecycleState(AppLifecycleState.resumed);
          expect(retries, 1);
        }
        expect(openAttempts, 0);
        await provider.fetchSummary();
      });
      await closeApp(tester);
    });
  }

  Future<void> preparePersonalStartup(WidgetTester tester) async {
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        username: 'user1',
        token: 'fixture',
        cookies: {'JSESSIONID': 'fixture'},
        epoch: 'fixture',
      ).encode(),
    });
    await tester.runAsync(
      () => LocalDbService.adoptOwnerIfEmpty('local-owner'),
    );
    SharingScope.resetForTest();
    DbOptimize.resetForTest();
    MaintenanceService.resetForTest();
    addTearDown(SharingScope.resetForTest);
    addTearDown(DbOptimize.resetForTest);
    addTearDown(MaintenanceService.resetForTest);
  }

  testWidgets('stored mandatory update locks the real root while sharing waits', (tester) async {
    await preparePersonalStartup(tester);
    final previous = UpdateRequirement.current.value;
    final version = UpdateRequirement.versionForTest;
    UpdateRequirement.versionForTest = '1.0.0';
    addTearDown(() {
      UpdateRequirement.current.value = previous;
      UpdateRequirement.versionForTest = version;
    });
    final probe = _SharedOpenProbe();
    try {
      await pumpApp(
        tester,
        {
          ..._starterPrefs,
          UpdateRequirement.prefsKey: jsonEncode(
            const UpdateRequirement(locked: true, minVersion: '2.0.0').toJson(),
          ),
        },
        sharingStartup: SharingStartupPhase.waitingForWorker,
        expectedRoot: find.byType(UpdateRequiredScreen),
        beforeMount: () async {
          probe.install();
          expect((await UpdateRequirement.load()).locked, isTrue);
        },
      );
      expect(liveGate!.readySharedStore, isNull);
      expect(find.byType(UpdateRequiredScreen), findsOneWidget);
      expect(find.byType(MainNavigationScreen), findsNothing);
      expect(probe.opens, 0);
      expect(probe.transferChecks, 0);
    } finally {
      await closeApp(tester);
    }
  });

  for (final phase in [
    SharingStartupPhase.waitingForWorker,
    SharingStartupPhase.unavailable,
  ]) {
    testWidgets('real personal startup does no shared I/O in ${phase.name}', (
      tester,
    ) async {
      final provider = _PersonalStartProvider();
      final report = _parkingFixture();
      final probe = _SharedOpenProbe();
      await preparePersonalStartup(tester);
      var schedules = 0;
      var photoStarts = 0;
      void observePhoto() {
        if (MaintenanceService.photoJob.value?.state == 'running') {
          photoStarts++;
        }
      }

      MaintenanceService.photoJob.addListener(observePhoto);
      final original = ReportProvider.scheduleLoginCheckHook;
      ReportProvider.scheduleLoginCheckHook = () async => schedules++;
      addTearDown(() {
        ReportProvider.scheduleLoginCheckHook = original;
        MaintenanceService.photoJob.removeListener(observePhoto);
      });
      try {
        expect(ReportProvider.drainAndRefreshHook, isNull);
        await pumpApp(
          tester,
          _starterPrefs,
          sharingStartup: phase,
          personalHome: true,
          personalProvider: provider,
          beforeMount: () async {
            await LocalDbService.upsertReport(
              report,
              'parking',
              '불법주정차신고-기타 불법주정차',
            );
            expect(await LocalDbService.pendingPhotoCount(), 1);
            await StandalonePendingQueueStore.append([report.reportNumber]);
            probe.install();
            final access = await checkPersonalAccess(
              officialAccountId: () async => 'user1',
            );
            expect(
              access.status,
              PersonalAccessStatus.ok,
              reason: '${probe.methods}',
            );
          },
        );
        await pumpUntil(
          tester,
          () => provider.settled,
          reason: 'real personal start and drain finished',
        );
        await tester.runAsync(() => LocalDbService.pendingPhotoCount());
        await tester.pump(const Duration(milliseconds: 100));
        expect(schedules, 1);
        expect(
          DbOptimize.manualStarter,
          isNull,
          reason: 'optimization is not installed before F6',
        );
        expect(DbOptimize.drainStarter, isNull);
        expect(
          photoStarts,
          0,
          reason: 'the eligible report does not start photo backfill before F6',
        );
        expect(
          StandalonePendingQueueStore.read(
            (await tester.runAsync(SharedPreferences.getInstance))!,
          ),
          [report.reportNumber],
        );
        expect(probe.opens, 0, reason: 'no CommunityStore.open before F6');
        expect(
          probe.transferChecks,
          0,
          reason: 'no native open checks before F6',
        );
      } finally {
        await closeApp(tester);
        MaintenanceService.stopForAccount();
        try {
          await pumpUntil(
            tester,
            () => !MaintenanceService.isRunning,
            reason: 'photo maintenance is idle before fixture teardown',
          );
        } finally {
          MaintenanceService.resumeForAccount();
        }
      }
    });
  }

  testWidgets(
    'ready on the real root resumes deferred work once without rescheduling login',
    (tester) async {
      await preparePersonalStartup(tester);
      final start = _PersonalStartProvider();
      final captures = <PersonalOnlyCapture?>[];
      var schedules = 0;
      final previousSchedule = ReportProvider.scheduleLoginCheckHook;
      final previousDrain = ReportProvider.drainAndRefreshHook;
      ReportProvider.scheduleLoginCheckHook = () async => schedules++;
      ReportProvider.drainAndRefreshHook = (capture) async =>
          captures.add(capture);
      addTearDown(() {
        ReportProvider.scheduleLoginCheckHook = previousSchedule;
        ReportProvider.drainAndRefreshHook = previousDrain;
      });
      final path = '${dbDir.path}/ready.db';
      const message = '준비가 끝난 뒤 읽는 저장된 공지';
      final previousNotice = ClientNotice.current.value;
      final previousVersion = ClientNotice.versionProvider;
      ClientNotice.current.value = null;
      ClientNotice.versionProvider = () async => '1.0.0';
      addTearDown(() {
        ClientNotice.current.value = previousNotice;
        ClientNotice.versionProvider = previousVersion;
      });
      final store = (await tester.runAsync(() async {
        final opened = await CommunityStore.open(
          path: path,
          scopeRoot: '$path.scope',
          factory: databaseFactoryFfi,
        );
        await opened.setMeta('client_notice', jsonEncode({
          ...ClientNotice.fallback,
          'level': 'info',
          'message': message,
          'min_version': {'pc': null, 'mobile': '99.0.0'},
        }));
        return opened;
      }))!;
      try {
        await pumpApp(
          tester,
          _starterPrefs,
          sharingStartup: SharingStartupPhase.waitingForWorker,
          personalHome: true,
          personalProvider: start,
        );
        await pumpUntil(
          tester,
          () => start.settled,
          reason: 'personal startup completes once',
        );
        expect(
          captures.single?.reason,
          PersonalOnlyReason.sharingStartupWaiting,
        );
        expect(ClientNotice.current.value, isNull);
        expect(find.text(message), findsNothing);
        SharingScope.install(SharingStatusService());
        DbOptimize.startAllowed = () => false;
        await tester.runAsync(
          () => liveGate!.attachStore(store, refresh: false),
        );
        liveGate!.publishSharingStartup(SharingStartupPhase.ready);
        await pumpUntil(
          tester,
          () => captures.length == 2,
          reason: 'the root resumes deferred queue on ready',
        );
        await pumpUntil(
          tester,
          () => find.text(message).evaluate().isNotEmpty,
          reason: 'the root loads the stored notice after sharing is ready',
        );
        expect(ClientNotice.current.value?['message'], message);
        liveGate!.publishSharingStartup(SharingStartupPhase.ready);
        await tester.pump(const Duration(milliseconds: 100));
        expect(captures, hasLength(2));
        expect(captures.last, isNull);
        expect(schedules, 1);
      } finally {
        await closeApp(tester);
        var optimized = false;
        final stop = DbOptimize.requestStop();
        if (stop != null) {
          unawaited(stop.whenComplete(() => optimized = true));
          await pumpUntil(
            tester,
            () => optimized,
            reason: 'optimization admission settles',
          );
        }
        await tester.runAsync(() => CommunityStore.closeForTest(path));
      }
    },
  );

  for (final selection in [false, true]) {
    testWidgets(
      '${selection ? 'selection' : 'manual'} sync checks startup before opening the shared store',
      (tester) async {
        final provider = _PersonalStartProvider();
        final probe = _SharedOpenProbe();
        await preparePersonalStartup(tester);
        final original = ReportProvider.scheduleLoginCheckHook;
        ReportProvider.scheduleLoginCheckHook = () async {};
        addTearDown(() => ReportProvider.scheduleLoginCheckHook = original);
        try {
          await pumpApp(
            tester,
            _starterPrefs,
            sharingStartup: SharingStartupPhase.waitingForWorker,
            personalHome: true,
            personalProvider: provider,
            beforeMount: () async => probe.install(),
          );
          await pumpUntil(
            tester,
            () => provider.settled,
            reason: 'personal startup settles',
          );
          final nav = Navigator.of(
            tester.element(find.byType(MainNavigationScreen)),
          );
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => selection
                  ? Scaffold(
                      body: SelectionActionBar(
                        selectedReports: [_parkingFixture()],
                        onCancel: () {},
                      ),
                    )
                  : const CrawlScreen(),
            ),
          );
          await tester.pumpAndSettle();
          final syncButton = find.text('동기화').last;
          if (!selection) {
            final crawl = tester.state<CrawlScreenState>(
              find.byType(CrawlScreen),
            );
            await pumpUntil(
              tester,
              () => crawl.infoLoadsIdleForTest,
              reason: 'the sync screen finishes loading',
            );
            // The status log can shorten the scrollable controls area.
            await tester.ensureVisible(syncButton);
            await tester.pumpAndSettle();
            expect(syncButton.hitTestable(), findsOneWidget);
          }
          final priorOpens = probe.opens;
          final priorChecks = probe.transferChecks;
          await tester.tap(syncButton);
          await pumpUntil(
            tester,
            () =>
                probe.opens > priorOpens ||
                find.text(_syncWaiting).evaluate().isNotEmpty,
            reason: 'user sees sync wait guidance',
          );
          expect(
            probe.opens,
            priorOpens,
            reason: 'sync action does not open the shared store',
          );
          expect(probe.transferChecks, priorChecks);
          expect(find.text(_syncWaiting), findsOneWidget);
        } finally {
          await closeApp(tester);
        }
      },
    );
  }

  for (final (name, retainedPlaceholder, reset) in [
    ('reaches first setup with an empty store', false, false),
    ('reaches first setup with a 280/281 placeholder', true, false),
    ('reaches setup again after resetting settings', false, true),
  ]) {
    testWidgets(
      'storage-only auth $name',
      (tester) async {
        final loginAttempts = <String>[];
        mockFirstSetupLogin(loginAttempts);
        final auth = CommunityAuthService(
          config: testAuthConfig(),
          storage: const FlutterSecureStorage(),
        );
        final previousBootstrap = AuthCommitFenceBindings.productBootstrap;
        var bootstrapCalls = 0;
        AuthCommitFenceBindings.productBootstrap = () async {
          bootstrapCalls++;
          throw const AuthFenceWait('sharing_not_allowed');
        };
        addTearDown(() {
          AuthCommitFenceBindings.productBootstrap = previousBootstrap;
          auth.state.dispose();
        });

        CommunityAssembly.resetForTest();
        MainProcessTransferEvidence.resetForTest();
        SharingScope.resetForTest();
        final probe = _SharedOpenProbe()..install();
        final provider = _InitialSetupProvider();
        final path = '${dbDir.path}/community.db';
        CommunityStore? store;
        try {
          await pumpApp(
            tester,
            {},
            sharingStartup: SharingStartupPhase.preparing,
            authService: auth,
            personalProvider: provider,
            wireModeChanges: true,
          );
          final gate = liveGate!;
          await tester.runAsync(
            () => CommunityAssembly.startForeground(
              gate: gate,
              runTransfer: (_) async => const TransferIntakeOutcome(
                NotTransferred('no shared files'),
              ),
              open: () async {
                probe.transferComplete = true;
                final opened = await CommunityStore.open(
                  path: path,
                  scopeRoot: '${dbDir.path}/scope',
                );
                store = opened;
                if (retainedPlaceholder) {
                  await opened.deactivateContext('mode_change');
                }
                return opened;
              },
              startSharingWork: provider.startSharingWork,
            ),
          );
          expect(bootstrapCalls, greaterThan(0));
          expect(auth.verifiedGateSession?.storageOnly, isTrue);
          expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
          expect(gate.sharingStartup, SharingStartupPhase.ready);
          expect(gate.state.state, 'mode_unselected');

          for (final state in [
            AppLifecycleState.inactive,
            AppLifecycleState.hidden,
            AppLifecycleState.paused,
            AppLifecycleState.hidden,
            AppLifecycleState.inactive,
            AppLifecycleState.resumed,
          ]) {
            tester.binding.handleAppLifecycleStateChanged(state);
            await tester.pump();
          }
          await submitOfficialLogin(tester, 'user1');
          await finishFirstSetup(tester, provider, 'user1');
          expect(provider.isConfigured, isTrue);
          expect(find.byType(StartupLoadingScreen), findsNothing);
          expect(loginAttempts, ['user1']);
          final context = await tester.runAsync(store!.context);
          if (retainedPlaceholder) {
            expect(context?['state'], 'inactive');
            expect([
              for (final key in [...contextFields, 'verified_at'])
                context?[key],
            ], everyElement(isNull));
          } else {
            expect(context, isNull);
          }
          await pumpUntil(
            tester,
            () => gate.isChecked,
            reason: 'verification settles again after saving personal settings',
          );
          final verdict = await tester.runAsync(
            () async => gate.deviceSharingVerdict,
          );
          expect(verdict?.state, isNot('verification_required'));
          if (reset) {
            Future<String?> readReceipt() async {
              var done = false;
              String? raw;
              unawaited(
                store!.meta(sharedScopeChangeRecordKey).then((value) {
                  raw = value;
                  done = true;
                }),
              );
              await pumpUntil(
                tester,
                () => done,
                reason: 'read the scope receipt',
              );
              return raw;
            }

            final receipt = await readReceipt();
            expect(receipt, isNotNull);
            var resetFinished = false;
            unawaited(provider.resetConfig().then((_) => resetFinished = true));
            await pumpUntil(
              tester,
              () =>
                  resetFinished && find.byType(SetupScreen).evaluate().isNotEmpty,
              reason: 'settings reset returns to the first login',
            );
            expectFirstLogin(tester);
            expect(provider.standaloneUsername, isEmpty);
            expect(await readReceipt(), receipt);
            // Restore the real signed-out session again, as on reopening the
            // app. resetConfig itself has just published an explicit logout.
            var restored = false;
            unawaited(
              gate.restoreStartupAuthentication().then((_) => restored = true),
            );
            await pumpUntil(
              tester,
              () => restored,
              reason: 'restore the signed-out session',
            );
            expect(auth.verifiedGateSession?.storageOnly, isTrue);
            await submitOfficialLogin(tester, 'user1');
            await finishFirstSetup(tester, provider, 'user1');
            expect(find.byType(StartupLoadingScreen), findsNothing);
            expect(loginAttempts, ['user1', 'user1']);
            await pumpUntil(
              tester,
              () => gate.isChecked,
              reason: 'verification settles after signing in again',
            );
          }
        } finally {
          await closeApp(tester);
          RawBackfillRuntime.stop();
          CommunityUploadController.instance.stop();
          AuthControlSharing.unbind();
          SharingScope.resetForTest();
          CommunityAssembly.resetForTest();
          MainProcessTransferEvidence.resetForTest();
          CloudAvailability.shared?.dispose();
          CloudAvailability.shared = null;
          await pumpUntil(
            tester,
            () =>
                !LocalDbService.hasBackgroundWork &&
                !LocalDbService.fileOperationInProgress,
            reason: 'first setup database work has drained',
          );
          await tester.runAsync(LocalDbService.closeDb);
          if (store != null) {
            await tester.runAsync(() => CommunityStore.closeForTest(path));
          }
        }
      },
    );
  }

  testWidgets('secure storage recovery renders only the recovery screen', (tester) async {
    var recovered = false;
    await tester.pumpWidget(SecureStorageRecoveryApp(
      readiness: SecureStorageReadiness.unavailable,
      onRecovered: () async { recovered = true; },
    ));
    expect(find.byType(SecureStorageRecoveryScreen), findsOneWidget);
    expect(find.byType(MainNavigationScreen), findsNothing);
    expect(recovered, isFalse);
  });
}
