// M1b/D25: 정식 consent proof — fresh·reconsent에서 proof 전송, 정책·epoch 무효화.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';

Widget _wrap({required CommunityGate gate, required Widget child}) {
  return MaterialApp(
    home: MultiProvider(
      providers: [ChangeNotifierProvider.value(value: gate)],
      child: child,
    ),
  );
}

CommunityGate _makeGate(StubAuthService auth, FakeAccountServer server) {
  final gate = CommunityGate(
    checkDataOwner: ownerOk,
    config: testAuthConfig(),
    auth: auth,
    store: null,
    accountClient: server.accountClient(),
    configStatus: () => 'ok',
    appMode: () => 'standalone',
    officialAccountId: () async => null,
  );
  addTearDown(gate.dispose);
  return gate;
}

void main() {
  setUp(() {
    setUpSecureStorage();
  });
  tearDown(() {
    CommunityOnboardingScreen.proofForTest = null;
  });

  group('isConsentProofStale (정책 판본·epoch 무효화)', () {
    const policy = CommunityPolicy(
      version: '2026-09-28.1',
      consentTextSha256: 'abc',
      consentText: '본문',
    );
    test('같은 정책·같은 epoch이면 fresh', () {
      expect(
        isConsentProofStale(
          proofPolicyVersion: '2026-09-28.1',
          proofHash: 'abc',
          proofLoginEpoch: 'e1',
          currentPolicy: policy,
          currentLoginEpoch: 'e1',
        ),
        isFalse,
      );
    });
    test('정책 버전이 바뀌면 stale', () {
      expect(
        isConsentProofStale(
          proofPolicyVersion: '2026-09-28.0',
          proofHash: 'abc',
          proofLoginEpoch: 'e1',
          currentPolicy: policy,
          currentLoginEpoch: 'e1',
        ),
        isTrue,
      );
    });
    test('해시가 바뀌면 stale', () {
      expect(
        isConsentProofStale(
          proofPolicyVersion: '2026-09-28.1',
          proofHash: 'other',
          proofLoginEpoch: 'e1',
          currentPolicy: policy,
          currentLoginEpoch: 'e1',
        ),
        isTrue,
      );
    });
    test('epoch이 바뀌면 stale', () {
      expect(
        isConsentProofStale(
          proofPolicyVersion: '2026-09-28.1',
          proofHash: 'abc',
          proofLoginEpoch: 'e1',
          currentPolicy: policy,
          currentLoginEpoch: 'e2',
        ),
        isTrue,
      );
    });
  });

  testWidgets('정식 fresh 동의는 proof를 만들어 보낸다(protocol 3)', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none', consentPolicy: null));
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    CommunityOnboardingScreen.proofForTest = (policy) async => 'proof-fresh-1';
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(
          gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pumpAndSettle();
    final body = jsonDecode(server.requests
        .lastWhere((r) => r.url.path.endsWith('/consent'))
        .body) as Map;
    expect(body['proof_id'], 'proof-fresh-1');
    expect(body['protocol'], 3);
  });

  testWidgets('reconsent에서도 proof를 만들어 보낸다', (tester) async {
    final auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    // 서버는 구버전에 동의한 상태 → 재동의 필요.
    final server = FakeAccountServer(
        status: () => statusJson(
            consentState: 'active',
            consentPolicy: '2026-09-27.0',
            consentHash: sha256.convert(utf8.encode('옛 본문')).toString()));
    final gate = _makeGate(auth, server);
    await gate.refreshNow();
    CommunityOnboardingScreen.proofForTest =
        (policy) async => 'proof-reconsent-1';
    await tester.pumpWidget(_wrap(
      gate: gate,
      child: CommunityOnboardingScreen(
          gate: gate, auth: auth, accountClient: gate.accountClient),
    ));
    await tester.pumpAndSettle();
    // 재동의 화면에는 동의 버튼이 반드시 있어야 하며(P3-A 무조건 단언),
    // 누르면 proof付き protocol 3 요청 1회가 간다.
    final consentButton = find.widgetWithText(FilledButton, '동의하고 계속');
    expect(consentButton, findsOneWidget,
        reason: '재동의 화면에는 동의 버튼이 있어야 한다');
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(consentButton);
    await tester.tap(consentButton);
    await tester.pumpAndSettle();
    final bodies = server.requests
        .where((r) => r.url.path.endsWith('/consent'))
        .toList();
    expect(bodies, hasLength(1), reason: '재동의 요청 1회');
    final body = jsonDecode(bodies.single.body) as Map;
    expect(body['proof_id'], 'proof-reconsent-1');
    expect(body['protocol'], 3);
  });

  test('주입 없는 proof 진입은 설정 오류로 실패한다 (P1-A)', () async {
    // 시험 빌드에는 project number dart-define이 없으므로 실제 proof 진입은
    // 네트워크·기기 호출 전에 attestation_configuration_error로 막힌다.
    // 정식 빌드 누락을 위젯이 아닌 진입점 수준에서 검증한다.
    expect(v3CloudProject, 0,
        reason: 'test env must not inject a project number');
    const policy = CommunityPolicy(
      version: '2026-09-28.1',
      consentTextSha256: 'abc',
      consentText: '본문',
    );
    await expectLater(
      V3AppRuntime.consentProof(policy),
      throwsA(isA<V3Failure>().having(
          (e) => e.code, 'code', 'attestation_configuration_error')),
    );
  });
}
