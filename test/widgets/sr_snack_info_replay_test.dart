import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

Widget app(SrSnackOwner owner, GlobalKey<ScaffoldMessengerState> key) =>
    MaterialApp(
      scaffoldMessengerKey: key,
      builder: (_, child) => SrSnackHost(owner: owner, child: child!),
      home: const Scaffold(body: Text('screen')),
    );

Future<void> pumpFor(WidgetTester tester, Duration total) async {
  var left = total;
  const step = Duration(milliseconds: 50);
  while (left > Duration.zero) {
    final d = left < step ? left : step;
    await tester.pump(d);
    left -= d;
  }
}

SnackBar info(String text, Duration duration) =>
    SnackBar(content: Text(text), duration: duration, persist: false);

void main() {
  late SrSnackOwner owner;
  late GlobalKey<ScaffoldMessengerState> key;
  setUp(() {
    owner = SrSnackOwner();
    key = GlobalKey<ScaffoldMessengerState>();
  });
  tearDown(() => owner.dispose());

  testWidgets('information pushed aside by an error returns after it', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    final handle = showSrSnackBarOn(
      key.currentState!,
      info('saved', const Duration(seconds: 10)),
    );
    await pumpFor(tester, const Duration(seconds: 2));
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 1));
    expect(find.text('saved'), findsNothing);
    expect(find.text('boom'), findsOneWidget);
    await pumpFor(tester, const Duration(seconds: 5)); // error (4s) ends
    expect(find.text('boom'), findsNothing);
    expect(find.text('saved'), findsOneWidget);
    // Only what was left (about 10s - 2s) is shown again.
    await pumpFor(tester, const Duration(seconds: 6));
    expect(find.text('saved'), findsOneWidget);
    await pumpFor(tester, const Duration(seconds: 3));
    expect(find.text('saved'), findsNothing);
    expect(await handle.closed, SnackBarClosedReason.timeout);
    expect(owner.debugNoticeCount, 0);
  });

  testWidgets('information shown for its whole time is not shown again', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    final handle = showSrSnackBarOn(
      key.currentState!,
      info('saved', const Duration(seconds: 3)),
    );
    await pumpFor(tester, const Duration(seconds: 2));
    // Error arrives just as the information is about to end.
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 1));
    expect(find.text('boom'), findsOneWidget);
    await pumpFor(tester, const Duration(seconds: 10));
    // 'saved' had ~2s of 3s: it returns for the last second only, then ends.
    expect(find.text('saved'), findsNothing);
    expect(await handle.closed, SnackBarClosedReason.timeout);
    expect(owner.debugNoticeCount, 0);

    // Whole time already shown: pushed aside after expiry is not replayed.
    final done = showSrSnackBarOn(
      key.currentState!,
      info('done', const Duration(seconds: 3)),
    );
    await pumpFor(tester, const Duration(seconds: 4));
    expect(await done.closed, SnackBarClosedReason.timeout);
    showSrSnackOn(key.currentState!, 'boom2', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 6));
    expect(find.text('done'), findsNothing);
  });

  testWidgets('a newer information with the same key replaces the old one', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    final old = showSrSnackBarOn(
      key.currentState!,
      info('old', const Duration(seconds: 10)),
      infoReplacementKey: 'k',
    );
    await pumpFor(tester, const Duration(seconds: 1));
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 1));
    showSrSnackBarOn(
      key.currentState!,
      info('new', const Duration(seconds: 10)),
      infoReplacementKey: 'k',
    );
    await pumpFor(tester, const Duration(seconds: 6));
    expect(await old.closed, SnackBarClosedReason.remove);
    expect(find.text('old'), findsNothing);
    expect(find.text('new'), findsOneWidget);
  });

  testWidgets('information whose screen is gone is dropped, not replayed', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    var screenAlive = true;
    final handle = showSrSnackBarOn(
      key.currentState!,
      info('detail', const Duration(seconds: 10)),
      infoReplacementKey: 'detail',
      isInfoRelevant: () => screenAlive,
    );
    await pumpFor(tester, const Duration(seconds: 1));
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 1));
    screenAlive = false;
    await pumpFor(tester, const Duration(seconds: 6));
    expect(await handle.closed, SnackBarClosedReason.remove);
    expect(find.text('detail'), findsNothing);
  });

  testWidgets('closing the information while an error shows ends it', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    final handle = showSrSnackBarOn(
      key.currentState!,
      info('saved', const Duration(seconds: 10)),
    );
    await pumpFor(tester, const Duration(seconds: 1));
    showSrSnackOn(key.currentState!, 'boom', kind: SrSnackKind.error);
    await pumpFor(tester, const Duration(seconds: 1));
    handle.close();
    await pumpFor(tester, const Duration(seconds: 6));
    expect(await handle.closed, SnackBarClosedReason.hide);
    expect(find.text('saved'), findsNothing);
  });

  testWidgets('explicit replacement (hideCurrent) still replaces, no replay', (
    tester,
  ) async {
    await tester.pumpWidget(app(owner, key));
    final first = showSrSnackBarOn(
      key.currentState!,
      info('first', const Duration(seconds: 10)),
    );
    await pumpFor(tester, const Duration(seconds: 1));
    showSrSnackBarOn(
      key.currentState!,
      info('second', const Duration(seconds: 3)),
      hideCurrent: true,
    );
    await pumpFor(tester, const Duration(seconds: 6));
    expect(await first.closed, SnackBarClosedReason.remove);
    expect(find.text('first'), findsNothing);
  });

  testWidgets(
    'an information acknowledged by its button is not replayed after an error '
    'raised inside the button callback',
    (tester) async {
      await tester.pumpWidget(app(owner, key));
      final handle = showSrSnackOn(
        key.currentState!,
        'saved',
        duration: const Duration(seconds: 15),
        action: SnackBarAction(
          label: 'open',
          onPressed: () => showSrSnackOn(
            key.currentState!,
            'unread error',
            kind: SrSnackKind.error,
          ),
        ),
      );
      await pumpFor(tester, const Duration(seconds: 1));
      await tester.tap(find.text('open'));
      await pumpFor(tester, const Duration(seconds: 1));
      expect(find.text('unread error'), findsOneWidget);
      expect(owner.debugNoticeCount, 1); // only the error: SDK did not close it
      await pumpFor(tester, const Duration(seconds: 6));
      expect(find.text('saved'), findsNothing);
      expect(handle.isFinished, isTrue);
      expect(owner.debugNoticeCount, 0);
    },
  );
}
