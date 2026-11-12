import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/permission_service.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:safetyreport/widgets/notification_sources_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/ui_harness.dart' show loadGoldenFonts;

/// Optional export of the real widget's iOS branch, not a device screenshot or
/// a golden baseline update. Render on Linux with Korean Noto/Material fonts.
void main() {
  testWidgets(
    'iOS notification settings render with all sources and readable guide',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      PermissionService.platformOverrideForTest = TargetPlatform.iOS;
      addTearDown(() => PermissionService.platformOverrideForTest = null);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final output = Platform.environment['NOTIFICATION_SOURCE_RENDER_DIR'];
      if (output != null) expect(await loadGoldenFonts(), isNull);
      final base = AppTheme.light();
      await tester.pumpWidget(
        MaterialApp(
          theme: base.copyWith(
            platform: TargetPlatform.iOS,
            textTheme: base.textTheme.apply(fontFamily: 'Roboto'),
            primaryTextTheme: base.primaryTextTheme.apply(fontFamily: 'Roboto'),
            appBarTheme: base.appBarTheme.copyWith(
              titleTextStyle: base.appBarTheme.titleTextStyle!.copyWith(
                fontFamily: 'Roboto',
              ),
            ),
          ),
          home: RepaintBoundary(
            key: const ValueKey('ios-render'),
            child: Scaffold(
              appBar: AppBar(title: const Text('앱 설정')),
              body: const SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: NotificationSourcesCard(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('알림 인식'), findsOneWidget);
      expect(
        find.text('개별 신고 알람 즉시 반영을 위해 카카오톡에서 안전신문고 알림톡을 차단해 주세요'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      if (output != null) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('ios-render')),
        );
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File('$output/ios-notification-light.png');
          await file.writeAsBytes(bytes!.buffer.asUint8List(), flush: true);
          image.dispose();
        });
      }
    },
  );
}
