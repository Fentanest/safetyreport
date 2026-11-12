import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

void main() {
  testWidgets('native content retains button, duration, latest identity and exact close', (tester) async {
    final key = GlobalKey<ScaffoldMessengerState>();
    await tester.pumpWidget(MaterialApp(scaffoldMessengerKey: key,
      home: const Scaffold(body: Text('screen'))));
    final messenger = key.currentState!;
    showSrSnackOn(messenger, 'important', kind: SrSnackKind.error);
    await tester.pumpAndSettle();
    SnackBar native(String text) => SnackBar(content: Column(mainAxisSize: MainAxisSize.min,
      children: [Text('title'), Text(text)]), duration: const Duration(seconds: 4),
      persist: false, action: SnackBarAction(label: 'open', onPressed: () {}));
    final old = showSrSnackBarOn(messenger, native('old'), infoReplacementKey: 'native-notification');
    final latest = showSrSnackBarOn(messenger, native('latest'), infoReplacementKey: 'native-notification');
    expect(await old.closed, SnackBarClosedReason.remove);
    latest.close(); // Marked read while waiting; do not close the unrelated error.
    await tester.pump();
    expect(find.text('important'), findsOneWidget);
    expect(await latest.closed, SnackBarClosedReason.hide);
    final visible = showSrSnackBarOn(messenger, native('visible'), infoReplacementKey: 'native-notification');
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('title'), findsOneWidget);
    expect(find.text('visible'), findsOneWidget);
    expect(find.widgetWithText(SnackBarAction, 'open'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(await visible.closed, SnackBarClosedReason.timeout);
    expect(find.text('visible'), findsNothing);
  });
}
