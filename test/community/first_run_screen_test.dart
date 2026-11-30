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
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/first_run_mode.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/secure_storage_recovery_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';
import 'fake_account.dart';

const _relogin = '안전신문고에 다시 로그인해 주세요.';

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
  databaseFactory = databaseFactoryFfi;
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
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    final provider = ReportProvider();
    await tester.runAsync(provider.init);
    final auth = StubAuthService()
      ..setPhase(CommunityAccountPhase.disconnected)
      ..kakaoId = null;
    CommunityAuthService.instance = auth;
    final server = FakeAccountServer();
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: null,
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
    liveGate = gate;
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
    final root = personalHome ? find.byType(MainNavigationScreen) : find.byType(SetupScreen);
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
            '공유 준비를 마치지 못해 동기화를 미뤘어요. 잠시 뒤 이 앱으로 돌아오면 공유 준비를 다시 확인해요.',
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
