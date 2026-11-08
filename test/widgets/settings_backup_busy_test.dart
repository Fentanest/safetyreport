// Reviewer(sol) gatedb-3995fa40 P3: a connection left open by another engine makes the personal backup
// refuse with DatabaseStorageBusy. The settings screen must keep that plain reason ("지금은 자료를 사용 중이라 이 작업을 할 수 없어요.")
// instead of the generic file-save failure.
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sqlite_connection.dart';
import '../community/fake_account.dart';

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
    'backup UI preserves a DB Busy reason instead of a generic save failure',
    (t) async {
      late Directory root;
      late Database orphan;
      final paths = PathProviderPlatform.instance;
      final lines = <String>[];
      final originalPrint = debugPrint;
      debugPrint = (String? s, {int? wrapWidth}) {
        if (s != null) lines.add(s);
      };
      await t.runAsync(() async {
        root = await Directory.systemTemp.createTemp('gatedb3995-ui-');
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        await databaseFactory.setDatabasesPath(root.path);
        SharedPreferences.setMockInitialValues({});
        setUpSecureStorage();
        await LocalDbService.setMeta(
          LocalDbService.kakaoMemberMetaKey,
          '910001',
        );
        final path = await LocalDbService.getDbPath();
        await LocalDbService.closeDb();
        orphan = await openAppDatabase(path, singleInstance: false);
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
        final button = find.text('DB 백업 (다운로드)');
        await t.ensureVisible(button);
        await t.tap(button);
        await t.pump();
        for (var i = 0; i < 30; i++) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 20));
          if (lines.any((s) => s.contains('step=personalBackup'))) break;
        }
        expect(
          lines.any((s) => s.contains('step=personalBackup')),
          isTrue,
          reason: 'the real backup service was reached',
        );
        await t.pump();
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
        await t.pumpWidget(const SizedBox());
        await t.runAsync(() async {
          await LocalDbService.closeDb();
          await orphan.close();
          await root.delete(recursive: true);
        });
        PathProviderPlatform.instance = paths;
        debugPrint = originalPrint;
        provider.dispose();
        t.view.reset();
        t.binding.defaultBinaryMessenger.setMockMethodCallHandler(perm, null);
        await t.pump(const Duration(seconds: 5));
      }
    },
  );
}
