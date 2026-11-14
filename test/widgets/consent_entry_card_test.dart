// D219: 설정 카드는 연동 진입이 아니라 안내·철회만 한다. 옛 동의 진입
// (공유 동의 확인·동의 내용 보기·다시 확인)은 지도 탭 흐름으로 옮겼다.
// 공유 중인 폰의 섹션 동작은 community_share_card_test.dart가 맡는다.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import '../community/fake_account.dart';

class _StateGate extends CommunityGate {
  _StateGate(this.label) : super(configStatus: () => 'ok');
  String label;
  int refreshes = 0;
  @override
  GateState get state => GateState(state: label, canEnter: label == 'ok');
  @override
  bool get canEnter => label == 'ok';
  @override
  bool get clientServerCheckPending => false;
  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    return state;
  }

  @override
  void startPolling() {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });
  Future<CommunityGate> card(WidgetTester t, String state) async {
    final gate = _StateGate(state);
    addTearDown(gate.dispose);
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    auth.connectedAt = DateTime.now().toUtc().toIso8601String();
    final server = FakeAccountServer();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommunityAccountCard(
              service: auth,
              gate: gate,
              accountClient: server.accountClient(),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 4));
    await t.pumpAndSettle();
    return gate;
  }

  testWidgets('공유 중이 아니면 안내만 보이고 옛 동의 진입이 없다', (t) async {
    for (final st in ['consent_required', 'verification_required', 'cloud_unavailable', 'kakao_required']) {
      await card(t, st);
      expect(
        find.textContaining('지도 탭의 "지도에 자료 공유하기"'),
        findsOneWidget,
        reason: st,
      );
      expect(find.widgetWithText(FilledButton, '공유 동의 확인'), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '동의 내용 보기'), findsNothing);
      expect(find.widgetWithText(OutlinedButton, '다시 확인'), findsNothing);
      expect(find.byType(CommunityAccountCard), findsOneWidget);
      await t.pumpWidget(Container());
    }
  });

  testWidgets('공유 중이면 상태와 동의 철회만 보인다', (t) async {
    await card(t, 'ok');
    expect(find.text('동의 철회'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '공유 동의 확인'), findsNothing);
    expect(find.widgetWithText(OutlinedButton, '동의 내용 보기'), findsNothing);
    expect(find.text('카카오 로그아웃'), findsNothing);
  });
}
