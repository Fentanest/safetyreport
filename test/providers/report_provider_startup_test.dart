import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/main.dart' show StartupLoadingScreen;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/db_failure.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DbFailureDiagnostics.sinkForTest = (_, _) {};
  });
  tearDown(() {
    ReportProvider.openDatabaseForInit = null;
    DbFailureDiagnostics.sinkForTest = null;
    ReportProvider.startupDatabasePending.value = false;
  });

  for (final fail in [false, true]) {
    testWidgets('startup beyond 30s retains one open, settled fail=$fail', (
      tester,
    ) async {
      final open = Completer<void>();
      var calls = 0;
      ReportProvider.openDatabaseForInit = () {
        calls++;
        return open.future;
      };
      final provider = ReportProvider();
      final init = provider.init();
      await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
      await tester.pump();
      expect(calls, 1);
      expect(identical(provider.init(), init), isTrue);
      await tester.pump(const Duration(seconds: 31));
      expect(provider.isInitialized, isFalse);
      expect(calls, 1);
      expect(find.text('DB 준비가 늦어지고 있어요…'), findsOneWidget);
      expect(
        find.text('시간이 걸리고 있어요. 기존 신고 내용은 그대로예요. 준비가 끝나면 자동으로 넘어가요.'),
        findsOneWidget,
      );
      expect(find.textContaining('종료'), findsNothing, reason: '재시작 안내 금지');
      // An indefinitely pending open stays unready with an explanation. There
      // is no retry action that could spawn a parallel open/migration.
      await tester.pump(const Duration(minutes: 5));
      expect(provider.isInitialized, isFalse);
      expect(identical(provider.init(), init), isTrue);
      expect(calls, 1);
      if (fail) {
        open.completeError(Exception('database is locked secret-token'));
      } else {
        open.complete();
      }
      await tester.pump();
      await init;
      expect(provider.isInitialized, isTrue);
      expect(provider.errorMessage, fail ? contains('DB가 다른 작업') : isNull);
      expect(provider.errorMessage ?? '', isNot(contains('secret-token')));
      expect(calls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      provider.dispose();
    });
  }

  testWidgets('disposing splash before delay cancels notice timer', (
    tester,
  ) async {
    ReportProvider.startupDatabasePending.value = true;
    await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 31));
    expect(tester.takeException(), isNull);
  });
  testWidgets('gate wait after DB settles does not report a DB delay', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: StartupLoadingScreen()));
    await tester.pump(const Duration(minutes: 2));
    expect(find.text('DB 준비가 늦어지고 있어요…'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
