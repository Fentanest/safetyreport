import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

Future<void> advance(WidgetTester tester, int seconds) async {
  await tester.pump(Duration(seconds: seconds));
  await tester.pumpAndSettle();
}

Widget app(
  SrSnackOwner owner,
  GlobalKey<ScaffoldMessengerState> key, {
  bool scaffold = true,
  GlobalKey<NavigatorState>? navigator,
}) => MaterialApp(
  scaffoldMessengerKey: key,
  navigatorKey: navigator,
  builder: (_, child) => SrSnackHost(owner: owner, child: child!),
  home: scaffold ? const Scaffold(body: Text('screen')) : const SizedBox(),
);

void main() {
  for (final kind in [SrSnackKind.error, SrSnackKind.warning]) {
    for (final operation in ['clear', 'hide', 'remove']) {
      testWidgets(
        '$operation restores an unread $kind without duplicating it; user close ends it',
        (tester) async {
          final owner = SrSnackOwner();
          addTearDown(owner.dispose);
          final key = GlobalKey<ScaffoldMessengerState>();
          await tester.pumpWidget(app(owner, key));
          final handle = showSrSnackOn(
            key.currentState!,
            'critical',
            kind: kind,
          );
          await tester.pumpAndSettle();
          for (var i = 0; i < 2; i++) {
            final messenger = key.currentState!;
            if (operation == 'clear') messenger.clearSnackBars();
            if (operation == 'hide') messenger.hideCurrentSnackBar();
            if (operation == 'remove') messenger.removeCurrentSnackBar();
            await tester.pumpAndSettle();
            expect(find.text('critical'), findsOneWidget);
            expect(owner.debugNoticeCount, 1);
          }
          handle.close();
          await tester.pumpAndSettle();
          expect(await handle.closed, SnackBarClosedReason.hide);
          expect(owner.debugNoticeCount, 0);
          expect(owner.debugObservationCount, 0);
          await advance(tester, 10);
          expect(find.text('critical'), findsNothing);
        },
      );
    }
  }

  testWidgets('a real user action ends a warning instead of replaying it', (
    tester,
  ) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(app(owner, key));
    var actions = 0;
    final handle = showSrSnackOn(
      key.currentState!,
      'critical',
      kind: SrSnackKind.warning,
      action: SnackBarAction(label: 'accept', onPressed: () => actions++),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('accept'));
    await tester.pumpAndSettle();
    expect(actions, 1);
    expect(await handle.closed, SnackBarClosedReason.action);
    expect(owner.debugNoticeCount, 0);
    expect(owner.debugObservationCount, 0);
    await advance(tester, 10);
    expect(find.text('critical'), findsNothing);
  });

  testWidgets(
    'user swipe and a fully observed timeout finish instead of replaying',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key));
      final swipe = showSrSnackOn(
        key.currentState!,
        'swipe',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      key.currentState!.hideCurrentSnackBar(reason: SnackBarClosedReason.swipe);
      await tester.pumpAndSettle();
      expect(await swipe.closed, SnackBarClosedReason.swipe);
      final timeout = showSrSnackOn(
        key.currentState!,
        'timeout',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      await advance(tester, 4);
      expect(await timeout.closed, SnackBarClosedReason.timeout);
      expect(owner.debugNoticeCount, 0);
      expect(owner.debugObservationCount, 0);
    },
  );

  testWidgets(
    'external removal after the declared visible window does not replay',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key));
      final handle = showSrSnackOn(
        key.currentState!,
        'critical',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      key.currentState!.removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await handle.closed;
      expect(owner.debugNoticeCount, 0);
      await advance(tester, 5);
      expect(find.text('critical'), findsNothing);
    },
  );

  testWidgets(
    'no Scaffold means no SDK handoff; the returning Scaffold displays the error',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key, scaffold: false));
      final handle = showSrSnackOn(
        key.currentState!,
        'held',
        kind: SrSnackKind.error,
      );
      await advance(tester, 10);
      expect(find.text('held'), findsNothing);
      expect(owner.debugNoticeCount, 1);
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.pumpWidget(app(owner, key));
      await tester.pumpAndSettle();
      expect(find.text('held'), findsOneWidget);
      expect(owner.debugNoticeCount, 1);
      handle.close();
      await tester.pumpAndSettle();
      expect(owner.debugObservationCount, 0);
    },
  );

  for (final dialog in [false, true]) {
    testWidgets(
      'unseen critical notice survives ${dialog ? 'a dialog with no underlying Scaffold' : 'an opaque route without Scaffold'}',
      (tester) async {
        final owner = SrSnackOwner();
        addTearDown(owner.dispose);
        final key = GlobalKey<ScaffoldMessengerState>();
        final navigator = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          app(owner, key, scaffold: !dialog, navigator: navigator),
        );
        final handle = showSrSnackOn(
          key.currentState!,
          'critical',
          kind: SrSnackKind.error,
        );
        await tester.pumpAndSettle();
        if (dialog) {
          showDialog<void>(
            context: navigator.currentContext!,
            builder: (_) => const AlertDialog(title: Text('dialog')),
          );
        } else {
          navigator.currentState!.push(
            MaterialPageRoute<void>(builder: (_) => const SizedBox()),
          );
        }
        await tester.pumpAndSettle();
        await advance(tester, 7);
        expect(owner.debugNoticeCount, 1);
        navigator.currentState!.pop();
        await tester.pumpAndSettle();
        if (dialog) {
          await tester.pumpWidget(app(owner, key, navigator: navigator));
          await tester.pumpAndSettle();
        }
        expect(find.text('critical'), findsOneWidget);
        expect(owner.debugNoticeCount, 1);
        handle.close();
        await tester.pumpAndSettle();
        expect(owner.debugNoticeCount, 0);
      },
    );
  }

  testWidgets(
    'replacing the messenger transfers two critical handles once to the same app owner',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final firstKey = GlobalKey<ScaffoldMessengerState>();
      final secondKey = GlobalKey<ScaffoldMessengerState>();
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(app(owner, firstKey, navigator: navigator));
      final first = showSrSnackOn(
        firstKey.currentState!,
        'first',
        kind: SrSnackKind.error,
      );
      final second = showSrSnackOn(
        firstKey.currentState!,
        'second',
        kind: SrSnackKind.warning,
      );
      await tester.pumpAndSettle();
      await tester.pumpWidget(app(owner, secondKey, navigator: navigator));
      await tester.pumpAndSettle();
      expect(firstKey.currentState, isNull);
      expect(find.text('first'), findsOneWidget);
      expect(owner.debugNoticeCount, 2);
      first.close();
      await tester.pumpAndSettle();
      expect(find.text('second'), findsOneWidget);
      second.close();
      await tester.pumpAndSettle();
      expect(owner.debugNoticeCount, 0);
      expect(owner.debugObservationCount, 0);
    },
  );

  testWidgets(
    'background time does not consume unseen critical exposure or schedule observation frames',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key));
      final handle = showSrSnackOn(
        key.currentState!,
        'critical',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 20));
      expect(owner.debugNoticeCount, 1);
      expect(owner.debugObservationCount, 0);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('critical'), findsOneWidget);
      expect(owner.debugNoticeCount, 1);
      handle.close();
      await tester.pumpAndSettle();
      expect(owner.debugObservationCount, 0);
    },
  );

  testWidgets(
    'idle queue has zero scheduled observation callbacks and never requests idle frames',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key));
      await tester.pumpAndSettle();
      expect(owner.debugObservationCount, 0);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
      showSrSnackOn(
        key.currentState!,
        'short',
        duration: const Duration(seconds: 1),
      );
      await tester.pumpAndSettle();
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'presence observation must not keep the display awake',
      );
      await advance(tester, 1);
      expect(owner.debugNoticeCount, 0);
      expect(owner.debugObservationCount, 0);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
      await advance(tester, 20);
      expect(owner.debugObservationCount, 0);
      expect(tester.binding.hasScheduledFrame, isFalse);
    },
  );

  testWidgets(
    'nested messengers keep their notices and recovery ownership separate',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final root = GlobalKey<ScaffoldMessengerState>();
      final nested = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: root,
          builder: (_, child) => SrSnackHost(owner: owner, child: child!),
          home: Scaffold(
            body: ScaffoldMessenger(
              key: nested,
              child: const Scaffold(body: Text('nested')),
            ),
          ),
        ),
      );
      final handle = showSrSnackOn(
        root.currentState!,
        'root error',
        kind: SrSnackKind.error,
      );
      showSrSnackOn(nested.currentState!, 'nested info');
      await tester.pumpAndSettle();
      expect(find.text('root error'), findsOneWidget);
      expect(find.text('nested info'), findsOneWidget);
      nested.currentState!.clearSnackBars();
      await tester.pumpAndSettle();
      expect(find.text('root error'), findsOneWidget);
      expect(owner.debugNoticeCount, 1);
      handle.close();
      await tester.pumpAndSettle();
      expect(owner.debugNoticeCount, 0);
      expect(owner.debugObservationCount, 0);
    },
  );

  testWidgets(
    'a unified custom native banner yields to errors before queued information',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(app(owner, key));
      final native = showSrSnackBarOn(
        key.currentState!,
        const SnackBar(
          content: Text('native'),
          duration: Duration(seconds: 4),
          persist: false,
        ),
        infoReplacementKey: 'native-notification',
      );
      await tester.pumpAndSettle();
      showSrSnackOn(key.currentState!, 'waiting info');
      final error = showSrSnackOn(
        key.currentState!,
        'error first',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      // The pushed-aside information waits behind the error (it is not ended).
      var nativeEnded = false;
      native.closed.then((_) => nativeEnded = true);
      expect(find.text('error first'), findsOneWidget);
      expect(find.text('native'), findsNothing);
      expect(find.text('waiting info'), findsNothing);
      error.close();
      await tester.pumpAndSettle();
      expect(nativeEnded, isFalse);
      expect(find.text('native'), findsOneWidget);
      expect(find.text('waiting info'), findsNothing);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(await native.closed, SnackBarClosedReason.timeout);
      expect(find.text('waiting info'), findsOneWidget);
    },
  );

  testWidgets(
    'two Navigators share one logical notice with normal SDK rendering on both Scaffolds',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          builder: (_, child) => SrSnackHost(owner: owner, child: child!),
          home: Row(
            children: [
              for (final label in ['left', 'right'])
                Expanded(
                  child: Navigator(
                    onGenerateRoute: (_) => MaterialPageRoute<void>(
                      builder: (_) => Scaffold(body: Text(label)),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
      final handle = showSrSnackOn(
        key.currentState!,
        'shared critical',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      expect(find.text('shared critical'), findsNWidgets(2));
      expect(owner.debugNoticeCount, 1);
      key.currentState!.clearSnackBars();
      await tester.pumpAndSettle();
      expect(find.text('shared critical'), findsNWidgets(2));
      expect(owner.debugNoticeCount, 1);
      handle.close();
      await tester.pumpAndSettle();
      expect(find.text('shared critical'), findsNothing);
      expect(owner.debugObservationCount, 0);
    },
  );
}
