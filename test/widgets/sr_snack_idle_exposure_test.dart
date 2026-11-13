import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

Widget app(
  SrSnackOwner owner,
  GlobalKey<ScaffoldMessengerState> key,
  GlobalKey<NavigatorState> navigator,
) => MaterialApp(
  scaffoldMessengerKey: key,
  navigatorKey: navigator,
  builder: (_, child) => SrSnackHost(owner: owner, child: child!),
  home: const Scaffold(body: Text('home')),
);

Future<void> pumpFor(WidgetTester tester, Duration total) async {
  // Frames every 50ms so route transitions and Hero flights really run.
  var left = total;
  const step = Duration(milliseconds: 50);
  while (left > Duration.zero) {
    final d = left < step ? left : step;
    await tester.pump(d);
    left -= d;
  }
}

SnackBar errorSnack(
  String text,
  Duration duration,
  void Function() onVisible,
) => SnackBar(
  content: Text(text),
  duration: duration,
  persist: false,
  onVisible: onVisible,
);

void main() {
  group('F2: exposure accrues while the display idles (no frames)', () {
    testWidgets(
      'time shown before an inactive/resumed pair is subtracted from the replay',
      (tester) async {
        final owner = SrSnackOwner();
        addTearDown(owner.dispose);
        final key = GlobalKey<ScaffoldMessengerState>();
        final nav = GlobalKey<NavigatorState>();
        await tester.pumpWidget(app(owner, key, nav));
        var shown = 0;
        final handle = showSrSnackBarOn(
          key.currentState!,
          errorSnack('boom', const Duration(seconds: 8), () => shown++),
          kind: SrSnackKind.error,
        );
        await pumpFor(tester, const Duration(seconds: 1)); // expanded, idle
        expect(shown, 1);

        // No frame is produced while the clock runs 2 seconds.
        await tester.binding.delayed(const Duration(seconds: 2));
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await pumpFor(tester, const Duration(milliseconds: 500));
        expect(shown, 2, reason: 'the replay starts after resume');

        // Replay must last (8s - ~2s of already shown) ≈ 6s, not 8s.
        await pumpFor(tester, const Duration(seconds: 5));
        expect(find.text('boom'), findsOneWidget);
        await pumpFor(tester, const Duration(seconds: 2));
        expect(find.text('boom'), findsNothing);
        expect(await handle.closed, SnackBarClosedReason.timeout);
        expect(shown, 2);
      },
    );
  });

  testWidgets(
    'exposure follows the elapsed source only: a wall-clock jump is not time shown',
    (tester) async {
      // The elapsed source is independent of the (fake) wall clock that the
      // SDK timer and the frames use.
      var shownFor = Duration.zero;
      final saved = debugSrSnackElapsed;
      debugSrSnackElapsed = () => shownFor;
      addTearDown(() => debugSrSnackElapsed = saved);
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(app(owner, key, nav));
      var shown = 0;
      final handle = showSrSnackBarOn(
        key.currentState!,
        errorSnack('boom', const Duration(seconds: 8), () => shown++),
        kind: SrSnackKind.error,
      );
      await pumpFor(tester, const Duration(seconds: 1));
      shownFor = const Duration(seconds: 1); // 1s really shown
      // The system time is corrected 1 hour forward: the SDK timer fires, but
      // only ~1s of it was ever shown.
      await tester.binding.delayed(const Duration(hours: 1));
      await pumpFor(tester, const Duration(seconds: 1));
      var ended = false;
      handle.closed.then((_) => ended = true);
      await tester.pump();
      expect(ended, isFalse, reason: 'a time correction is not exposure');
      expect(find.text('boom'), findsOneWidget);
      expect(shown, 2);
    },
  );
}
