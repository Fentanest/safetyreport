// D178: retired transfer phases cannot resume. Only settings reset remains.
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/client_retirement_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/pump_until.dart';

class _Provider extends ReportProvider {
  final reset = Completer<void>();

  /// Set when [resetConfig] is actually entered — a real signal instead of a timer.
  final resetEntered = Completer<void>();
  int calls = 0;

  /// When true the next [resetConfig] call fails before waiting on [reset].
  bool failNext = false;

  @override
  Future<void> resetConfig() async {
    calls++;
    if (!resetEntered.isCompleted) resetEntered.complete();
    if (failNext) {
      failNext = false;
      throw Exception('설정을 초기화하지 못했어요.');
    }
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
      await pumpUntil(
        tester,
        () => provider.resetEntered.isCompleted,
        reason: 'resetConfig to be entered',
      );
      await pumpUntil(
        tester,
        () => find.byType(LinearProgressIndicator).evaluate().isNotEmpty,
        reason: 'the progress indicator to be drawn while reset is running',
      );
      expect(provider.calls, 1);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      // The confirm button is replaced by the indicator, so a second submission
      // has no target; repeated taps on the progress area must not call again.
      expect(find.widgetWithText(FilledButton, '확인'), findsNothing);
      for (var i = 0; i < 5; i++) {
        await tester.tap(
          find.byType(LinearProgressIndicator),
          warnIfMissed: false,
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(provider.calls, 1, reason: 'duplicate submission while working');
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

  testWidgets(
    'D178 a failed reset shows the error and retries to completion',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.pendingDbImport: 'convert:/synthetic/old.db',
        AppPrefsKeys.pcRestoreHintPending: true,
      });
      final provider = _Provider()..failNext = true;
      addTearDown(provider.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: const MaterialApp(home: ClientRetirementScreen()),
        ),
      );
      await tester.tap(find.widgetWithText(FilledButton, '확인'));
      await pumpUntil(
        tester,
        () => find.text('설정을 초기화하지 못했어요.').evaluate().isNotEmpty,
        reason: 'the reset failure message to be shown',
      );
      expect(provider.calls, 1);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.widgetWithText(FilledButton, '다시 시도'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        'convert:/synthetic/old.db',
        reason: 'persisted import must not be discarded by a failed reset',
      );

      await tester.tap(find.widgetWithText(FilledButton, '다시 시도'));
      await pumpUntil(
        tester,
        () => provider.calls == 2,
        reason: 'the retry to call resetConfig again',
      );
      await pumpUntil(
        tester,
        () => find.byType(LinearProgressIndicator).evaluate().isNotEmpty,
        reason: 'the progress indicator to be drawn during the retry',
      );
      provider.reset.complete();
      await pumpUntil(
        tester,
        () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        reason: 'the retry to finish and hide the progress indicator',
      );
      expect(tester.takeException(), isNull);
      expect(provider.calls, 2);
      expect(find.widgetWithText(FilledButton, '확인'), findsOneWidget);
      expect(find.text('설정을 초기화하지 못했어요.'), findsNothing);
      expect(
        prefs.getString(AppPrefsKeys.pendingDbImport),
        'convert:/synthetic/old.db',
      );
    },
  );
}
