import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/db_export_location.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

void main() {
  for (final entry in [
    ('파일 열기', 'file', '파일을 열 수 있는 앱이 없어요.'),
    ('공유', 'share', '공유 앱을 열지 못했어요.'),
  ]) {
    testWidgets(
      'saved location dialog shows ${entry.$2} failure without closing the dialog',
      (tester) async {
        final owner = SrSnackOwner();
        addTearDown(owner.dispose);
        const channel = MethodChannel(
          'com.fentanest.mysafetyreport/permissions',
        );
        final actions = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          (call) async {
            if (call.method == 'openDbExport') {
              actions.add((call.arguments as Map)['action'] as String);
            }
            return false;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            channel,
            null,
          ),
        );
        const saved = SavedDbExport(
          uri: 'content://synthetic/backup',
          filename: 'synthetic.db',
          location: 'Documents/synthetic',
          downloads: false,
        );
        await tester.pumpWidget(
          MaterialApp(
            builder: (_, child) => SrSnackHost(owner: owner, child: child!),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () =>
                      DbExportLocation.showLocation(context, saved),
                  child: const Text('show saved location'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('show saved location'));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, entry.$1));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(find.text(entry.$3), findsOneWidget);
        expect(actions, ['location', entry.$2]);
        final box = tester.getRect(find.text(entry.$3));
        expect(box.width, greaterThan(0));
        expect(box.height, greaterThan(0));
        final dialogCard = find
            .descendant(
              of: find.byType(AlertDialog),
              matching: find.byType(Material),
            )
            .first;
        expect(box.overlaps(tester.getRect(dialogCard)), isFalse);
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
        expect(find.text(entry.$3), findsNothing);
        expect(find.byType(AlertDialog), findsOneWidget);
        expect(owner.debugNoticeCount, 0);
        await tester.tap(find.widgetWithText(TextButton, '확인'));
        await tester.pumpAndSettle();
      },
    );
  }
}
