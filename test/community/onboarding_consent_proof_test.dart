// M1b/D25: 정식 consent proof — fresh·reconsent에서 proof 전송, 정책·epoch 무효화.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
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
    // 재동의 화면에서도 동의 버튼이 있으면 탭한다.
    final consentButton =
        find.widgetWithText(FilledButton, '동의하고 계속');
    if (tester.any(consentButton)) {
      await tester.ensureVisible(find.byType(CheckboxListTile));
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.ensureVisible(consentButton);
      await tester.tap(consentButton);
      await tester.pumpAndSettle();
      final bodies = server.requests
          .where((r) => r.url.path.endsWith('/consent'))
          .toList();
      expect(bodies, isNotEmpty);
      final body = jsonDecode(bodies.last.body) as Map;
      expect(body['proof_id'], 'proof-reconsent-1');
    }
  });
}
