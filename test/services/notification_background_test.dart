// 알림(백그라운드) 진입 시험. 진입이 네이티브에 알린 종료 사유
// (notificationWorkFinish)를 값으로 본다. 실제 개인 DB·커뮤니티 저장소를 연다.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/notification_background.dart';
import 'package:safetyreport/services/official_session.dart';
import '../support/default_community_store.dart';

const _channelName = 'com.fentanest.mysafetyreport/permissions';

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<void> _configureOfficial() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
  await prefs.setString('official_session_epoch', 'e1');
  await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
  const storage = FlutterSecureStorage();
  await storage.write(
    key: 'official_session_v1',
    value: const OfficialSession(
      token: 't',
      username: 'user1',
      epoch: 'e1',
      cookies: {'JSESSIONID': 'j'},
    ).encode(),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late List<Map<Object?, Object?>> finishes;
  late List<String> scopes;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('notif-bg-');
    await databaseFactory.setDatabasesPath(dir.path);
    await prepareDefaultCommunityStore();
    await _resetPersonalDb();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    finishes = [];
    scopes = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), (
          call,
        ) async {
          switch (call.method) {
            case 'notificationWorkScope':
              return scopes.isEmpty ? 'scope-1' : scopes.removeAt(0);
            case 'notificationWorkCommitIdentity':
              return 'scope-1';
            case 'notificationWorkCommitGateCache':
              return null;
            case 'notificationWorkPendingCount':
              return 0;
            case 'notificationWorkPending':
              return false;
            case 'notificationWorkUnverifiedCount':
              return 0;
            case 'notificationWorkFinish':
              finishes.add(call.arguments as Map<Object?, Object?>);
              return null;
            default:
              throw StateError('unexpected ${call.method}');
          }
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), null);
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('standalone scope change finishes as scope_changed', () async {
    scopes.add('scope-2');
    await runNotificationBackground();
    expect(finishes, hasLength(1));
    expect(finishes.single['reason'], 'scope_changed');
    expect(finishes.single['success'], isFalse);
  });

  test(
    'client mode finishes without personal or shared background work',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'client');
      await runNotificationBackground();
      expect(finishes, hasLength(1));
      expect(finishes.single['reason'], 'bootstrap_failed');
      expect(finishes.single['success'], isFalse);
    },
  );
}
