import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

void main() {
  late BuildContext context;
  Future<void> mount(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (ctx) {
            context = ctx;
            return const SizedBox();
          },
        ),
      ),
    ),
  );

  testWidgets('action notice expires at its declared duration', (tester) async {
    await mount(tester);
    showSrSnack(
      context,
      'saved',
      duration: const Duration(seconds: 15),
      action: SnackBarAction(label: 'open', onPressed: () {}),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 14));
    expect(find.text('saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('saved'), findsNothing);
  });

  testWidgets('errors overtake information and retain both errors', (
    tester,
  ) async {
    await mount(tester);
    showSrSnack(
      context,
      'saved',
      duration: const Duration(seconds: 15),
      action: SnackBarAction(label: 'open', onPressed: () {}),
    );
    await tester.pumpAndSettle();
    showSrSnack(context, 'queued info');
    showSrSnack(context, 'refused', kind: SrSnackKind.error);
    showSrSnack(context, 'second error', kind: SrSnackKind.error);
    await tester.pumpAndSettle();
    expect(find.text('saved'), findsNothing);
    expect(find.text('refused'), findsOneWidget);
    expect(find.text('second error'), findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('second error'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('queued info'), findsOneWidget);
  });
}
