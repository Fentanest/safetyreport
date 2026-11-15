// ENGINE-ORPHAN 6 (optlink-4.8): the app closing itself disposes its engine only after the original owned
// control cleanup ACTUALLY completed; "정리 중" is shown meanwhile, and a blocked cleanup keeps the app open
// (time never turns it into done). Kept apart from app_exit_test.dart so it does not import the gate.
import 'dart:async';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/app_exit.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/app_exit_cleanup_overlay.dart';
import 'package:safetyreport/services/owned_control_disposal.dart'
    show OwnedControlDisposalStage;

void main() {
  late List<String> calls;
  setUp(() {
    calls = [];
    AppExit.debugResetCleanup();
    AppExit.closeDatabase = () async => calls.add('close');
    AppExit.backgroundWork = () => false;
    AppExit.pop = () async => calls.add('pop');
  });
  tearDown(() {
    AppExit.closeDatabase = LocalDbService.closeDb;
    AppExit.backgroundWork = () => LocalDbService.hasBackgroundWork;
  });

  group('ENGINE-ORPHAN 6: owned control cleanup before engine disposal', () {
    test(
      'waits for actual completion, shows 정리 중, then closes the DB and leaves',
      () async {
        final done = Completer<bool>();
        void Function(OwnedControlDisposalStage)? stage;
        AppExit.ownedControlDisposal = (onStage) {
          stage = onStage;
          onStage(OwnedControlDisposalStage.waitingSource);
          return done.future;
        };
        final exit = AppExit.closeThenPop();
        await pumpEventQueue();
        expect(
          calls,
          isEmpty,
          reason: 'no DB close / pop before control completion',
        );
        expect(AppExit.cleanup.value, AppExitCleanup.cleaning);
        stage!(OwnedControlDisposalStage.waitingNative);
        expect(AppExit.cleanup.value, AppExitCleanup.cleaning);
        stage!(OwnedControlDisposalStage.complete);
        done.complete(true);
        await exit;
        expect(calls, ['close', 'pop']);
        expect(AppExit.cleanup.value, isNull);
      },
    );

    test(
      'blocked: stays open with a plain message; time never turns it into done',
      () {
        fakeAsync((async) {
          AppExit.ownedControlDisposal = (onStage) {
            onStage(OwnedControlDisposalStage.blocked);
            return Completer<bool>().future; // done stays unconfirmed
          };
          var finished = false;
          AppExit.closeThenPop().then((_) => finished = true);
          async.elapse(const Duration(hours: 1));
          expect(calls, isEmpty);
          expect(finished, isFalse);
          expect(AppExit.cleanup.value, AppExitCleanup.blocked);
          expect(AppExit.blockedText, isNot(contains('control')));
        });
      },
    );
  });

  testWidgets('the overlay shows 정리 중, then the blocked notice, over the app', (
    t,
  ) async {
    late void Function(OwnedControlDisposalStage) stage;
    AppExit.ownedControlDisposal = (onStage) {
      stage = onStage;
      onStage(OwnedControlDisposalStage.waitingNative);
      return Completer<bool>().future;
    };
    await t.pumpWidget(
      const MaterialApp(home: AppExitCleanupOverlay(child: Text('app'))),
    );
    expect(find.byKey(const Key('appExitCleanupText')), findsNothing);
    unawaited(AppExit.closeThenPop());
    await t.pump();
    expect(find.text(AppExit.cleaningText), findsOneWidget);
    expect(find.text('app'), findsOneWidget);
    stage(OwnedControlDisposalStage.blocked);
    await t.pump();
    expect(find.text(AppExit.blockedText), findsOneWidget);
    expect(calls, isEmpty);
  });

  test(
    'main startup-failure exit waits for the same completion (waitOwnedControlBeforeExit)',
    () async {
      final done = Completer<bool>();
      AppExit.ownedControlDisposal = (onStage) => done.future;
      var ok = false;
      final w = AppExit.waitOwnedControlBeforeExit().then((v) => ok = v);
      await pumpEventQueue();
      expect(ok, isFalse);
      done.complete(true);
      await w;
      expect(ok, isTrue);
      expect(AppExit.cleanup.value, isNull);
    },
  );
}
