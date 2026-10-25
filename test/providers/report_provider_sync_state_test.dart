import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Counting extends ReportProvider {
  int refreshes = 0;
  @override
  Future<void> refreshAll() async => refreshes++;
}

// 2026-10-26 사용자 보고: 동기화 화면을 나간 뒤 동기화가 끝나면 (1) 대시보드·앱바의 진행 표시가 계속 돌았고
// (2) 중복 신고 탭 등이 당겨서 새로고침하기 전까지 옛 자료를 보였다. Standalone 의 '동기화 중' 표시와
// 끝난 뒤 자료 다시 읽기는 화면이 아니라 엔진 실행 상태를 따라야 한다.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('sync-state-');
    await databaseFactory.setDatabasesPath(dir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    await dir.delete(recursive: true);
  });
  tearDown(() => SyncEngine.setRunningForTest(false));

  Future<_Counting> provider(Map<String, Object> prefs) async {
    SharedPreferences.setMockInitialValues(prefs);
    final p = _Counting();
    await p.init();
    addTearDown(p.dispose);
    return p;
  }

  test('Standalone: 화면 없이도 엔진이 돌면 진행 중, 멈추면 꺼지고 자료를 한 번 다시 읽는다', () async {
    final p = await provider({
      'appMode': 'standalone',
      'standaloneUsername': 'fixture',
    });
    var notified = 0;
    p.addListener(() => notified++);

    SyncEngine.setRunningForTest(true);
    expect(p.isSyncing, isTrue);
    expect(notified, 1);
    expect(p.refreshes, 0);

    SyncEngine.setRunningForTest(false);
    expect(p.isSyncing, isFalse);
    expect(notified, 2);
    expect(p.refreshes, 1);

    // 동기화 화면이 남긴 옛 값(setSyncing)은 Standalone 표시를 다시 켜지 않는다.
    p.setSyncing(true);
    expect(p.isSyncing, isFalse);
  });

  test('Standalone: 별점 주기가 FGS 를 잡은 동안 시작·종료한 동기화도 놓치지 않는다', () async {
    final p = await provider({
      'appMode': 'standalone',
      'standaloneUsername': 'fixture',
    });
    await SyncEngine.acquireFgs('별점 주기 진행 중...');
    addTearDown(SyncEngine.releaseFgs);
    expect(p.isSyncing, isFalse); // 별점 주기는 수집이 아니다.

    SyncEngine.setRunningForTest(true);
    expect(p.isSyncing, isTrue);
    SyncEngine.setRunningForTest(false);
    expect(p.isSyncing, isFalse);
    expect(p.refreshes, 1);
  });

  test('Standalone 데모: 표시만 따라가고 자료 다시 읽기는 하지 않는다', () async {
    final p = await provider({
      'appMode': 'standalone',
      'standaloneUsername': 'fixture',
      'standaloneDemoMode': true,
    });
    SyncEngine.setRunningForTest(true);
    SyncEngine.setRunningForTest(false);
    expect(p.isSyncing, isFalse);
    expect(p.refreshes, 0);
  });

  test('Client: 진행 표시는 서버 확인(setSyncing)을 그대로 쓴다', () async {
    final p = await provider({
      'appMode': 'server',
      'baseUrl': 'https://fixture.test',
      'apiKey': 'synthetic',
    });
    p.setSyncing(true);
    expect(p.isSyncing, isTrue);
    SyncEngine.setRunningForTest(true);
    SyncEngine.setRunningForTest(false);
    expect(p.isSyncing, isTrue);
    expect(p.refreshes, 0);
  });
}
