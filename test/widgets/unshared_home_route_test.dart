// 미공유 홈 진입 라우팅: `SafetyReportApp` → `_buildHome`의 미공유 분기가
// `UnsharedRebuildFlow`로 가는지(수리 `a56823b3`)를 실제 앱 경로로 지킨다.
// `UnsharedRebuildFlow`를 직접 띄우는 시험과 달리, 이 분기를
// `return const MainNavigationScreen();` 으로 되돌리면 안내 시험이 실패한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/rebuild/standalone_rebuild_runner.dart';
import 'package:safetyreport/main.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

/// 시험이 쓰는 기본 경로 DB를 닫고 지운다(ffi 기본 경로는 `.dart_tool` 아래라
/// git 추적 밖이다). DB 열고 닫기는 실제 시간대에서만 한다 — 가짜 시간대의
/// 시험 본문·setUp/tearDown에서 직접 기다리면 멈출 수 있다.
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

Future<ReportProvider> _providerWith(Map<String, Object> prefs) async {
  SharedPreferences.setMockInitialValues(prefs);
  final provider = ReportProvider();
  await provider.init();
  return provider;
}

Widget _app(ReportProvider provider, _UnsharedGate gate) => MultiProvider(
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

/// 실제 DB·저장소 I/O가 끝날 때까지 기다린다. 가짜 시간만 올리는 pump 으로는
/// 실제 I/O 뒤의 가짜 타이머 재시도가 돌지 않아, 실제 시간을 함께 쓴다.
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
    pathRoot = Directory.systemTemp.createTempSync('unshared-route-');
    // The default DB paths come from getDatabasesPath(): without this they are sqflite_common_ffi's
    // one folder shared by every test process of the checkout (parallel files collided on it).
    await databaseFactory.setDatabasesPath('${pathRoot.path}/databases');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _PrivatePaths(pathRoot.path);
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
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

  /// 실제 판정 재료를 깐다. 커뮤니티 저장소는 기본 경로에 미리 완전히
  /// 마이그레이션해 둔다(호스트에서 새로 만들 때 필요한 원 생성 기록은
  /// 시험 루트로 주입 — 앱이 여는 기본 경로는 그 뒤에 있는 파일만 본다).
  /// 연 채로 둔다: 앱의 `open()`이 캐시된 인스턴스를 그대로 쓰게 한다.
  /// [oldBackup]이면 개인 DB에 자료 흔적(`legacy_reset` 기록)을 남겨
  /// `required()==true`가 된다.
  Future<ReportProvider> seed({required bool oldBackup}) async {
    await _cleanDefaultDbs();
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    final db = await LocalDbService.db;
    if (oldBackup) {
      await db.insert('sync_meta', {
        'key': LocalDbService.legacyResetMetaKey,
        'value': '{"reset":"route-test"}',
      });
    }
    await CommunityStore.open(
      path: await _communityDefaultPath(),
      scopeRoot: '${pathRoot.path}/scope-root',
      factory: databaseFactoryFfi,
    );
    return provider;
  }

  testWidgets(
    'unshared + rebuild needed: guide via the home route, never a bare main',
    (tester) async {
      final provider =
          (await tester.runAsync(() => seed(oldBackup: true)))!;
      addTearDown(provider.dispose);
      try {
        final gate = _UnsharedGate();
        addTearDown(gate.dispose);
        await tester.pumpWidget(_app(provider, gate));
        await _pumpUntil(
          tester,
          () =>
              find.byType(StandaloneRebuildGuideScreen).evaluate().isNotEmpty,
          reason: '다시 불러오기 안내',
        );
        expect(find.byType(UnsharedRebuildFlow), findsOneWidget);
        expect(find.byType(StandaloneRebuildGuideScreen), findsOneWidget);
        expect(find.byType(MainNavigationScreen), findsNothing);
      } finally {
        await tester.runAsync(_cleanDefaultDbs);
      }
    },
  );

  testWidgets('unshared + nothing to reload: straight to main', (
    tester,
  ) async {
    final provider =
        (await tester.runAsync(() => seed(oldBackup: false)))!;
    addTearDown(provider.dispose);
    try {
      final gate = _UnsharedGate();
      addTearDown(gate.dispose);
      await tester.pumpWidget(_app(provider, gate));
      await _pumpUntil(
        tester,
        () => find.byType(MainNavigationScreen).evaluate().isNotEmpty,
        reason: '메인 화면',
      );
      expect(find.byType(UnsharedRebuildFlow), findsOneWidget);
      expect(find.byType(MainNavigationScreen), findsOneWidget);
      expect(find.byType(StandaloneRebuildGuideScreen), findsNothing);
    } finally {
      await tester.runAsync(_cleanDefaultDbs);
    }
  });
}
