import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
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

/// 게이트 판정과 마지막 서버 상태를 주입하는 가짜(표시값 시험용).
class _StatusGate extends CommunityGate {
  _StatusGate(this._label, this._canEnter, this._status)
    : super(configStatus: () => 'ok');

  final String _label;
  final bool _canEnter;
  final CommunityAccountStatus _status;

  @override
  GateState get state => GateState(state: _label, canEnter: _canEnter);

  @override
  bool get canEnter => _canEnter;

  @override
  CommunityAccountStatus? get lastStatus => _status;

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
}

/// 게이트 판정만 주입하는 가짜. 새 카드가 게이트 상태를 그대로 보이는지 본다.
class _StateGate extends CommunityGate {
  _StateGate(this._label, this._canEnter, {bool sharing = false})
    : _sharing = sharing,
      super(configStatus: () => 'ok');

  final String _label;
  final bool _canEnter;
  final bool _sharing;

  @override
  GateState get state => GateState(state: _label, canEnter: _canEnter);

  @override
  bool get canEnter => _canEnter;

  @override
  GateState get deviceSharingVerdict =>
      GateState(state: _label, canEnter: _sharing);

  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
}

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
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    await LocalDbService.adoptOwnerIfEmpty(auth.kakaoId);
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

  // D219: 카드는 게이트 판정을 따라간다 — 연동 중이면 공유 상태 표시+철회만,
  // 아니면 안내만. 공유 상태 표시('동의 상태' 값)는 아래 시험이 값으로 본다.
  for (final (state, canEnter, sharing) in [
    ('ok', true, true),
    ('consent_required', false, false),
    ('verification_required', false, false),
    ('cloud_unavailable', false, false),
    ('suspended', false, false),
    ('kakao_required', false, false),
  ]) {
    testWidgets('share card follows gate decision: $state', (tester) async {
      server = FakeAccountServer(status: () => statusJson());
      final g = _StateGate(state, canEnter, sharing: sharing);
      addTearDown(g.dispose);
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
      if (sharing) {
        expect(find.text('공유 중'), findsOneWidget);
        expect(find.text('동의 철회'), findsOneWidget);
        expect(find.text('카카오 계정으로 연결'), findsNothing);
        expect(find.text('카카오 로그아웃'), findsNothing);
        expect(find.text('공유 동의 확인'), findsNothing);
      } else {
        expect(
          find.textContaining('지도 탭의 "지도에 자료 공유하기"'),
          findsOneWidget,
        );
        expect(find.text('공유 중'), findsNothing);
        expect(find.text('동의 철회'), findsNothing);
        expect(find.text('카카오 계정으로 연결'), findsNothing);
        expect(find.text('카카오 로그아웃'), findsNothing);
        expect(find.text('공유 동의 확인'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
    });
  }

  // P1-5′(D219 "연동한 폰 — 공유 상태 표시"): 공유 섹션이 보이는 상태에서 '동의 상태'
  // 값이 서버 상태를 사용자 말로 옮긴다(원 상태 코드를 그대로 보이지 않는다).
  for (final (gateState, canEnter, consent, policy, label) in [
    ('ok', true, 'active', '2026-09-28.1', '동의함'),
    ('ok', true, 'active', 'old-policy', '다시 동의 필요'),
    ('ok', true, 'outdated', '2026-09-28.1', '다시 동의 필요'),
    ('ok', true, 'unknown_future_state', '2026-09-28.1', '확인 필요'),
    ('revoke_pending', false, 'revoked', '2026-09-28.1', '동의 안 함'),
  ]) {
    testWidgets('share status shows "$label" for $consent ($policy, $gateState)', (
      tester,
    ) async {
      server = FakeAccountServer(status: () => statusJson());
      final g = _StatusGate(
        gateState,
        canEnter,
        CommunityAccountStatus.parse(
          statusJson(consentState: consent, consentPolicy: policy),
        ),
      );
      addTearDown(g.dispose);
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
      expect(find.text('동의 상태'), findsOneWidget);
      expect(find.text(label), findsOneWidget);
      expect(find.text(consent), findsNothing, reason: '원 상태 코드를 보이지 않는다');
      await tester.pumpWidget(const SizedBox());
    });
  }

  // D219: 옛 동의 진입 버튼('공유 동의 확인'·'동의 내용 보기'·'다시 확인')은
  // 어떤 게이트 상태에서도 카드에 없다.
  for (final state in const [
    'consent_required',
    'verification_required',
    'cloud_unavailable',
    'suspended',
    'ok',
  ]) {
    testWidgets('no legacy consent entry on card: $state', (tester) async {
      server = FakeAccountServer(status: () => statusJson());
      final g = _StateGate(state, state == 'ok', sharing: state == 'ok');
      addTearDown(g.dispose);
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
      expect(find.text('공유 동의 확인'), findsNothing);
      expect(find.text('동의 내용 보기'), findsNothing);
      expect(find.text('다시 확인'), findsNothing);
      expect(
        find.textContaining('지도 탭의 "지도에 자료 공유하기"'),
        state == 'ok' ? findsNothing : findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    });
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
