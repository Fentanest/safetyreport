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

  // Review P3-2 / round-2 P1: the blocked notice never traps the user, and "계속 쓰기" really cancels the exit.
  // The fake has the PRODUCTION meaning: one shared operation, each waiting flow listens to its stages, and
  // `done` completes only on actual completion (it never answers false while blocked).
  group('blocked notice actions over the real operation semantics', () {
    // Created inside each widget test (its fake-async zone), like the real operation inside the app.
    late _Operation op;
    void operation() {
      op = _Operation();
      AppExit.ownedControlDisposal = op.wait;
    }

    Future<void> app(WidgetTester t, void Function() onTap) => t.pumpWidget(
      MaterialApp(
        home: AppExitCleanupOverlay(
          child: Scaffold(
            body: Align(
              alignment: Alignment
                  .topLeft, // away from the centred notice and its buttons
              child: ElevatedButton(onPressed: onTap, child: const Text('app')),
            ),
          ),
        ),
      ),
    );

    testWidgets(
      '"계속 쓰기" cancels this exit: cleanup completing later closes nothing',
      (t) async {
        operation();
        var tapped = 0;
        await app(t, () => tapped++);
        unawaited(AppExit.closeThenPop());
        await t.pump();
        op.emit(OwnedControlDisposalStage.blocked);
        await t.pump();
        expect(find.text(AppExit.blockedText), findsOneWidget);
        await t.tap(find.text('app'), warnIfMissed: false);
        expect(
          tapped,
          0,
          reason: 'the barrier covers the app while the notice shows',
        );
        await t.tap(find.byKey(const Key('appExitContinue')));
        await t.pump();
        expect(find.byKey(const Key('appExitCleanupText')), findsNothing);
        await t.tap(find.text('app'));
        expect(tapped, 1, reason: 'back in the app');
        op.emit(OwnedControlDisposalStage.waitingNative);
        await t.pump();
        expect(
          find.byKey(const Key('appExitCleanupText')),
          findsNothing,
          reason: 'a cancelled exit shows nothing',
        );
        op.finish();
        await t.pumpAndSettle();
        expect(
          calls,
          isEmpty,
          reason: 'no DB close, no pop: the user is still using the app',
        );
      },
    );

    testWidgets(
      '"다시 닫기" keeps ONE exit flow on the same operation and closes once when it completes',
      (t) async {
        operation();
        await app(t, () {});
        unawaited(AppExit.closeThenPop());
        await t.pump();
        op.emit(OwnedControlDisposalStage.blocked);
        await t.pump();
        await t.tap(find.byKey(const Key('appExitRetry')));
        await t.pump();
        expect(find.text(AppExit.cleaningText), findsOneWidget);
        op.emit(OwnedControlDisposalStage.blocked);
        await t.pump();
        expect(find.text(AppExit.blockedText), findsOneWidget);
        await t.tap(find.byKey(const Key('appExitRetry')));
        await t.pump();
        // A second "다시 닫기" and the app's own close again join the same flow.
        AppExit.retryBlockedExit();
        unawaited(AppExit.closeThenPop());
        await t.pump();
        expect(op.waiters, 1, reason: 'one exit flow, never one per tap');
        op.finish();
        await t.pumpAndSettle();
        expect(calls, ['close', 'pop']);
      },
    );

    testWidgets(
      'after "계속 쓰기", closing again starts one new flow on the same operation',
      (t) async {
        operation();
        await app(t, () {});
        unawaited(AppExit.closeThenPop());
        await t.pump();
        op.emit(OwnedControlDisposalStage.blocked);
        await t.pump();
        await t.tap(find.byKey(const Key('appExitContinue')));
        await t.pump();
        unawaited(AppExit.closeThenPop());
        unawaited(AppExit.closeThenPop());
        await t.pump();
        expect(
          op.waiters,
          2,
          reason: 'the cancelled flow plus exactly one new flow',
        );
        op.finish();
        await t.pumpAndSettle();
        expect(calls, [
          'close',
          'pop',
        ], reason: 'only the live flow closes, once');
      },
    );

    testWidgets(
      'P3-D: right after "다시 닫기" (정리하는 중) "계속 쓰기" is there and cancels the exit',
      (t) async {
        operation();
        await app(t, () {});
        unawaited(AppExit.closeThenPop());
        await t.pump();
        expect(
          find.byKey(const Key('appExitContinue')),
          findsOneWidget,
          reason: 'even while cleaning',
        );
        op.emit(OwnedControlDisposalStage.blocked);
        await t.pump();
        await t.tap(find.byKey(const Key('appExitRetry')));
        await t.pump();
        expect(find.text(AppExit.cleaningText), findsOneWidget);
        expect(find.byKey(const Key('appExitRetry')), findsNothing);
        await t.tap(find.byKey(const Key('appExitContinue')));
        await t.pump();
        expect(find.byKey(const Key('appExitCleanupText')), findsNothing);
        op.finish();
        await t.pumpAndSettle();
        expect(calls, isEmpty, reason: 'the cancelled exit never closes');
      },
    );
  });
}

/// Production meaning of `beginOwnedControlDisposal`: one operation, stages to every waiting flow, `done`
/// completes only when the cleanup actually completed.
class _Operation {
  final _done = Completer<bool>();
  final _listeners = <void Function(OwnedControlDisposalStage)>[];
  var _stage = OwnedControlDisposalStage.waitingNative;
  var waiters = 0;
  Future<bool> wait(void Function(OwnedControlDisposalStage) onStage) {
    waiters++;
    _listeners.add(onStage);
    onStage(_stage);
    return _done.future;
  }

  void emit(OwnedControlDisposalStage stage) {
    _stage = stage;
    for (final l in List.of(_listeners)) {
      l(stage);
    }
  }

  void finish() {
    emit(OwnedControlDisposalStage.complete);
    _done.complete(true);
  }
}
