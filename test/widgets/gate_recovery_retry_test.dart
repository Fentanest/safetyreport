// 2026-11-08 폴드: '꼭 필요한 설정' 화면의 재시도가 반응이 없어 보였고, 휴대폰 안의 문제인데
// '서버에서 필수 설정을 확인하지 못했어요'가 떴다. 재시도는 진행을 보이고, 실패하면 무엇이 안 됐는지 다시 보인다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../community/fake_account.dart';

class _RetryGate extends CommunityGate {
  _RetryGate(this.current) : super(configStatus: () => 'ok');
  GateState current;
  Completer<GateState>? pending;
  int refreshes = 0;
  bool checking = false;
  bool checked = true;
  @override
  GateState get state => current;
  @override
  bool get canEnter => current.canEnter;
  @override
  bool get isChecking => checking;
  @override
  bool get isChecked => checked;
  @override
  bool get clientServerCheckPending => false;
  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    if (silent) return current;
    final p = pending = Completer<GateState>();
    checking = true;
    notifyListeners();
    final next = await p.future;
    current = next;
    checking = false;
    notifyListeners();
    return next;
  }
}

const _dbBusy = GateState(
  state: 'verification_required',
  canEnter: false,
  reasons: ['data_owner_unverified', 'local_db_unavailable'],
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });

  Future<_RetryGate> open(WidgetTester t, GateState state) async {
    final gate = _RetryGate(state);
    addTearDown(gate.dispose);
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    await t.pumpWidget(
      MaterialApp(
        home: CommunityOnboardingScreen(
          gate: gate,
          auth: auth,
          accountClient: FakeAccountServer().accountClient(),
          returnable: true,
        ),
      ),
    );
    await t.pumpAndSettle();
    return gate;
  }

  testWidgets('a phone-side DB problem is not shown as a server problem', (t) async {
    await open(t, _dbBusy);
    expect(find.textContaining('이 휴대폰에 저장된 신고를 지금 열지 못했어요'), findsOneWidget);
    expect(find.textContaining('서버에서 필수 설정'), findsNothing);
    expect(find.textContaining('껐다'), findsNothing);
    expect(find.textContaining('다시 시작'), findsNothing);
  });

  testWidgets('retry shows progress, then says the retry did not fix it', (t) async {
    final gate = await open(t, _dbBusy);
    final retry = find.byKey(const Key('communityGateRetry'));
    await t.ensureVisible(retry);
    await t.tap(retry);
    await t.pump();
    expect(find.text('확인 중…'), findsOneWidget);
    expect(t.widget<OutlinedButton>(retry).onPressed, isNull, reason: '확인 중에는 다시 누를 수 없다');
    gate.pending!.complete(_dbBusy);
    await t.pumpAndSettle();
    expect(find.text('확인 중…'), findsNothing);
    expect(find.byKey(const Key('communityGateRetryNote')), findsOneWidget);
    expect(find.textContaining('다시 확인했지만 아직 해결되지 않았어요'), findsOneWidget);
  });

  testWidgets('a retry that passes leaves no failure note', (t) async {
    final gate = await open(t, _dbBusy);
    final retry = find.byKey(const Key('communityGateRetry'));
    await t.ensureVisible(retry);
    await t.tap(retry);
    await t.pump();
    gate.pending!.complete(const GateState(state: 'ok', canEnter: true));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('communityGateRetryNote')), findsNothing);
  });

  testWidgets('local check failure and first check have their own words', (t) async {
    final gate = await open(
      t,
      const GateState(
        state: 'verification_required',
        canEnter: false,
        reasons: ['local_check_failed'],
      ),
    );
    expect(find.textContaining('이 휴대폰에서 확인하는 중 문제가 생겼어요'), findsOneWidget);
    gate
      ..current = const GateState(state: 'verification_required', canEnter: false)
      ..checked = false;
    gate.notifyListeners();
    await t.pump();
    expect(find.textContaining('필요한 설정을 확인하고 있어요'), findsOneWidget);
    expect(find.textContaining('서버에서 필수 설정'), findsNothing);
  });
}
