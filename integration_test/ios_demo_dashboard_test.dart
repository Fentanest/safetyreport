// Runs the ordinary app entrypoint and the actual Demo button. No startup,
// authentication, provider or database methods are replaced by test doubles.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/main.dart' as app;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('real app Demo opens the populated iOS dashboard', (
    tester,
  ) async {
    await app.main();
    Future<void> until(Finder finder) async {
      final end = DateTime.now().add(const Duration(seconds: 90));
      while (finder.evaluate().isEmpty && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(
        finder,
        findsWidgets,
        reason:
            'actual rendered texts: ${tester.widgetList<Text>(find.byType(Text)).map((w) => w.data).join(" | ")}',
      );
    }

    await until(find.text('Demo 보기'));
    await tester.ensureVisible(find.text('Demo 보기').first);
    await tester.tap(find.text('Demo 보기').first);
    await until(find.byType(DashboardScreen));
    await tester.pump(const Duration(seconds: 2));
    final provider = tester
        .element(find.byType(DashboardScreen).first)
        .read<ReportProvider>();
    expect(provider.isStandaloneDemo, isTrue);
    final db = await LocalDbService.db;
    expect(db.path, endsWith(LocalDbService.demoDbFileName));
    expect(
      (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
      'ok',
    );
    final reportCount =
        (await db.rawQuery('SELECT COUNT(*) AS n FROM reports')).single['n']
            as int;
    expect(reportCount, greaterThan(0));
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    final support = await getApplicationSupportDirectory();
    final ready = File('${support.path}/ios-s1-demo-ready.json');
    final release = File('${support.path}/ios-s1-demo-captured');
    if (await release.exists()) await release.delete();
    await ready.writeAsString(
      jsonEncode({
        'dashboard': true,
        'demo': provider.isStandaloneDemo,
        'database': db.path,
        'integrity': 'ok',
        'report_count': reportCount,
        'tables': tables,
      }),
      flush: true,
    );
    // Host captures the real Simulator framebuffer while the app stays here.
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!await release.exists() && DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(await release.exists(), isTrue, reason: 'host screenshot receipt');
  });
}
