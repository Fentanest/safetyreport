import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

void main() {
  testWidgets(
    'action read-close cannot make the SDK auto-hide the next unread error',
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
      late SrSnackHandle native;
      native = showSrSnackOn(
        key.currentState!,
        'native',
        action: SnackBarAction(
          label: 'open',
          onPressed: () {
            // Main's payload action opens detail, whose information hide/read
            // callback closes this handle. A failure can enqueue the next error.
            native.close();
            showSrSnackOn(
              key.currentState!,
              'unread next error',
              kind: SrSnackKind.error,
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('unread next error'), findsOneWidget);
      expect(owner.debugNoticeCount, 1);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(owner.debugNoticeCount, 0);
    },
  );

  for (final reason in [
    SnackBarClosedReason.action,
    SnackBarClosedReason.swipe,
    SnackBarClosedReason.dismiss,
  ]) {
    testWidgets(
      'SDK $reason before the new error painted is not that error user acknowledgement',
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
        showSrSnackOn(
          key.currentState!,
          'not yet seen',
          kind: SrSnackKind.error,
        );
        key.currentState!.hideCurrentSnackBar(reason: reason);
        await tester.pumpAndSettle();
        expect(find.text('not yet seen'), findsOneWidget);
        expect(owner.debugNoticeCount, 1);
      },
    );
  }
}
