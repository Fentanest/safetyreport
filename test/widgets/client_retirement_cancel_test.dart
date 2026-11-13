// D178: retired transfer phases cannot resume. Only settings reset remains.
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/client_retirement_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Provider extends ReportProvider {
  final reset = Completer<void>();
  int calls = 0;
  @override
  Future<void> resetConfig() async {
    calls++;
    await reset.future;
  }
}

void main() {
  testWidgets(
    'D178 reset cannot be double-submitted, keeps pending and survives screen disposal',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'convert:/synthetic/old.db',
        AppPrefsKeys.pcRestoreHintPending: true,
      });
      final provider = _Provider();
      addTearDown(provider.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: const MaterialApp(home: ClientRetirementScreen()),
        ),
      );
      expect(find.text('나중에 하기'), findsNothing);
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(provider.calls, 1);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        'convert:/synthetic/old.db',
      );
      expect(prefs.getBool(AppPrefsKeys.pcRestoreHintPending), isNull);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      provider.reset.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(provider.calls, 1);
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        'convert:/synthetic/old.db',
      );
    },
  );
}
