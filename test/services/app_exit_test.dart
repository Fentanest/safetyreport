// B단계 (a): the app closing itself waits for the personal DB's real close ACK before leaving, so the engine is
// not destroyed with its SQLite helper still holding the handle (bounded wait; never blocks leaving).
import 'dart:async';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/app_exit.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/owned_control_disposal.dart'
    show OwnedControlDisposalStage;

import '../community/fake_account.dart';

class _Gate extends CommunityGate {
  _Gate() : super(configStatus: () => 'ok');
  @override
  GateState get state => const GateState(state: 'kakao_required', canEnter: false);
  @override
  bool get canEnter => false;
  @override
  bool get clientServerCheckPending => false;
  @override
  Future<GateState> refreshNow({bool silent = false}) async => state;
}

void main() {
  late List<String> calls;
  setUp(() {
    calls = [];
    // Default for the existing B단계 cases: owned control cleanup completes at once (control never used).
    AppExit.ownedControlDisposal = (onStage) async {
      calls.add('control');
      onStage(OwnedControlDisposalStage.complete);
      return true;
    };
    AppExit.closeDatabase = () async => calls.add('close');
    AppExit.backgroundWork = () => false;
    AppExit.pop = () async => calls.add('pop');
  });
  tearDown(() {
    AppExit.closeDatabase = LocalDbService.closeDb;
    AppExit.backgroundWork = () => LocalDbService.hasBackgroundWork;
  });

  test('closes the DB (real ACK) before leaving', () async {
    await AppExit.closeThenPop();
    expect(calls, ['control', 'close', 'pop']);
  });

  test('a close that does not finish within the limit does not keep the app from leaving', () {
    fakeAsync((async) {
      AppExit.closeDatabase = () => Completer<void>().future;
      var done = false;
      AppExit.closeThenPop().then((_) => done = true);
      async.elapse(AppExit.limit - const Duration(milliseconds: 1));
      expect(calls, ['control']); // control cleanup done; the DB close is still pending
      async.elapse(const Duration(milliseconds: 2));
      async.flushMicrotasks();
      expect(calls, ['control', 'pop']);
      expect(done, isTrue);
    });
  });

  test('a failing close still leaves; background work skips the close', () async {
    AppExit.closeDatabase = () async => throw StateError('x');
    await AppExit.closeThenPop();
    expect(calls, ['control', 'pop']);
    calls.clear();
    AppExit.closeDatabase = () async => calls.add('close');
    AppExit.backgroundWork = () => true;
    await AppExit.closeThenPop();
    expect(calls, ['control', 'pop']);
  });

  group('first screen (꼭 필요한 설정)', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      setUpSecureStorage();
    });
    Future<void> open(WidgetTester t) async {
      final gate = _Gate();
      addTearDown(gate.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: CommunityOnboardingScreen(
            gate: gate,
            auth: StubAuthService()..setPhase(CommunityAccountPhase.connected),
            accountClient: FakeAccountServer().accountClient(),
          ),
        ),
      );
      await t.pumpAndSettle();
    }

    testWidgets('Android back closes the DB before the app leaves', (t) async {
      await open(t);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(calls, ['control', 'close', 'pop']);
    });

    testWidgets('the X (앱 종료) closes the DB before the app leaves', (t) async {
      await open(t);
      await t.tap(find.byIcon(Icons.close));
      await t.pumpAndSettle();
      expect(calls, ['control', 'close', 'pop']);
    });
  });
}
