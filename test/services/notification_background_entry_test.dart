// P1-2: 알림(백그라운드) 개인 경로 분리. 개인 알림 수집은 공유 선택·공유
// 성패와 무관하게 항상 개인 경로로 돈다. 공유 확인 실패가 개인 결과를
// 바꾸지 않는다. runNotificationBackground 진입 시험(값 단언).
// 실제 DB를 쓴다(일반 async 시험). 206 HTTP 0 — 테스트 환경은 미설정이라
// 실제 요청이 나갈 수 없고, backgroundCheck 기록으로 actual_http를 단언한다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/notification_background.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

Future<void> _configureOfficial({String username = 'user1'}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(AppPrefsKeys.appMode, 'standalone');
  await prefs.setString(AppPrefsKeys.standaloneUsername, username);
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
  final reasons = <String>[];
  var sawActualHttp = false;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('notif-entry-');
    await databaseFactory.setDatabasesPath(dir.path);
    await _resetPersonalDb();
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    reasons.clear();
    sawActualHttp = false;
    RuntimeDiagnostics.sink = (line) {
      try {
        final body = jsonDecode(line.substring('SR_U2 '.length)) as Map;
        if (body['event'] == 'backgroundCheck') {
          reasons.add(body['reason'] as String);
          if (body['actual_http'] == true) sawActualHttp = true;
        }
      } catch (_) {}
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel(_channelName),
          (call) async {
            switch (call.method) {
              case 'notificationWorkScope':
                return 'scope-1';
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
                return null;
              default:
                throw StateError('unexpected ${call.method}');
            }
          },
        );
  });

  tearDown(() async {
    RuntimeDiagnostics.sink = null;
    CloudAvailability.shared = null;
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

  Future<String> entry() async {
    await runNotificationBackground();
    return reasons.isEmpty ? 'no-checks' : reasons.last;
  }

  test('unselected phone drains personally', () async {
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse, reason: '미연동 폰의 206 요청 0');
  });

  test('selected phone with failing shared check still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    // 미설정 환경이라 공유 확인은 서버에 닿지 못하고 needs_foreground가 된다.
    // 그래도 개인 수집은 돌아야 한다(지금 코드는 'needs_foreground'로 끝난다).
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });

  test('revoked user still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('revoke_pending', jsonEncode({'grant_id': 'g'}));
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });

  test('server wait still drains personally', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    CloudAvailability.shared = _Cooling();
    expect(await entry(), 'drained');
    expect(sawActualHttp, isFalse);
  });
}

class _Cooling extends CloudAvailability {
  _Cooling() : super(_UnusedStore(), 'https://proj.supabase.test') {
    nextAttemptAt = DateTime.now().add(const Duration(minutes: 10));
    rateLimited = true;
  }
  @override
  Future<bool> coolingDown() async => true;
}

class _UnusedStore implements CommunityStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
