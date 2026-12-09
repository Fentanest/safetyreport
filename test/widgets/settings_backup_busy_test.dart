// Reviewer(sol) gatedb-3995fa40 P3: a connection left open by another engine makes a
// file operation refuse with DatabaseStorageBusy. The settings screen must keep that plain
// reason ("지금은 자료를 사용 중이라 이 작업을 할 수 없어요.") instead of the generic file-save failure.
//
// #156 3-a removed the personal DB backup button. The remaining user-reachable file export
// is 공유 기록 저장, so this test guards the same UI mapping on that path.
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/file_storage.dart' show DatabaseStorageBusy;

class Paths extends PathProviderPlatform {
  Paths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

class P extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  bool get isStandaloneDemo => false;
  @override
  Future<void> refreshAll() async {}
}

void main() {
  testWidgets(
    'sharing-record export preserves a DB Busy reason instead of a generic save failure',
    (t) async {
      late Directory root;
      final paths = PathProviderPlatform.instance;
      await t.runAsync(() async {
        root = await Directory.systemTemp.createTemp('gatedb3995-ui-');
        SharedPreferences.setMockInitialValues({});
      });
      PathProviderPlatform.instance = Paths(root.path);
      PackageInfo.setMockInitialValues(
        appName: 'test',
        packageName: 'test',
        version: '1',
        buildNumber: '1',
        buildSignature: '',
      );
      const perm = MethodChannel('com.fentanest.mysafetyreport/permissions');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        perm,
        (_) async => false,
      );
      SettingsScreen.sharingRecordsExportOverride = (_) async {
        throw const DatabaseStorageBusy();
      };
      final provider = P();
      t.view.physicalSize = const Size(1000, 6000);
      t.view.devicePixelRatio = 1;
      try {
        await t.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider,
            child: const MaterialApp(home: SettingsScreen()),
          ),
        );
        for (var i = 0; i < 10; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 20));
        }
        final button = find.text('공유 기록 저장');
        await t.ensureVisible(button);
        await t.tap(button);
        await t.pumpAndSettle();
        await t.tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('저장'),
          ),
        );
        await t.pumpAndSettle();

        expect(
          find.text('파일을 저장하지 못했어요. 잠시 뒤 다시 시도해 주세요.'),
          findsNothing,
          reason: '저장 위치·권한 문제로 오해하게 하지 않는다',
        );
        expect(
          find.text('지금은 자료를 사용 중이라 이 작업을 할 수 없어요.'),
          findsOneWidget,
        );
        expect(find.textContaining('잠시 뒤'), findsNothing, reason: '풀릴 때를 약속하지 않는다');
      } finally {
        SettingsScreen.sharingRecordsExportOverride = null;
        await t.pumpWidget(const SizedBox());
        await t.runAsync(() async {
          await root.delete(recursive: true);
        });
        PathProviderPlatform.instance = paths;
        provider.dispose();
        t.view.reset();
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(perm, null);
        await t.pump(const Duration(seconds: 5));
      }
    },
  );
}
