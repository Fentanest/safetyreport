// 계정 복구 화면 라우팅(검수 권고): 연결 등록이 official_account_taken 으로 거절되면
// 게이트가 거절 원문 `writer:official_account_taken`을 저장하고(제품 경로 그대로),
// 리스너가 그 원문을 게이트 상태로 바꾼다(gateStateForAccessRejection). 그 상태로
// `SafetyReportApp` → `_buildHome`이 실제로 고르는 화면을 본다.
// - 개인 접근이 막힘 → 계정 복구 화면(`official-account-recovery`, 카카오 바꾸기 제안).
// - 개인 접근이 열림 → '공유하지 않고 쓰기'(UnsharedRebuildFlow), 공유 판정은 거절.
// 개인 접근(canBrowse)만 시험이 정한다. 거절·저장·변환은 진짜 게이트가 한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';

/// 진짜 게이트. 개인 접근(canBrowse)만 시험이 정하고, 첫 확인(진짜 연결 거절)이 끝난 뒤
/// 앱이 부르는 다시 확인은 멈춘다(가짜 시간대에서 DB를 기다리지 않게).
class _RouteGate extends CommunityGate {
  _RouteGate({
    required super.auth,
    required super.store,
    required super.accountClient,
    required this.personalOpen,
  }) : super(
         config: testAuthConfig(),
         configStatus: () => 'ok',
         appMode: () => 'standalone',
         officialAccountId: () async => 'user1',
         checkDataOwner: ownerOk,
       );

  final bool personalOpen;
  bool frozen = false;

  @override
  bool get canBrowse => personalOpen;

  @override
  Future<GateState> refreshNow({bool silent = false}) async =>
      frozen ? state : super.refreshNow(silent: silent);

  @override
  void startPolling() {}
}

class _PrivatePaths extends PathProviderPlatform {
  _PrivatePaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

Future<String> _communityDefaultPath() async =>
    '${await getDatabasesPath()}/$communityStoreFileName';

Future<void> _cleanDefaultDbs() async {
  try {
    await LocalDbService.closeDb();
  } catch (_) {}
  try {
    await CommunityStore.closeForTest(await _communityDefaultPath());
  } catch (_) {}
  StandaloneRebuildRunner.instance.clear();
  for (final path in [
    await LocalDbService.getDbPath(),
    await _communityDefaultPath(),
  ]) {
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      try {
        await File('$path$suffix').delete();
      } catch (_) {}
    }
  }
}

Widget _app(ReportProvider provider, CommunityGate gate) => MultiProvider(
  providers: [
    ChangeNotifierProvider<ReportProvider>.value(value: provider),
    ChangeNotifierProvider<CommunityGate>.value(value: gate),
    ChangeNotifierProvider(create: (_) => NotificationHistoryProvider()),
  ],
  child: SafetyReportApp(
    serverVersionCheck: (_, _) async =>
        ServerConnectionResult.ok(normalizedUrl: 'http://test'),
  ),
);

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() ready, {
  required String reason,
}) async {
  for (var n = 0; n < 600; n++) {
    if (ready()) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
  fail('Timed out waiting for $reason (600 pumps)');
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory pathRoot;
  late PathProviderPlatform previousPaths;

  setUp(() async {
    pathRoot = Directory.systemTemp.createTempSync('account-recovery-route-');
    // The default DB paths (LocalDbService.getDbPath, the default community store) come from
    // getDatabasesPath(). Without this they are sqflite_common_ffi's one folder for every test
    // process of the checkout, so a parallel test file holding standalone_reports.db made seed()
    // fail with DatabaseStorageBusy, and _cleanDefaultDbs deleted other files' databases.
    await databaseFactory.setDatabasesPath('${pathRoot.path}/databases');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PrivatePaths(pathRoot.path);
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (_) async => null,
        );
  });

  tearDown(() {
    PathProviderPlatform.instance = previousPaths;
    pathRoot.deleteSync(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    StandaloneAuthService.stopKeepAlive();
  });

  /// 설정을 마친 Standalone 폰 + 공유를 고른 상태. 커뮤니티 저장소는 기본 경로에 연다.
  /// 그 뒤 진짜 게이트 확인 1회: 서버가 연결 등록을 [code]로 거절한다.
  Future<(ReportProvider, _RouteGate, CommunityStore)> seed({
    required bool personalOpen,
    String code = 'official_account_taken',
  }) async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
      AppPrefsKeys.sharingSelected: true,
    });
    await _cleanDefaultDbs();
    final provider = ReportProvider();
    await provider.init();
    await LocalDbService.db;
    final store = await CommunityStore.open(
      path: await _communityDefaultPath(),
      scopeRoot: '${pathRoot.path}/scope-root',
      factory: databaseFactoryFfi,
    );
    final gate = _RouteGate(
      auth: StubAuthService()..setPhase(CommunityAccountPhase.connected),
      store: store,
      accountClient: FakeAccountServer(
        registerThrows: {'code': code, 'message': 'fixed failure'},
      ).accountClient(),
      personalOpen: personalOpen,
    );
    await gate.refreshNow();
    // 거절 신호(AccessEvidence.changed)를 받는 리스너가 끝날 때까지.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    gate.frozen = true;
    return (provider, gate, store);
  }

  testWidgets(
    'refused as official_account_taken + personal access closed: account recovery screen',
    (tester) async {
      final (provider, gate, store) = (await tester.runAsync(
        () => seed(personalOpen: false),
      ))!;
      addTearDown(provider.dispose);
      addTearDown(gate.dispose);
      try {
        // 제품 경로가 남긴 저장 원문은 접두사를 가진 그대로다.
        final stored = await tester.runAsync(
          () async => AccessEvidence(
            store,
            await SharedPreferences.getInstance(),
          ).rejection(),
        );
        expect(stored, 'writer:official_account_taken');
        await tester.pumpWidget(_app(provider, gate));
        await _pumpUntil(
          tester,
          () => find
              .byKey(const ValueKey('official-account-recovery'))
              .evaluate()
              .isNotEmpty,
          reason: '계정 복구 화면',
        );
        final screen = tester.widget<SetupScreen>(
          find.byKey(const ValueKey('official-account-recovery')),
        );
        expect(screen.accountRecovery, isTrue);
        expect(screen.offerKakaoSwitch, isTrue);
        expect(
          find.byKey(const ValueKey('personal-access-recovery')),
          findsNothing,
        );
        expect(find.byType(UnsharedRebuildFlow), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(_cleanDefaultDbs);
      }
    },
  );

  testWidgets(
    'same refusal + personal access open: "use without sharing", sharing reads as refused',
    (tester) async {
      final (provider, gate, store) = (await tester.runAsync(
        () => seed(personalOpen: true),
      ))!;
      addTearDown(provider.dispose);
      addTearDown(gate.dispose);
      try {
        expect(gate.state.state, 'official_account_taken');
        final decision = await tester.runAsync(
          () async => (await assembleSharingStatus(
            requireFreshSharing: () async => gate.state,
            store: store,
          ).check()).server,
        );
        expect(decision, SharingServerDecision.denied);
        await tester.pumpWidget(_app(provider, gate));
        await _pumpUntil(
          tester,
          () => find.byType(UnsharedRebuildFlow).evaluate().isNotEmpty,
          reason: '공유하지 않고 쓰기',
        );
        expect(
          find.byKey(const ValueKey('official-account-recovery')),
          findsNothing,
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(_cleanDefaultDbs);
      }
    },
  );
}
