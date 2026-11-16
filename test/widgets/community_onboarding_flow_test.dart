import 'package:shared_preferences/shared_preferences.dart';
// 온보딩 화면 — F01·F02·F03·F04·F07.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../community/fake_account.dart';

Widget _wrap({
  required CommunityGate gate,
  required Widget child,
}) {
  return MaterialApp(
    home: MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: gate),
      ],
      child: child,
    ),
  );
}

CommunityGate _makeGate(StubAuthService auth, FakeAccountServer server, {String appMode = 'standalone'}) {
  // 시험의 연결은 새 로그인으로 둔다(D216 묵은 세션 정리에서 제외).
  auth.connectedAt = DateTime.now().toUtc().toIso8601String();
  final gate = CommunityGate(
    checkDataOwner: ownerOk,
    config: testAuthConfig(),
    auth: auth,
    store: null,
    accountClient: server.accountClient(),
    configStatus: () => 'ok',
    appMode: () => appMode,
    officialAccountId: () async => null,
  );
  addTearDown(gate.dispose);
  return gate;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    // M1b/D25: 정식에서도 proof를 보내므로 위젯 시험은 attestation 대신 주입 proof를 쓴다.
    CommunityOnboardingScreen.proofForTest = (policy) async => 'test-proof-id';
  });
  tearDown(() {
    CommunityOnboardingScreen.proofForTest = null;
  });
  revokePendingOnboardingTests();

  testWidgets('F02: consent checkbox defaults to unchecked; [필수] tags present', (tester) async {
    final auth = StubAuthService();
    final server = FakeAccountServer();
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('[필수]'), findsNWidgets(2));
    expect(find.text('꼭 필요한 설정'), findsOneWidget);
    final checkbox = tester.widget<CheckboxListTile>(find.byType(CheckboxListTile));
    expect(checkbox.value, isFalse);
    final next = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음'));
    expect(next.enabled, isFalse);
  });

  testWidgets(
    'U2: startup preparing wait shows a preparing notice, never "로그인 만료"; real reauth still does',
    (tester) async {
      final auth = StubAuthService();
      final server = FakeAccountServer();
      final gate = _makeGate(auth, server);
      Future<void> pumpScreen() async {
        await tester.pumpWidget(
          _wrap(
            gate: gate,
            child: CommunityOnboardingScreen(
              gate: gate,
              auth: auth,
              accountClient: server.accountClient(),
            ),
          ),
        );
        await tester.pump();
      }

      auth.state.value = CommunityAuthState(
        CommunityAccountPhase.preparing,
        account: const CommunityAccountInfo(displayName: '테스터'),
        notice: '계정 연결 준비가 늦어지고 있어요. 잠시 뒤 다시 시도해 주세요.',
      );
      await pumpScreen();
      expect(find.textContaining('준비가 늦어지'), findsOneWidget);
      expect(find.textContaining('만료'), findsNothing);
      expect(find.textContaining('다시 로그인'), findsNothing);

      auth.setPhase(CommunityAccountPhase.reauthRequired);
      await tester.pump();
      expect(find.text('로그인이 만료됐어요. 다시 로그인해 주세요.'), findsOneWidget);
    },
  );

  testWidgets('F03: kakao success alone saves zero consent', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    final gate = _makeGate(auth, server);
    var nextCalls = 0;
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
          onNext: () async {
            nextCalls++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 카카오만 됐고 동의는 안 했으므로 다음은 비활성, 동의 API 호출 0.
    final next = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음'));
    expect(next.enabled, isFalse);
    expect(server.count('/consent'), 0);
    expect(nextCalls, 0);
  });

  testWidgets('F04: consent failure keeps incomplete with error', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null))
      ..consentThrows = {'code': 'contributor_suspended', 'message': '이 계정의 공유가 중지되어 있습니다.'};
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    expect(server.count('/consent'), 1);
    // 실패해도 체크는 남고 미완료 + 오류 표시.
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isTrue);
    expect(find.text('동의문 전문'), findsNothing); // 접혀 있음
    expect(
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음')).enabled,
      isFalse,
    );
  });

  testWidgets('consent success enables next; next re-verifies server', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    var consented = false;
    final server = FakeAccountServer(
        status: () => consented ? statusJson() : statusJson(consentState: 'none', consentPolicy: null))
      ..onConsent = () => consented = true;
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    expect(gate.state.state, 'consent_required');
    final statusCalls = server.statusCalls;
    var nextCalls = 0;
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
          onNext: () async {
            nextCalls++;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    expect(find.text('동의 완료'), findsOneWidget);
    final afterConsentCalls = server.statusCalls;
    expect(afterConsentCalls, statusCalls + 1,
        reason: '동의 저장은 성공 응답 뒤 서버 재검증 1회');
    await tester.ensureVisible(find.widgetWithText(FilledButton, '다음'));
    await tester.tap(find.widgetWithText(FilledButton, '다음'));
    await tester.pumpAndSettle();
    expect(nextCalls, 1);
    expect(server.statusCalls, afterConsentCalls,
        reason: '유효 캐시면 다음 이동 때 재로그인 요구 없음(F13)');
  });

  // 2026-09-27 dev 빌드: main.dart 가 accountClient 를 넘기지 않아 "커뮤니티 서버 설정이 없어 동의를 저장할 수 없습니다" 로 막혔다.
  // 앱과 같은 방식(gate.accountClient)으로 넘기면 서버에 동의가 저장된다.
  testWidgets('consent is saved through the gate account client, the way main.dart wires it', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    var consented = false;
    final server = FakeAccountServer(
        status: () => consented ? statusJson() : statusJson(consentState: 'none', consentPolicy: null))
      ..onConsent = () => consented = true;
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: gate.accountClient,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    expect(find.textContaining('커뮤니티 서버 설정이 없어'), findsNothing);
    expect(find.text('동의 완료'), findsOneWidget);
    expect(server.requests.where((r) => r.url.path.endsWith('/consent')), hasLength(1));
  });

  // 2026-09-27: 동의문은 중앙 `policy` 로 받는다 — 보인 본문의 버전·해시로 동의한다.
  testWidgets('the consent text comes from the center and the consent carries its hash', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null))
      ..policyText = '# 중앙 동의문\n\n중앙에서 받은 본문입니다.\n';
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('중앙에서 받은 본문입니다.'), findsOneWidget);
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    final body = jsonDecode(server.requests.lastWhere((r) => r.url.path.endsWith('/consent')).body) as Map;
    expect(body['policy_version'], '2026-09-28.1');
    expect(body['consent_text_sha256'], sha256.convert(utf8.encode(server.policyText)).toString(),
        reason: '서버가 알려 준 해시가 아니라 보인 본문의 해시');
  });

  testWidgets('a text that does not match its hash is never shown or consented to', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null))
      ..policyHashOverride = 'f' * 64;
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('동의 문서를 불러오지 못했어요'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).onChanged, isNull);
  });

  testWidgets('before Kakao login the text is not loaded; it loads once login completes', (tester) async {
    final auth = StubAuthService();
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.text('카카오 인증을 마치면 동의 문서를 불러와요.'), findsOneWidget);
    expect(server.count('/policy'), 0);
    auth.setPhase(CommunityAccountPhase.connected);
    await tester.pumpAndSettle();
    expect(server.count('/policy'), 1);
    expect(find.textContaining('시험용 동의문 본문'), findsOneWidget);
  });

  testWidgets('an account that already consented elsewhere shows it as done (no second consent)', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();  // 같은 카카오 계정이 서버(PC)에서 이미 동의함
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.text('동의 완료'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음')).enabled, isTrue);
    expect(server.count('/consent'), 0);
  });

  testWidgets('a changed text on consent (policy_mismatch) reloads the new text and asks again', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null))
      ..consentThrows = {'code': 'policy_mismatch', 'message': '바뀜'};
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    server.policyText = '# 바뀐 동의문\n';
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    expect(server.count('/policy'), 2, reason: '새 본문을 다시 받는다');
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value, isFalse, reason: '새 본문을 읽고 다시 체크');
    expect(find.textContaining('동의 문서가 바뀌었어요'), findsOneWidget);
  });

  testWidgets('a failed text load can be retried on the same screen', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null))
      ..policyFailures = 1;
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('consentPolicyRetry')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('consentPolicyRetry')));
    await tester.tap(find.byKey(const Key('consentPolicyRetry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('consentPolicyRetry')), findsNothing);
    expect(find.textContaining('시험용 동의문 본문'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).onChanged, isNotNull);
  });

  testWidgets('the consent text is shown expanded from the start', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final gate = _makeGate(auth, server);
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('시험용 동의문 본문'), findsOneWidget, reason: '펼치지 않고 동의하지 않게 처음부터 보인다');
  });

  test('sharing setup falls back to the gate account client', () {
    // 화면 조립부 회귀 방지: 공유 설정 화면이 client를 못 받으면 게이트의
    // accountClient로 동의를 저장한다(없으면 저장할 수 없다).
    final src = File('lib/screens/sharing_setup_screen.dart').readAsStringSync();
    expect(src, contains('accountClient ?? gate.accountClient'));
  });

  test('F07: OAuth callback drain works with no native handler (gate irrelevant)', () async {
    var links = 0;
    CommunityAuthLinkChannel.start((_) async {
      links++;
    });
    await CommunityAuthLinkChannel.drain();
    await CommunityAuthLinkChannel.drainInitial();
    expect(links, 0);
  });

  test('F01: no skip/later actions in onboarding source', () {
    // 생략·연기 동작 없음 — 화면 소스에 건너뛰기 문구가 없다.
    final src = File('lib/screens/community_onboarding_screen.dart').readAsStringSync();
    expect(src, isNot(contains('건너뛰기')));
    expect(src, isNot(contains('나중에 설정')));
  });
}

void revokePendingOnboardingTests() {
  testWidgets('revoke pending without a session: 철회 처리 중, no consent card, 다음 disabled', (
    tester,
  ) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.reauthRequired);
    final server = FakeAccountServer();
    late Directory tmp;
    late String dbPath;
    late CommunityStore store;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      tmp = await Directory.systemTemp.createTemp('onb_revoke');
      dbPath = '${tmp.path}/community.db';
      store = await CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi);
    });
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(() async {
      CommunityReset.pauseForegroundRetry();
      gate.dispose();
      await tester.runAsync(() async {
        await CommunityStore.closeForTest(dbPath);
        await tmp.delete(recursive: true);
      });
    });
    await tester.runAsync(() async {
      auth.setPhase(CommunityAccountPhase.connected);
      await CommunityReset.begin(store, 'g', auth: auth, client: server.accountClient());
      auth.setPhase(CommunityAccountPhase.reauthRequired);
      for (var i = 0; i < 3; i++) {
        await gate.refreshNow();
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    });
    expect(gate.state.state, 'revoke_pending');
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('철회하는 중이에요'), findsWidgets);
    expect(find.text('[필수]'), findsOneWidget, reason: '동의 카드는 숨기고 카카오 카드만');
    expect(find.byType(CheckboxListTile), findsNothing);
    final next = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음'));
    expect(next.enabled, isFalse);
  });
  testWidgets('revoke pending with a live session and active consent: 다음 stays disabled', (
    tester,
  ) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    late Directory tmp;
    late String dbPath;
    late CommunityStore store;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      tmp = await Directory.systemTemp.createTemp('onb_revoke');
      dbPath = '${tmp.path}/community.db';
      store = await CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi);
    });
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(() async {
      CommunityReset.pauseForegroundRetry();
      gate.dispose();
      await tester.runAsync(() async {
        await CommunityStore.closeForTest(dbPath);
        await tmp.delete(recursive: true);
      });
    });
    await tester.runAsync(() async {
      await gate.refreshNow();
      await gate.recordLocalRevocation(client: server.accountClient());
    });
    expect(gate.state.state, 'revoke_pending');
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('철회하는 중이에요'), findsWidgets);
    expect(find.text('[필수]'), findsOneWidget, reason: '동의 카드는 숨기고 카카오 카드만');
    expect(find.byType(CheckboxListTile), findsNothing);
    final next = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음'));
    expect(next.enabled, isFalse);
  });
  testWidgets('revoke pending while logged in as another Kakao account: names the pending account and offers logout', (
    tester,
  ) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    late Directory tmp;
    late String dbPath;
    late CommunityStore store;
    await tester.runAsync(() async {
      sqfliteFfiInit();
      tmp = await Directory.systemTemp.createTemp('onb_revoke_other');
      dbPath = '${tmp.path}/community.db';
      store = await CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi);
    });
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(() async {
      CommunityReset.pauseForegroundRetry();
      gate.dispose();
      await tester.runAsync(() async {
        await CommunityStore.closeForTest(dbPath);
        await tmp.delete(recursive: true);
      });
    });
    await tester.runAsync(() async {
      await gate.refreshNow();
      await gate.recordLocalRevocation(client: server.accountClient());
      final item = (await CommunityReset.pending(store))!;
      item['account'] = 'another-fp';
      // 다른 카카오 계정 = 다른 회원번호(D282-1: 같은 회원번호의 새 계정은 같은 사람이라 대기를 끝낸다).
      item['kakao_id'] = '910099';
      item['display_name'] = '철회계정';
      item['next_attempt_at'] = DateTime.now().millisecondsSinceEpoch / 1000 + 3600;
      await store.setMeta('revoke_pending', jsonEncode(item));
      gate.invalidate('poll');
      await gate.refreshNow();
    });
    expect(gate.revokeAccountMismatch, isTrue);
    await tester.pumpWidget(
      _wrap(
        gate: gate,
        child: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: server.accountClient(),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const Key('revokeAccountMismatch')), findsOneWidget);
    expect(find.textContaining('철회 중인 계정(철회계정)으로 로그인해야 철회를 마칠 수 있어요'), findsOneWidget);
    expect(find.text('로그아웃'), findsWidgets);
  });
  group('설정에서 얹어 연 동의 확인 화면(returnable)', () {
    Future<void> openOver(WidgetTester tester, {required bool returnable}) async {
      final auth = StubAuthService();
      final server = FakeAccountServer();
      final gate = _makeGate(auth, server);
      await tester.pumpWidget(
        _wrap(
          gate: gate,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Text('앱 홈'),
              floatingActionButton: FloatingActionButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => CommunityOnboardingScreen(
                      gate: gate,
                      auth: auth,
                      accountClient: server.accountClient(),
                      returnable: returnable,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      expect(find.text('꼭 필요한 설정'), findsOneWidget);
    }

    testWidgets('뒤로 가기는 이전 화면으로 돌아간다', (tester) async {
      await openOver(tester, returnable: true);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('꼭 필요한 설정'), findsNothing);
      expect(find.text('앱 홈'), findsOneWidget);
    });

    testWidgets('X(닫기)도 이전 화면으로 돌아간다', (tester) async {
      await openOver(tester, returnable: true);
      await tester.tap(find.byTooltip('닫기'));
      await tester.pumpAndSettle();
      expect(find.text('앱 홈'), findsOneWidget);
    });

    testWidgets('returnable 이 아니면 기존대로 뒤로 가기가 화면을 닫지 않는다', (tester) async {
      await openOver(tester, returnable: false);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('꼭 필요한 설정'), findsOneWidget);
    });
  });
}
