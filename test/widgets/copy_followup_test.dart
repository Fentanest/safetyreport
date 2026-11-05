import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/kakao_logout.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late StubAuthService auth;
  late FakeAccountServer server;
  CommunityGate? gate;
  late Future<bool> Function()? oldRefresh;

  setUp(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => call.method == 'getDeviceName' ? '시험 휴대폰' : null,
        );
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    dir = await Directory.systemTemp.createTemp('copy-followup-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open();
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    oldRefresh = CommunityUploadHooks.refreshServerCompleted;
  });

  tearDown(() async {
    gate?.dispose();
    gate = null;
    server.client.close();
    CommunityUploadHooks.refreshServerCompleted = oldRefresh;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
  });

  CommunityGate createGate() => gate = CommunityGate(
    config: testAuthConfig(),
    auth: auth,
    store: store,
    accountClient: server.accountClient(),
    configStatus: () => 'ok',
    appMode: () => 'standalone',
    officialAccountId: () async => 'official-fixture',
    deviceLabel: () => 'fixture',
    platformName: () => 'android',
  );

  for (final (state, policy, label) in [
    ('active', '2026-09-28.1', '동의함'),
    ('none', '2026-09-28.1', '동의 안 함'),
    ('revoked', '2026-09-28.1', '동의 안 함'),
    ('outdated', '2026-09-28.1', '다시 동의 필요'),
    ('active', 'old-policy', '다시 동의 필요'),
    ('unknown_future_state', '2026-09-28.1', '확인 필요'),
  ]) {
    testWidgets(
      'share card translates $state ($policy) without changing status',
      (tester) async {
        server = FakeAccountServer(
          status: () => statusJson(consentState: state, consentPolicy: policy),
        );
        final g = createGate();
        await tester.runAsync(g.refreshNow);
        expect(g.lastStatus?.consentState, state);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: CommunityAccountCard(
                  service: auth,
                  gate: g,
                  accountClient: server.accountClient(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('카카오 계정'), findsOneWidget);
        expect(find.text(label), findsOneWidget);
        expect(find.text(state), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'logout clears prior manifest error and makes no new list request',
    (tester) async {
      server = FakeAccountServer();
      var calls = 0;
      CommunityUploadHooks.refreshServerCompleted = () async {
        calls++;
        return false;
      };
      final g = createGate();
      await tester.runAsync(g.refreshNow);
      expect(g.manifestError, isNotNull);
      expect(calls, 1);
      final statusCalls = server.statusCalls;
      await tester.runAsync(() async {
        expect(
          await KakaoLogout.run(gate: g, auth: auth, wipes: false),
          isNull,
        );
        await g.refreshNow();
      });
      expect(g.manifestError, isNull);
      expect(calls, 1);
      expect(server.statusCalls, statusCalls);
      await tester.pumpWidget(
        MaterialApp(
          home: CommunityOnboardingScreen(
            auth: auth,
            gate: g,
            accountClient: server.accountClient(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('꼭 필요한 설정'), findsOneWidget);
      expect(find.textContaining('서버에 공유된 목록'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'manifest failure finishing after logout does not restore the error',
    () async {
      server = FakeAccountServer();
      final reached = Completer<void>();
      final finish = Completer<bool>();
      var calls = 0;
      CommunityUploadHooks.refreshServerCompleted = () {
        calls++;
        reached.complete();
        return finish.future;
      };
      final g = createGate();
      final pending = g.refreshNow();
      await reached.future;
      auth.setPhase(CommunityAccountPhase.disconnected);
      finish.complete(false);
      await pending;
      await g.refreshNow();
      expect(g.manifestError, isNull);
      expect(g.canEnter, isFalse);
      expect(calls, 1);
    },
  );
}
