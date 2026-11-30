// 개인 사용 판정: 공식 계정·로컬 주인·DB 범위만 본다(206 요청 0).
// 실제 DB를 쓴다(일반 async 시험 — 위젯 FakeAsync와 섞지 않는다).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _resetDb() async {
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
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final personalDir = await Directory.systemTemp.createTemp(
      'personal-access-',
    );
    addTearDown(() => personalDir.delete(recursive: true));
    await databaseFactory.setDatabasesPath(personalDir.path);
    await _resetDb();
  });

  tearDown(_resetDb);

  Future<PersonalAccessResult> check() =>
      checkPersonalAccess(officialAccountId: () async {
        final prefs = await SharedPreferences.getInstance();
        final username = prefs.getString(AppPrefsKeys.standaloneUsername);
        return username == null || username.isEmpty ? null : username;
      });

  test('no official account is denied before touching the DB', () async {
    final result = await check();
    expect(result.status, PersonalAccessStatus.noOfficialAccount);
    expect(result.allowed, isFalse);
  });

  test('unfinished account change stays blocked', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
    await LocalDbService.setMeta(
      LocalDbService.officialChangePendingKey,
      '1',
    );
    final result = await check();
    expect(result.status, PersonalAccessStatus.accountChangePending);
    expect(result.allowed, isFalse);
  });

  test('missing official session requires login', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
    final result = await check();
    expect(result.status, PersonalAccessStatus.noOfficialAccount);
  });

  test('empty owner requires owner verification', () async {
    await _configureOfficial();
    final result = await check();
    expect(result.status, PersonalAccessStatus.ownerEmpty);
    expect(result.allowed, isFalse);
  });

  test('quarantined owner stays blocked', () async {
    await _configureOfficial();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);
    final result = await check();
    expect(result.status, PersonalAccessStatus.ownerQuarantined);
    expect(result.allowed, isFalse);
  });

  test('configured account with recorded owner is allowed', () async {
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    final result = await check();
    expect(result.status, PersonalAccessStatus.ok);
    expect(result.allowed, isTrue);
  });

  test('a DB belonging to a different locally confirmed member stays closed', () async {
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('local_owner_kakao_member_id_v1', 'different-member');
    final result = await check();
    expect(result.status, PersonalAccessStatus.ownerQuarantined);
    expect(result.allowed, isFalse);
  });

  test('a retained session for another official account stays closed', () async {
    await _configureOfficial();
    expect(await LocalDbService.adoptOwnerIfEmpty('12345'), 'ok');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'other-official');
    expect((await check()).status, PersonalAccessStatus.noOfficialAccount);
  });

  test('messages are plain language', () {
    expect(personalAccessMessage(PersonalAccessStatus.ok), isEmpty);
    for (final status in PersonalAccessStatus.values) {
      if (status == PersonalAccessStatus.ok) continue;
      final message = personalAccessMessage(status);
      expect(message, isNotEmpty, reason: '$status');
    }
    expect(
      personalAccessMessage(PersonalAccessStatus.noOfficialAccount),
      contains('안전신문고'),
    );
  });
}
