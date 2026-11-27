import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

Duration elapsed = Duration.zero;

Future<void> pumpFor(WidgetTester tester, Duration total) async {
  var left = total;
  const step = Duration(milliseconds: 50);
  while (left > Duration.zero) {
    final d = left < step ? left : step;
    elapsed += d;
    await tester.pump(d);
    left -= d;
  }
}

void main() {
  setUp(() {
    elapsed = Duration.zero;
    debugSrSnackElapsed = () => elapsed;
  });
  tearDown(() => debugSrSnackElapsed = null);

  testWidgets(
    'information: time in the background is not shown time when it is replayed',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          builder: (_, child) => SrSnackHost(owner: owner, child: child!),
          home: const Scaffold(body: Text('screen')),
        ),
      );
      showSrSnackBarOn(
        key.currentState!,
        const SnackBar(
          content: Text('saved'),
          duration: Duration(seconds: 60),
          persist: false,
        ),
      );
      await pumpFor(tester, const Duration(seconds: 2));
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      elapsed += const Duration(seconds: 20);
      await binding.delayed(
        const Duration(seconds: 20),
      ); // fake time, no frames
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpFor(tester, const Duration(milliseconds: 500));
      showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
      await pumpFor(tester, const Duration(seconds: 1));
      expect(find.text('boom'), findsOneWidget);
      await pumpFor(tester, const Duration(seconds: 5)); // error ends
      expect(find.text('saved'), findsOneWidget);
      final left = tester.widget<SnackBar>(find.byType(SnackBar)).duration;
      // About 2.5s were shown: ~57s remain, not 60-2.5-20.
      expect(left, greaterThan(const Duration(seconds: 55)));
    },
  );

  Widget plainApp(SrSnackOwner owner, GlobalKey<ScaffoldMessengerState> key) =>
      MaterialApp(
        scaffoldMessengerKey: key,
        builder: (_, child) => SrSnackHost(owner: owner, child: child!),
        home: const Scaffold(body: Text('screen')),
      );

  void leave(WidgetTester t) {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
  }

  void resume(WidgetTester t) {
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
  }

  // Background time never expires information. Errors still go first, even
  // when one arrives before the first frame after resume.
  for (final immediateError in [false, true]) {
    testWidgets(
      'background preserves remaining information (error before first frame: '
      '$immediateError)',
      (tester) async {
        final owner = SrSnackOwner();
        addTearDown(owner.dispose);
        final key = GlobalKey<ScaffoldMessengerState>();
        await tester.pumpWidget(plainApp(owner, key));
        final handle = showSrSnackOn(
          key.currentState!,
          'saved',
          duration: const Duration(seconds: 3),
        );
        await pumpFor(tester, const Duration(seconds: 1));
        leave(tester);
        elapsed += const Duration(seconds: 10);
        await tester.binding.delayed(const Duration(seconds: 10));
        resume(tester);
        if (!immediateError) await pumpFor(tester, const Duration(seconds: 1));
        showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
        await pumpFor(tester, const Duration(seconds: 6));
        expect(find.text('saved'), findsOneWidget);
        expect(handle.isFinished, isFalse);
        final remaining = tester
            .widget<SnackBar>(find.byType(SnackBar))
            .duration;
        expect(remaining, greaterThan(const Duration(milliseconds: 500)));
        expect(remaining, lessThan(const Duration(seconds: 3)));
        await pumpFor(tester, const Duration(seconds: 4));
        expect(find.text('saved'), findsNothing);
        expect(await handle.closed, SnackBarClosedReason.timeout);
        expect(owner.debugNoticeCount, 0);
      },
    );
  }

  testWidgets(
    'accessible mode: background preserves remaining information too',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => MediaQuery(
            data: const MediaQueryData(accessibleNavigation: true),
            child: ScaffoldMessenger(
              key: key,
              child: SrSnackHost(owner: owner, child: child!),
            ),
          ),
          home: const Scaffold(body: Text('screen')),
        ),
      );
      final handle = showSrSnackOn(
        key.currentState!,
        'saved',
        duration: const Duration(seconds: 3),
      );
      await pumpFor(tester, const Duration(seconds: 1));
      leave(tester);
      elapsed += const Duration(seconds: 10);
      await tester.binding.delayed(const Duration(seconds: 10));
      resume(tester);
      showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
      await pumpFor(tester, const Duration(seconds: 6));
      expect(find.text('saved'), findsOneWidget);
      expect(handle.isFinished, isFalse);
      final remaining = tester.widget<SnackBar>(find.byType(SnackBar)).duration;
      expect(remaining, greaterThan(const Duration(seconds: 1)));
      expect(remaining, lessThan(const Duration(seconds: 3)));
      await pumpFor(tester, const Duration(seconds: 4));
      expect(find.text('saved'), findsNothing);
      expect(await handle.closed, SnackBarClosedReason.timeout);
      expect(owner.debugNoticeCount, 0);
    },
  );

  testWidgets(
    '2.6 seconds shown leaves exactly 7.4 after background and 6.4 after error',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(plainApp(owner, key));
      final info = showSrSnackOn(
        key.currentState!,
        'saved',
        duration: const Duration(seconds: 10),
        action: SnackBarAction(label: 'open', onPressed: () {}),
      );
      await tester.pumpAndSettle();
      elapsed = const Duration(milliseconds: 2600);
      leave(tester);
      elapsed += const Duration(milliseconds: 3400);
      await tester.binding.delayed(const Duration(milliseconds: 3400));
      expect(info.isFinished, isFalse);
      resume(tester);
      await tester.pumpAndSettle();
      expect(
        tester.widget<SnackBar>(find.byType(SnackBar)).duration,
        const Duration(milliseconds: 7400),
      );
      expect(tester.binding.hasScheduledFrame, isFalse);

      elapsed += const Duration(seconds: 1);
      final error = showSrSnackOn(
        key.currentState!,
        'boom',
        kind: SrSnackKind.error,
      );
      await tester.pumpAndSettle();
      expect(find.text('boom'), findsOneWidget);
      leave(tester); // background + urgent preemption must not count info twice
      elapsed += const Duration(seconds: 20);
      await tester.binding.delayed(const Duration(seconds: 20));
      resume(tester);
      await tester.pumpAndSettle();
      expect(find.text('boom'), findsOneWidget);
      error.close();
      await tester.pumpAndSettle();
      expect(find.text('saved'), findsOneWidget);
      expect(
        tester.widget<SnackBar>(find.byType(SnackBar)).duration,
        const Duration(milliseconds: 6400),
      );
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.binding.delayed(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
      info.close();
      await tester.pumpAndSettle();
      expect(info.isFinished, isTrue);
    },
  );

  testWidgets(
    'persistent information keeps its action and closes only on request after resume',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(plainApp(owner, key));
      var actions = 0;
      final info = showSrSnackBarOn(
        key.currentState!,
        SnackBar(
          content: const Text('persistent'),
          duration: const Duration(seconds: 3),
          persist: true,
          action: SnackBarAction(label: 'close', onPressed: () => actions++),
        ),
      );
      await tester.pumpAndSettle();
      elapsed = const Duration(seconds: 5);
      leave(tester);
      elapsed += const Duration(seconds: 20);
      await tester.binding.delayed(const Duration(seconds: 20));
      resume(tester);
      await tester.pumpAndSettle();
      expect(find.text('persistent'), findsOneWidget);
      expect(tester.widget<SnackBar>(find.byType(SnackBar)).persist, isTrue);
      expect(info.isFinished, isFalse);
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.tap(find.text('close'));
      await tester.pumpAndSettle();
      expect(actions, 1);
      expect(await info.closed, SnackBarClosedReason.action);
      expect(find.text('persistent'), findsNothing);
      expect(owner.debugNoticeCount, 0);
    },
  );

  testWidgets('same-key information replaces the suspended notice once', (
    tester,
  ) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(plainApp(owner, key));
    final old = showSrSnackOn(
      key.currentState!,
      'old',
      infoReplacementKey: 'sync',
    );
    await pumpFor(tester, const Duration(seconds: 1));

    leave(tester);
    final latest = showSrSnackOn(
      key.currentState!,
      'latest',
      infoReplacementKey: 'sync',
    );
    expect(old.isFinished, isTrue);
    expect(await old.closed, SnackBarClosedReason.remove);
    expect(owner.debugNoticeCount, 1);

    resume(tester);
    await tester.pumpAndSettle();
    expect(find.text('latest'), findsOneWidget);
    expect(find.text('old'), findsNothing);
    latest.close();
    await tester.pumpAndSettle();
    expect(owner.debugNoticeCount, 0);
  });

  testWidgets('explicit replacement keeps the rest of the suspended queue', (
    tester,
  ) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(plainApp(owner, key));
    final old = showSrSnackOn(key.currentState!, 'old');
    final queued = showSrSnackOn(key.currentState!, 'queued');
    await pumpFor(tester, const Duration(seconds: 1));

    leave(tester);
    final latest = showSrSnackOn(
      key.currentState!,
      'latest',
      hideCurrent: true,
    );
    expect(old.isFinished, isTrue);
    expect(await old.closed, SnackBarClosedReason.remove);
    expect(owner.debugNoticeCount, 2);

    resume(tester);
    await tester.pumpAndSettle();
    expect(find.text('latest'), findsOneWidget);
    latest.close();
    await tester.pumpAndSettle();
    expect(find.text('queued'), findsOneWidget);
    expect(find.text('old'), findsNothing);
    queued.close();
    await tester.pumpAndSettle();
    expect(owner.debugNoticeCount, 0);
  });

  testWidgets('hide information closes the suspended notice', (tester) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(plainApp(owner, key));
    final handle = showSrSnackOn(key.currentState!, 'saved');
    await pumpFor(tester, const Duration(seconds: 1));
    final context = tester.element(find.text('screen'));

    leave(tester);
    hideSrSnackInfo(context);
    expect(await handle.closed, SnackBarClosedReason.hide);

    resume(tester);
    await tester.pumpAndSettle();
    expect(find.text('saved'), findsNothing);
    expect(owner.debugNoticeCount, 0);
  });

  testWidgets('SDK timeout already closing on leave remains final', (
    tester,
  ) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(plainApp(owner, key));
    final handle = showSrSnackOn(
      key.currentState!,
      'saved',
      duration: const Duration(seconds: 2),
    );
    // Finish the entrance animation, then start the SDK exit without another
    // frame. The app has yet to observe the SDK's closing animation.
    await tester.pumpAndSettle();
    await tester.binding.delayed(const Duration(seconds: 2));
    leave(tester);
    elapsed += const Duration(seconds: 10);
    await tester.binding.delayed(const Duration(seconds: 10));
    resume(tester);
    await tester.pumpAndSettle();

    expect(handle.isFinished, isTrue);
    expect(await handle.closed, SnackBarClosedReason.timeout);
    expect(find.text('saved'), findsNothing);
    expect(owner.debugNoticeCount, 0);
  });

  testWidgets('swiped away just before an error: not replayed', (tester) async {
    final owner = SrSnackOwner();
    addTearDown(owner.dispose);
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(plainApp(owner, key));
    final handle = showSrSnackOn(
      key.currentState!,
      'saved',
      duration: const Duration(seconds: 30),
    );
    await pumpFor(tester, const Duration(seconds: 1));
    await tester.drag(find.text('saved'), const Offset(0, 200));
    await tester.pump(const Duration(milliseconds: 20)); // dismissing
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 6));
    expect(find.text('saved'), findsNothing);
    expect(handle.isFinished, isTrue);
    expect(owner.debugNoticeCount, 0);
  });
}
