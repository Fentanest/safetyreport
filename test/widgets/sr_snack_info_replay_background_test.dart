import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

Future<void> pumpFor(WidgetTester tester, Duration total) async {
  var left = total;
  const step = Duration(milliseconds: 50);
  while (left > Duration.zero) {
    final d = left < step ? left : step;
    await tester.pump(d);
    left -= d;
  }
}

void main() {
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
      await binding.delayed(const Duration(seconds: 20)); // no frames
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

  // An information the SDK timer already ended while the app was away is final,
  // also when an error arrives before the first frame after resume.
  for (final immediateError in [false, true]) {
    testWidgets(
      'SDK timeout in the background is final (error before first frame: '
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
        await tester.binding.delayed(const Duration(seconds: 10));
        resume(tester);
        if (!immediateError) await pumpFor(tester, const Duration(seconds: 1));
        showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
        await pumpFor(tester, const Duration(seconds: 6));
        expect(find.text('saved'), findsNothing);
        expect(handle.isFinished, isTrue);
        expect(owner.debugNoticeCount, 0);
      },
    );
  }

  testWidgets('accessible mode: a completed SDK timeout is final too', (
    tester,
  ) async {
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
    await tester.binding.delayed(const Duration(seconds: 10));
    resume(tester);
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 6));
    expect(find.text('saved'), findsNothing);
    expect(handle.isFinished, isTrue);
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
