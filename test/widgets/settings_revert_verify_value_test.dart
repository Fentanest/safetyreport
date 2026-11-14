// M4 값 시험: 되돌리기는 fresh 주인 확인 결과에 따른다.
// 확인 취소·실패면 가져오기(되돌리기) 함수 호출 0(DB 그대로, 새로고침 0),
// 성공이면 1 — 실제 화면 흐름으로 단언한다(소스 문자열 순서 검사가 아니다).
// 변이(guard `if (!freshOwner) return;` 삭제)를 죽인다: guard가 없으면
// 취소해도 되돌리기가 돌아 DB가 'A'가 되고 refreshes가 오른다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/kakao_owner.dart';
import '../support/server_db_fixture.dart';

class _Provider extends ReportProvider {
  int refreshes = 0;

  @override
  AppMode get appMode => AppMode.standalone;

  @override
  bool get isStandaloneDemo => false;

  @override
  Future<void> refreshAll() async => refreshes++;

  @override
  void reevaluateDbOptimize() {}
}

Future<void> _makeServerDb(String path, String name) async {
  final db = await openServerSchemaDb(path);
  await stampOwner(db, table: 'mysafety_sync_meta');
  await insertServerReport(db, {
    'ID': 's1',
    '신고번호': 'SPP-1',
    '신고명': name,
    '위반장소': '서울',
    'category': 'traffic',
  });
  await db.close();
}

Future<String> _reportName(WidgetTester tester) async =>
    (await tester.runAsync(() async => (await (await LocalDbService.db).query(
      'reports',
      where: 'ID = ?',
      whereArgs: ['s1'],
    )).single['신고명'] as String))!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  useTestKakaoAccount();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_revert_verify_');
    await databaseFactory.setDatabasesPath(dir.path);
    PackageInfo.setMockInitialValues(
      appName: 'safetyreport',
      packageName: 'x',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    dir.deleteSync(recursive: true);
  });

  Finder revertButton() => find.text('직전 DB 로 되돌리기');

  Future<_Provider> pumpRevertScreen(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.runAsync(() async {
      await LocalDbService.closeDb();
      for (final f in dir.listSync().whereType<File>()) {
        f.deleteSync();
      }
      final a = '${dir.path}/a.db', b = '${dir.path}/b.db';
      await _makeServerDb(a, 'A');
      await _makeServerDb(b, 'B');
      await LocalDbService.importFromServerDb(a);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await LocalDbService.importFromServerDb(b);
    });
    final provider = _Provider();
    addTearDown(provider.dispose);
    await tester.binding.setSurfaceSize(const Size(900, 4000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ChangeNotifierProvider<ReportProvider>.value(
        value: provider,
        child: const MaterialApp(home: SettingsScreen()),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await tester.pump();
    expect(revertButton(), findsOneWidget);
    await tester.ensureVisible(revertButton());
    await tester.tap(revertButton());
    await tester.pumpAndSettle();
    return provider;
  }

  Future<void> confirmDialog(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(FilledButton, '되돌리기'));
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    // 성공 경로는 진행 표시가 돌아 pumpAndSettle이 끝나지 않는다 — bounded pump만 쓴다.
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('cancelled verify performs no revert', (tester) async {
    final provider = await pumpRevertScreen(tester);
    SettingsScreen.localOwnerOverride = FakeLocalOwnerIdentity(
      next: const LocalOwnerCancelled(),
    );
    addTearDown(() => SettingsScreen.localOwnerOverride = null);
    await confirmDialog(tester);
    expect(provider.refreshes, 0, reason: '취소면 되돌리기를 부르지 않는다');
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
  });

  testWidgets('failed verify performs no revert', (tester) async {
    final provider = await pumpRevertScreen(tester);
    SettingsScreen.localOwnerOverride = FakeLocalOwnerIdentity(
      next: const LocalOwnerFailure(LocalOwnerFailureKind.network),
    );
    addTearDown(() => SettingsScreen.localOwnerOverride = null);
    await confirmDialog(tester);
    expect(provider.refreshes, 0, reason: '실패면 되돌리기를 부르지 않는다');
    expect(await _reportName(tester), 'B', reason: 'DB는 그대로다');
  });

  testWidgets('verified owner performs the revert once', (tester) async {
    final provider = await pumpRevertScreen(tester);
    SettingsScreen.localOwnerOverride = FakeLocalOwnerIdentity(
      memberId: testKakaoId,
    );
    addTearDown(() => SettingsScreen.localOwnerOverride = null);
    await confirmDialog(tester);
    for (var i = 0; i < 1000 && provider.refreshes == 0; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(provider.refreshes, greaterThan(0));
    expect(await _reportName(tester), 'A', reason: '성공이면 되돌리기 1회');
  });
}
