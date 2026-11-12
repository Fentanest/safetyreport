// Real app entry and navigation only: no auth/provider/database/platform mocks.
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/main.dart' as app;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/dashboard_screen.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/widgets/notification_sources_card.dart';

const _guide = '개별 신고 알람 즉시 반영을 위해 카카오톡에서 안전신문고 알림톡을 차단해 주세요';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('ordinary Demo dashboard and real light notification settings', (
    tester,
  ) async {
    await app.main();
    Future<void> until(bool Function() ready) async {
      final end = DateTime.now().add(const Duration(seconds: 90));
      while (!ready() && DateTime.now().isBefore(end)) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(ready(), isTrue);
    }

    final demo = find.text('Demo 보기');
    await until(() => demo.evaluate().isNotEmpty);
    await tester.ensureVisible(demo.first);
    await tester.tap(demo.first);
    await until(() => find.byType(DashboardScreen).evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 2));
    final provider = tester
        .element(find.byType(DashboardScreen).first)
        .read<ReportProvider>();
    expect(provider.isStandaloneDemo, isTrue);
    final db = await LocalDbService.db;
    final version = await db.getVersion();
    expect(version, LocalDbService.dbVersion);
    final columns = (await db.rawQuery(
      'PRAGMA table_info(reports)',
    )).map((r) => r['name']).toSet();
    expect(columns, containsAll(['보완_첨부사진', '보완_첨부파일']));
    final integrity = (await db.rawQuery(
      'PRAGMA integrity_check',
    )).single.values.single;
    expect(integrity, 'ok');
    final count = (await db.rawQuery(
      'SELECT COUNT(*) AS n FROM reports',
    )).single['n'];
    expect(count, isPositive);
    final support = await getApplicationSupportDirectory();
    final proof = <String, Object?>{
      'demo': true,
      'user_version': version,
      'integrity': integrity,
      'report_count': count,
    };
    final ready = File('${support.path}/ios-dev274-ready.json');
    Future<void> frame(String phase) async {
      final receipt = File('${support.path}/ios-dev274-$phase-captured');
      if (await receipt.exists()) await receipt.delete();
      proof['phase'] = phase;
      await ready.writeAsString(jsonEncode(proof), flush: true);
      await until(() => receipt.existsSync());
    }

    await frame('dashboard');
    await tester.tap(find.byIcon(Icons.settings).first);
    await until(() => find.byType(SettingsScreen).evaluate().isNotEmpty);
    final card = find.byType(NotificationSourcesCard);
    await until(
      () => find
          .byKey(const ValueKey('notification-source-sms'))
          .evaluate()
          .isNotEmpty,
    );
    await tester.ensureVisible(card);
    await tester.pump(const Duration(seconds: 1));
    SwitchListTile tile(String source) => tester.widget<SwitchListTile>(
      find.byKey(ValueKey('notification-source-$source')),
    );
    expect(tile('official').value, isFalse);
    expect(tile('official').onChanged, isNull);
    expect(tile('kakao').value, isFalse);
    expect(tile('kakao').onChanged, isNull);
    expect(tile('sms').value, isTrue);
    expect(tile('sms').onChanged, isNotNull);
    expect(find.text(_guide), findsOneWidget);
    final brightness = Theme.of(tester.element(card)).brightness;
    expect(brightness, Brightness.light);
    final paragraph = tester.renderObject<RenderParagraph>(find.text(_guide));
    final guidePosition = paragraph.localToGlobal(Offset.zero);
    final media = MediaQuery.of(tester.element(card));
    final layoutErrors = <String>[];
    Object? error;
    while ((error = tester.takeException()) != null) {
      layoutErrors.add(error.toString());
    }
    proof.addAll({
      'settings': true,
      'brightness': brightness.name,
      'official_enabled': false,
      'official_interactive': false,
      'kakao_enabled': false,
      'kakao_interactive': false,
      'sms_default_enabled': true,
      'sms_interactive': true,
      'sms_preference_key': AppPrefsKeys.iosSmsRecognitionEnabled,
      'guide': _guide,
      'guide_exceeded_max_lines': paragraph.didExceedMaxLines,
      'guide_width': paragraph.size.width,
      'guide_height': paragraph.size.height,
      'guide_x': guidePosition.dx,
      'guide_y': guidePosition.dy,
      'view_width': media.size.width,
      'view_height': media.size.height,
      'guide_fits_safe_view':
          guidePosition.dx >= 0 &&
          guidePosition.dy >= media.padding.top &&
          guidePosition.dx + paragraph.size.width <= media.size.width &&
          guidePosition.dy + paragraph.size.height <=
              media.size.height - media.padding.bottom,
      'layout_errors': layoutErrors,
    });
    await frame('settings');
    await tester.tap(find.byKey(const ValueKey('notification-source-sms')));
    final prefs = await SharedPreferences.getInstance();
    await until(
      () =>
          prefs.getBool(AppPrefsKeys.iosSmsRecognitionEnabled) == false &&
          !tile('sms').value,
    );
    await prefs.reload();
    expect(prefs.getBool(AppPrefsKeys.iosSmsRecognitionEnabled), isFalse);
    proof['sms_off_saved'] = true;
    await tester.tap(find.byKey(const ValueKey('notification-source-sms')));
    await until(
      () =>
          prefs.getBool(AppPrefsKeys.iosSmsRecognitionEnabled) == true &&
          tile('sms').value,
    );
    await prefs.reload();
    expect(prefs.getBool(AppPrefsKeys.iosSmsRecognitionEnabled), isTrue);
    proof['sms_on_saved'] = true;
    await frame('complete');
    // Capture first; report real overflow rather than altering the product UI.
    expect(layoutErrors, isEmpty);
  });
}
