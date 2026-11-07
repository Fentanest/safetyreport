import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import '../community/fake_account.dart';

class _StateGate extends CommunityGate {
  _StateGate(this.label) : super(configStatus: () => 'ok');
  String label;
  int refreshes = 0;
  @override GateState get state => GateState(state: label, canEnter: label == 'ok');
  @override bool get canEnter => label == 'ok';
  @override bool get clientServerCheckPending => false;
  @override Future<GateState> refreshNow({bool silent = false}) async { refreshes++; return state; }
}
void main() {
  setUp(() { SharedPreferences.setMockInitialValues({}); setUpSecureStorage(); });
  Future<_StateGate> card(WidgetTester t, String state) async {
    final gate = _StateGate(state);
    addTearDown(gate.dispose);
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: CommunityAccountCard(service: auth, gate: gate, accountClient: server.accountClient())))));
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 4));
    await t.pumpAndSettle();
    return gate;
  }
  testWidgets('normal consent entry stays visible', (t) async {
    await card(t, 'ok');
    expect(find.widgetWithText(OutlinedButton, '동의 내용 보기'), findsOneWidget);
  });
  for (final exit in ['back', 'x', 'bottom']) {
    testWidgets('pushed consent $exit returns and refreshes', (t) async {
      final gate = await card(t, exit == 'bottom' ? 'verification_required' : 'consent_required');
      final entry = find.textContaining(RegExp(r'^(공유 동의 확인|동의 내용 보기)$'));
      await t.ensureVisible(entry); await t.tap(entry); await t.pumpAndSettle();
      expect(find.byType(CommunityOnboardingScreen), findsOneWidget);
      if (exit == 'back') { await t.binding.handlePopRoute(); }
      if (exit == 'x') { await t.tap(find.byIcon(Icons.close)); }
      if (exit == 'bottom') {
        final close = find.byWidgetPredicate((w) => w is OutlinedButton && w.child is Text && ['닫기', '앱 종료'].contains((w.child as Text).data));
        // Recovery actions can be below the viewport.
        await t.ensureVisible(close); await t.tap(close);
      }
      await t.pumpAndSettle();
      expect(find.byType(CommunityOnboardingScreen), findsNothing);
      expect(find.byType(CommunityAccountCard), findsOneWidget);
      expect(gate.refreshes, greaterThan(0));
    });
  }
  testWidgets('actual outage offers retry instead of reconsent', (t) async {
    await card(t, 'cloud_unavailable');
    expect(find.widgetWithText(OutlinedButton, '다시 확인'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '공유 동의 확인'), findsNothing);
  });
  for (final st in ['consent_required', 'verification_required', 'cloud_unavailable']) {
    testWidgets('버튼 표시: $st', (t) async {
      await card(t, st);
      final needs = st == 'consent_required';
      expect(find.widgetWithText(FilledButton, '공유 동의 확인'), needs ? findsOneWidget : findsNothing);
      expect(find.widgetWithText(OutlinedButton, '다시 확인'), needs ? findsNothing : findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, '동의 내용 보기'), needs ? findsNothing : findsOneWidget);
    });
  }
}
