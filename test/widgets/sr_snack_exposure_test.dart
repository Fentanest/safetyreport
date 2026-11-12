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
  group('F1: exposure while a page transition flies the SnackBar (Hero)', () {
    testWidgets(
      'an error that stays visible through push/pop ends once, with no redisplay',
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
        SnackBarClosedReason? reason;
        handle.closed.then((r) => reason = r);
        await pumpFor(tester, const Duration(seconds: 1));
        expect(shown, 1);

        // A transparent route keeps the Scaffold painted; the Hero flies the
        // SnackBar through the Overlay for the transition's duration.
        nav.currentState!.push(
          PageRouteBuilder<void>(
            opaque: false,
            transitionDuration: const Duration(milliseconds: 300),
            pageBuilder: (_, _, _) =>
                const Scaffold(backgroundColor: Colors.transparent),
          ),
        );
        await pumpFor(tester, const Duration(seconds: 1));
        nav.currentState!.pop();
        await pumpFor(tester, const Duration(seconds: 1));
        expect(find.text('boom'), findsOneWidget);

        await pumpFor(tester, const Duration(seconds: 7));
        await pumpFor(tester, const Duration(seconds: 2));
        expect(shown, 1, reason: 'a fully visible error must not be replayed');
        expect(reason, SnackBarClosedReason.timeout);
        expect(find.text('boom'), findsNothing);
        expect(owner.debugNoticeCount, 0);
      },
    );

    testWidgets(
      'contrast: an opaque route that really hides the error does not count',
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
        var finished = false;
        handle.closed.then((_) => finished = true);
        await pumpFor(tester, const Duration(seconds: 1));

        nav.currentState!.push(
          MaterialPageRoute<void>(
            // No Scaffold: the SnackBar stays in the covered home Scaffold.
            builder: (_) => const ColoredBox(
              color: Colors.white,
              child: Center(child: Text('cover')),
            ),
          ),
        );
        await pumpFor(tester, const Duration(seconds: 12));
        // Hidden behind the opaque page for most of its time: not finished.
        expect(finished, isFalse);
        expect(owner.debugNoticeCount, 1);

        nav.currentState!.pop();
        await pumpFor(tester, const Duration(seconds: 1));
        expect(find.text('boom'), findsOneWidget);
        expect(shown, greaterThan(1));
      },
    );
  });
}
