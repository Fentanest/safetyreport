import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/notification_history_provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/kakao_logout.dart';
import 'package:safetyreport/services/local_db_service.dart';

import '../community/fake_account.dart';
import '../support/auth_protocol_adapter.dart';
import '../support/pump_until.dart';

const _oldSession =
    '{"v":1,"access_token":"old-access","refresh_token":"old-refresh",'
    '"expires_at":4102444800,"user_id":"old-user","kakao_id":"10001",'
    '"login_instance":"old-login","display_name":"기존계정","has_email":false,'
    '"connected_at":"2026-09-20T01:00:00Z","state":"active"}';

http.Response _json(Object body, [int status = 200]) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityAuthService previousAuth;
  late Future<String?> Function() previousKakaoId;
  late CommunityAuthService auth;
  late Map<String, String> secure;
  late FakeAccountServer server;
  late CommunityGate gate;
  late MockClient client;
  late List<http.Request> authRequests;
  Uri? launched;

  setUp(() async {
    installAuthProtocolAdapter();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    dir = await Directory.systemTemp.createTemp('d131-recovery-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    previousAuth = CommunityAuthService.instance;
    previousKakaoId = LocalDbService.currentKakaoId;
    LocalDbService.currentKakaoId = () async => '10002';
    // T 로그아웃 뒤 O 공유 세션이 있어도 빈 개인 DB는 주인 확인을 기다린다.
    final t = StubAuthService()..kakaoId = '10002';
    t.setPhase(CommunityAccountPhase.connected);
    await LocalDbService.adoptOwnerIfEmpty('10002');
    await (await LocalDbService.db).insert('reports', {
      'ID': 'd131-synthetic',
      'category': 'traffic',
    });
    expect(await KakaoLogout.wipesData(gate: null, auth: t), isTrue);
    expect(
      await KakaoLogout.run(
        gate: null,
        auth: t,
        wipes: true,
        // 명시 주입: 로그아웃 중 지우기 흐름의 community 열기를 시험 루트로 고정.
        wipe: (r) => LocalDbService.wipeReportData(
          r,
          scopeRoot: '${dir.path}/scope',
        ),
      ),
      isNull,
    );
    expect(await LocalDbService.dbOwner(), isNull);
    expect(await (await LocalDbService.db).query('reports'), isEmpty);
    secure = {CommunityAuthService.sessionKey: _oldSession};
    FlutterSecureStorage.setMockInitialValues(secure);
    authRequests = [];
    launched = null;
    client = MockClient((request) async {
      authRequests.add(request);
      if (request.url.path.endsWith('/token')) {
        return _json({
          'access_token': 'new-access',
          'refresh_token': 'new-refresh',
          'expires_in': 3600,
        });
      }
      if (request.url.path.endsWith('/user')) {
        return _json({
          'id': 'new-user',
          'identities': [
            {'provider': 'kakao', 'id': '10002'},
          ],
          'user_metadata': {'nickname': '새카카오계정'},
        });
      }
      return http.Response('', 204);
    });
    auth = CommunityAuthService(
      config: testAuthConfig(),
      client: client,
      launcher: (uri) async {
        launched = uri;
        return true;
      },
    );
    CommunityAuthService.instance = auth;
    await auth.load();
    server = FakeAccountServer();
    final accountClient = CommunityAccountClient(
      supabaseUrl: testAuthConfig().supabaseUrl,
      publishableKey: testAuthConfig().publishableKey,
      client: MockClient((request) async {
        if (request.url.path.endsWith('/connections') &&
            request.headers['authorization'] == 'Bearer old-access') {
          return _json({
            'error': {'code': 'official_account_taken', 'message': 'untrusted'},
          }, 409);
        }
        return server.client.post(
          request.url,
          headers: request.headers,
          body: request.body,
        );
      }),
    );
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      accountClient: accountClient,
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official-fixture',
      deviceLabel: () => 'test',
      platformName: () => 'android',
    );
    await gate.refreshNow();
    expect(gate.state.state, 'verification_required');
    expect(await LocalDbService.dbOwner(), isNull);
  });

  tearDown(() async {
    LocalDbService.currentKakaoId = previousKakaoId;
    gate.dispose();
    client.close();
    server.client.close();
    CommunityAuthService.instance = previousAuth;
    clearAuthProtocolAdapter();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
  });

  Widget recovery() => const SetupScreen(
    key: ValueKey('official-account-recovery'),
    initialMode: AppMode.standalone,
    accountRecovery: true,
    offerKakaoSwitch: true,
    initialNotice: '다른 카카오 계정에 연결돼 있어요.',
  );

  Future<void> loginCandidate(WidgetTester tester) async {
    await tester.ensureVisible(
      find.byKey(const Key('setupKakaoSwitchAccount')),
    );
    await tester.tap(find.byKey(const Key('setupKakaoSwitchAccount')));
    await tester.pumpAndSettle();
    expect(launched?.queryParameters['prompt'], 'login');
    await tester.runAsync(
      () => auth.handleCallbackLink(
        'com.fentanest.mysafetyreport://auth/callback?code=new-fixture-code',
      ),
    );
    await tester.pumpAndSettle();
    expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
    expect(secure[CommunityAuthService.sessionKey], _oldSession);
    expect(await auth.getAccessToken(), 'old-access');
    expect(gate.canEnter, isFalse);
    expect(find.text('새카카오계정'), findsOneWidget);
    expect(find.textContaining('기존계정 계정이 이 계정으로 바뀌어요'), findsOneWidget);
  }

  testWidgets(
    'sharing recovery reaches the dashboard after separate local owner confirmation',
    (tester) async {
      final reports = ReportProvider();
      addTearDown(reports.dispose);
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ReportProvider>.value(value: reports),
            ChangeNotifierProvider<CommunityGate>.value(value: gate),
            ChangeNotifierProvider(
              create: (_) => NotificationHistoryProvider(),
            ),
          ],
          child: MaterialApp(
            home: ListenableBuilder(
              listenable: gate,
              builder: (_, _) => gate.canEnter
                  ? const Scaffold(body: DashboardScreen())
                  : recovery(),
            ),
          ),
        ),
      );
      await loginCandidate(tester);
      // Rechecking the old session must keep the recovery page while the candidate is pending.
      await tester.runAsync(gate.refreshNow);
      await tester.pumpAndSettle();
      expect(gate.state.state, 'verification_required');
      await tester.ensureVisible(find.text('이 계정으로 연결'));
      await tester.runAsync(() => tester.tap(find.text('이 계정으로 연결')));
      await pumpUntil(
        tester,
        () => auth.state.value.phase == CommunityAccountPhase.connected,
        reason: 'sharing account confirmed',
      );
      await tester.runAsync(gate.refreshNow);
      await tester.pumpAndSettle();
      expect(await tester.runAsync(LocalDbService.dbOwner), isNull);
      expect(gate.canEnter, isFalse);
      expect(server.count('/connections'), 0);
      await tester.runAsync(() async {
        // The local owner was separately confirmed in setup.
        await LocalDbService.adoptOwnerIfEmpty('10002');
        await gate.refreshNow();
      });
      await pumpUntil(
        tester,
        () => find.byType(DashboardScreen).evaluate().isNotEmpty,
        reason: 'recovered dashboard displayed',
      );
      expect(await tester.runAsync(LocalDbService.dbOwner), '10002');
      expect(gate.canEnter, isTrue);
      expect(find.byType(DashboardScreen), findsOneWidget);
      expect(find.byType(SetupScreen), findsNothing);
      expect(
        jsonDecode(secure[CommunityAuthService.sessionKey]!)['user_id'],
        'new-user',
      );
      expect(
        server.requests
            .where((r) => r.url.path.endsWith('/connections'))
            .last
            .headers['authorization'],
        'Bearer new-access',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'cancel candidate preserves existing session, recovery and typed official login',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: recovery()));
      await tester.enterText(
        find.widgetWithText(TextField, '아이디'),
        'typed-official-id',
      );
      await loginCandidate(tester);
      await tester.ensureVisible(find.text('취소'));
      // Wait for the button's async action (including the gate refresh), rather
      // than just pointer delivery, before inspecting the restored old session.
      final cancel = tester
          .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '취소'))
          .onPressed;
      expect(cancel, isNotNull);
      await tester.runAsync(() => Future<void>.sync(cancel!));
      await tester.pumpAndSettle();
      await tester.runAsync(gate.refreshNow);
      expect(secure[CommunityAuthService.sessionKey], _oldSession);
      expect(await tester.runAsync(LocalDbService.dbOwner), isNull);
      expect(auth.state.value.candidate, isNull);
      expect(gate.state.state, 'verification_required');
      expect(find.text('이 계정으로 연결'), findsNothing);
      expect(find.text('typed-official-id'), findsOneWidget);
      final logout = authRequests
          .where((r) => r.url.path.endsWith('/logout'))
          .single;
      expect(logout.headers['authorization'], 'Bearer new-access');
      expect(logout.url.queryParameters['scope'], 'local');
    },
  );

  testWidgets('no candidate keeps official login and account-switch behavior', (
    tester,
  ) async {
    await tester.pumpWidget(MaterialApp(home: recovery()));
    expect(find.text('이 계정으로 연결'), findsNothing);
    expect(find.byType(TextField), findsNWidgets(3));
    expect(find.text('다른 카카오 계정으로 로그인'), findsOneWidget);
    expect(find.text('Demo 보기'), findsNothing);
    expect(secure[CommunityAuthService.sessionKey], _oldSession);
  });

  testWidgets('mismatch recovery also shows a pending candidate', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await auth.startLogin();
      expect(
        await auth.handleCallbackLink(
          'com.fentanest.mysafetyreport://auth/callback?code=mismatch-fixture-code',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
    });
    expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
    await tester.pumpWidget(
      const MaterialApp(
        home: SetupScreen(
          initialMode: AppMode.standalone,
          accountRecovery: true,
          initialNotice: '연결한 안전신문고 계정과 달라요.',
        ),
      ),
    );
    expect(find.text('새카카오계정'), findsOneWidget);
    expect(find.text('이 계정으로 연결'), findsOneWidget);
    expect(find.text('취소'), findsOneWidget);
    expect(secure[CommunityAuthService.sessionKey], _oldSession);
  });

  for (final item in [
    (401, 'auth_required'),
    (403, 'auth_required'),
    (403, 'kakao_required'),
  ]) {
    test(
      'auth error ${item.$1}/${item.$2} maps server English before display',
      () async {
        final api = CommunityAccountClient(
          supabaseUrl: testAuthConfig().supabaseUrl,
          publishableKey: testAuthConfig().publishableKey,
          client: MockClient(
            (_) async => _json({
              'error': {
                'code': item.$2,
                'message': 'A valid community sign-in is required.',
              },
            }, item.$1),
          ),
        );
        await expectLater(
          api.policy(accessToken: 'fixture'),
          throwsA(
            isA<CommunityAccountError>()
                .having(
                  (e) => e.message,
                  'message',
                  '카카오 로그인이 필요해요. 다시 로그인해 주세요.',
                )
                .having((e) => e.code, 'code unchanged', item.$2),
          ),
        );
      },
    );
  }

  testWidgets(
    'onboarding consent card shows Korean for the English sign-in error',
    (tester) async {
      final stubAuth = StubAuthService()
        ..setPhase(CommunityAccountPhase.connected);
      final api = CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: testAuthConfig().publishableKey,
        client: MockClient(
          (_) async => _json({
            'error': {
              'code': 'auth_required',
              'message': 'A valid community sign-in is required.',
            },
          }, 401),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CommunityOnboardingScreen(
            gate: gate,
            auth: stubAuth,
            accountClient: api,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('카카오 로그인이 필요해요. 다시 로그인해 주세요.'), findsOneWidget);
      expect(find.textContaining('A valid community sign-in'), findsNothing);
    },
  );
}
