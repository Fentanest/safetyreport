import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:in_app_update/in_app_update.dart';
import 'package:safetyreport/services/play_update_status.dart';
import 'package:safetyreport/widgets/play_version_row.dart';
import '../services/play_update_status_test.dart' show info;

void main() {
  testWidgets(
    'version row fits narrow large-text screen and shows explicit install action',
    (tester) async {
      tester.view.resetPhysicalSize();
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final status = PlayUpdateStatus(
        installer: () async => 'com.android.vending',
        check: () async => info(install: InstallStatus.downloaded),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: SingleChildScrollView(
                child: PlayVersionRow(version: '2.7.0', status: status),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('설치하고 다시 시작'), findsOneWidget);
      expect(find.textContaining('이 기기에 Google Play가 제공'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'non Play install says unavailable without blocking other actions',
    (tester) async {
      final status = PlayUpdateStatus(installer: () async => 'adb');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayVersionRow(version: '2.7.0', status: status),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('버전 확인 불가'), findsOneWidget);
      expect(find.text('업데이트'), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );
}
