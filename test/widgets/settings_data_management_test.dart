// 이슈 156 3-a/3-b: 개인 DB 파일 백업·복원 버튼과 안내를 없애고,
// 서버 백업에서 복원·파일 관리·원본 응답 폴더·공유 기록 저장·직전 DB 로 되돌리기는 유지한다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Standalone extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> refreshAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const perm = MethodChannel('com.fentanest.mysafetyreport/permissions');
  late Directory dbDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_settings_dm_');
    await databaseFactory.setDatabasesPath(dbDir.path);
  });

  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (dbDir.existsSync()) dbDir.deleteSync(recursive: true);
  });

  setUp(() async {
    await LocalDbService.closeDb();
    for (final entity in dbDir.listSync()) {
      entity.deleteSync(recursive: true);
    }
    SharedPreferences.setMockInitialValues({'app_mode': 'standalone'});
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '2.7.25',
      buildNumber: '280',
      buildSignature: '',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(perm, (_) async => false);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(perm, null);
  });

  testWidgets('파일 백업·복원은 없고 나머지 데이터 관리 항목은 남는다', (tester) async {
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final provider = _Standalone();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();

    // 없어진 것: 파일 백업·복원 버튼과 그 안내문.
    expect(find.text('DB 백업 (다운로드)'), findsNothing);
    expect(
      find.textContaining('이 휴대폰의 데이터를 파일로 백업해요.'),
      findsNothing,
    );
    expect(
      find.text('예전에 저장해 둔 백업 파일(.db)이 있으면 아래에서 복원할 수 있어요.'),
      findsNothing,
    );
    expect(find.text('DB 복원 (업로드)'), findsNothing);
    expect(find.text('직전 DB 로 되돌리기'), findsNothing);

    // 유지 항목.
    expect(find.text('서버 백업에서 복원'), findsNWidgets(2));
    expect(
      find.byKey(const ValueKey('settings-server-restore')),
      findsOneWidget,
    );
    expect(find.text('파일 관리 (내보낸 파일 · Excel)'), findsOneWidget);
    expect(find.text('원본 응답 폴더'), findsOneWidget);
    expect(find.text('공유 기록 저장'), findsOneWidget);
    expect(
      find.text('공유 문제를 확인할 때 쓰는 파일이에요. 신고 내용과 공유 기록이 들어 있어요.'),
      findsOneWidget,
    );
    expect(find.textContaining('DB 복원에는 쓰지 않아요.'), findsNothing);
  });

  testWidgets('.before_import 사본이 있으면 직전 DB 로 되돌리기 버튼이 노출된다', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      final dbPath = await LocalDbService.getDbPath();
      final backupFile = File('$dbPath.before_import.1700000000000.bak');
      backupFile.parent.createSync(recursive: true);
      backupFile.writeAsBytesSync(const [0]);
    });
    final provider = _Standalone();
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();

    expect(find.text('DB 복원 (업로드)'), findsNothing);
    expect(find.text('직전 DB 로 되돌리기'), findsOneWidget);
  });

  testWidgets(
    '화면이 열린 채로 .before_import 사본과 backupRestoreRevision 이 올라가면 되돌리기 버튼이 자동 노출된다',
    (tester) async {
      tester.view.physicalSize = const Size(900, 6000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final provider = _Standalone();
      addTearDown(provider.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider<ReportProvider>.value(
          value: provider,
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await tester.pumpAndSettle();

      expect(find.text('직전 DB 로 되돌리기'), findsNothing);

      await tester.runAsync(() async {
        final dbPath = await LocalDbService.getDbPath();
        final backupFile = File('$dbPath.before_import.1700000000000.bak');
        backupFile.parent.createSync(recursive: true);
        backupFile.writeAsBytesSync(const [0]);
        (LocalDbService.backupRestoreRevision as ValueNotifier<int>).value++;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pumpAndSettle();

      expect(find.text('직전 DB 로 되돌리기'), findsOneWidget);
    },
  );
}
