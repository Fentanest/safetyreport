import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

void main() {
  testWidgets(
    'external clear of a Flutter queued notice does not stall later errors',
    (tester) async {
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          home: const Scaffold(body: Text('screen')),
        ),
      );
      final messenger = key.currentState!;
      messenger.showSnackBar(const SnackBar(content: Text('DIRECT')));
      showSrSnackOn(messenger, 'INFO1');
      messenger.clearSnackBars();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 7));
      await tester.pumpAndSettle();
      showSrSnackOn(messenger, 'ERROR-LATER', kind: SrSnackKind.error);
      await tester.pumpAndSettle();
      expect(find.text('ERROR-LATER'), findsOneWidget);
    },
  );

  testWidgets(
    'closing an unpainted app handle never closes a foreign SDK banner',
    (tester) async {
      final key = GlobalKey<ScaffoldMessengerState>();
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          home: const Scaffold(body: Text('screen')),
        ),
      );
      final messenger = key.currentState!;
      messenger.showSnackBar(const SnackBar(content: Text('foreign')));
      final handle = showSrSnackOn(messenger, 'cancelled app info');
      handle.close();
      await tester.pumpAndSettle();
      expect(find.text('foreign'), findsOneWidget);
      expect(await handle.closed, SnackBarClosedReason.hide);
      showSrSnackOn(messenger, 'later error', kind: SrSnackKind.error);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('later error'), findsOneWidget);
      expect(find.text('cancelled app info'), findsNothing);
    },
  );
}
