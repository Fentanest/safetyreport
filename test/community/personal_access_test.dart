// 개인 사용 판정: 공식 계정·로컬 주인·DB 범위만 본다(206 요청 0).
// 실제 DB를 쓴다(일반 async 시험 — 위젯 FakeAsync와 섞지 않는다).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';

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

  // 이슈 182 경로 A: DB 주인과 방금 확인한 번호가 정확히 같을 때만 격리를 푼다.
  test('clearing quarantine keeps the gate closed for a different owner', () async {
    await _configureOfficial();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);

    expect(
      await LocalDbService.clearQuarantineIfOwnerMatches('910002'),
      isFalse,
    );
    expect(
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
      isTrue,
    );
    expect((await check()).status, PersonalAccessStatus.ownerQuarantined);
  });

  test('clearing quarantine refuses an empty or unowned database', () async {
    await _configureOfficial();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);
    expect(await LocalDbService.dbOwner(), isNull);

    expect(
      await LocalDbService.clearQuarantineIfOwnerMatches('910001'),
      isFalse,
    );
    expect(
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
      isTrue,
    );
    expect((await check()).status, PersonalAccessStatus.ownerQuarantined);
  });

  test('clearing quarantine refuses a blank member id', () async {
    await _configureOfficial();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);

    expect(
      await LocalDbService.clearQuarantineIfOwnerMatches(''),
      isFalse,
    );
    expect(
      await LocalDbService.clearQuarantineIfOwnerMatches(null),
      isFalse,
    );
    expect(
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
      isTrue,
    );
  });

  test('the exact same owner reopens the gate and clears quarantine', () async {
    await _configureOfficial();
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.communityOwnerQuarantined, true);

    expect(
      await LocalDbService.clearQuarantineIfOwnerMatches('910001'),
      isTrue,
    );
    expect(
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined),
      isNull,
    );
    expect(await LocalDbService.dbOwner(), '910001');
    final result = await check();
    expect(result.status, PersonalAccessStatus.ok);
    expect(result.allowed, isTrue);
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

  // R2-1: 복원 경로가 남긴 「확인된 주인 번호」 표식을 일반 accept 도 같은
  // 회원으로 맞춘다. 표식이 옛 회원에 남으면 개인 접근이 격리로 막힌다.
  test('a restore accept then a normal accept keeps the owner gate open (R2-1)',
      () async {
    await _configureOfficial();
    final backend = FakeDirectKakaoBackend(memberId: 910001);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');

    final restoreResult = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
      serverNonce: 'server-nonce',
    );
    expect(restoreResult, isA<LocalOwnerVerified>());
    expect(
      await owner.acceptForRestore(
        restoreResult as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async => true,
      ),
      isTrue,
    );
    expect(await owner.currentKakaoId(), '910001');

    backend.memberId = 910002;
    final normalResult = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    );
    expect(normalResult, isA<LocalOwnerVerified>());
    expect(
      await owner.accept(
        normalResult as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async => true,
      ),
      isTrue,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(await owner.currentKakaoId(), '910002');
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '910002');
    expect(await LocalDbService.adoptOwnerIfEmpty('910002'), 'ok');
    final result = await check();
    expect(result.status, PersonalAccessStatus.ok);
    expect(result.status, isNot(PersonalAccessStatus.ownerQuarantined));
  });

  test('a throwing record owner rolls the restore marker back (R2-1)', () async {
    final backend = FakeDirectKakaoBackend(memberId: 910001);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '900009');

    final result = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
      serverNonce: 'server-nonce',
    );
    expect(result, isA<LocalOwnerVerified>());
    await expectLater(
      owner.acceptForRestore(
        result as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async => throw StateError('owner_scope_changed'),
      ),
      throwsA(isA<StateError>()),
    );
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '900009');
    expect(await owner.currentKakaoId(), '900009');
  });

  test('a throwing record owner rolls the normal accept marker back (R2-1)',
      () async {
    final backend = FakeDirectKakaoBackend(memberId: 910002);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    final prefs = await SharedPreferences.getInstance();
    const storage = FlutterSecureStorage();
    final previous = jsonEncode({
      'member': '910001',
      'id_token': null,
      'access_token': 'a',
      'nonce': 'n',
      'expires_at': 0,
    });
    await storage.write(key: 'local_owner_kakao_accepted_v1', value: previous);
    await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '910001');

    final result = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    );
    expect(result, isA<LocalOwnerVerified>());
    await expectLater(
      owner.accept(
        result as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async => throw StateError('owner_scope_changed'),
      ),
      throwsA(isA<StateError>()),
    );
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '910001');
    expect(
      await storage.read(key: 'local_owner_kakao_accepted_v1'),
      previous,
    );
    expect(await owner.currentKakaoId(), '910001');
  });

  // R3-1: DB 커밋 뒤 응답만 끊긴 예외는 자격·표식을 유지한다. 권위 있는 DB
  // 주인을 다시 읽어 같을 때만 남긴다.
  test('a committed owner survives a throwing record owner on the normal accept (R3-1)',
      () async {
    await _configureOfficial();
    final backend = FakeDirectKakaoBackend(memberId: 910001);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');

    final first = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    );
    expect(first, isA<LocalOwnerVerified>());
    expect(
      await owner.accept(
        first as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async {
          await LocalDbService.setMeta(
            LocalDbService.kakaoMemberMetaKey,
            '910001',
          );
          return true;
        },
      ),
      isTrue,
    );

    backend.memberId = 910002;
    final second = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    );
    expect(second, isA<LocalOwnerVerified>());
    await expectLater(
      owner.accept(
        second as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async {
          await LocalDbService.setMeta(
            LocalDbService.kakaoMemberMetaKey,
            '910002',
          );
          throw StateError('owner_ack_lost');
        },
      ),
      throwsA(isA<StateError>()),
    );

    final prefs = await SharedPreferences.getInstance();
    expect(await LocalDbService.dbOwner(), '910002');
    expect(await owner.currentKakaoId(), '910002');
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '910002');
    final access = await check();
    expect(access.status, PersonalAccessStatus.ok);
    expect(access.status, isNot(PersonalAccessStatus.ownerQuarantined));
  });

  test('a committed owner survives a throwing record owner on the restore accept (R3-1)',
      () async {
    await _configureOfficial();
    final backend = FakeDirectKakaoBackend(memberId: 910002);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '910001');
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');

    final result = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
      serverNonce: 'server-nonce',
    );
    expect(result, isA<LocalOwnerVerified>());
    await expectLater(
      owner.acceptForRestore(
        result as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async {
          await LocalDbService.setMeta(
            LocalDbService.kakaoMemberMetaKey,
            '910002',
          );
          throw StateError('owner_ack_lost');
        },
      ),
      throwsA(isA<StateError>()),
    );

    expect(await LocalDbService.dbOwner(), '910002');
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '910002');
    expect(await owner.currentKakaoId(), '910002');
    final access = await check();
    expect(access.status, PersonalAccessStatus.ok);
    expect(access.status, isNot(PersonalAccessStatus.ownerQuarantined));
  });

  test('a committed owner survives a throwing record owner on the server nonce accept (R3-1)',
      () async {
    await _configureOfficial();
    final backend = FakeDirectKakaoBackend(memberId: 910002);
    final owner = DirectKakaoOwner(backend: backend, nativeAppKey: 'test-key');
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, '910001');
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, '910001');

    final result = await owner.verify(
      interaction: acceptTestOwner,
      current: () => true,
      serverNonce: 'server-nonce',
    );
    expect(result, isA<LocalOwnerVerified>());
    await expectLater(
      owner.accept(
        result as LocalOwnerVerified,
        current: () async => true,
        recordOwner: () async {
          await LocalDbService.setMeta(
            LocalDbService.kakaoMemberMetaKey,
            '910002',
          );
          throw StateError('owner_ack_lost');
        },
      ),
      throwsA(isA<StateError>()),
    );

    expect(await LocalDbService.dbOwner(), '910002');
    expect(prefs.getString(DirectKakaoOwner.prefsMemberIdKey), '910002');
    expect(await owner.currentKakaoId(), '910002');
    final access = await check();
    expect(access.status, PersonalAccessStatus.ok);
    expect(access.status, isNot(PersonalAccessStatus.ownerQuarantined));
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
    expect(
      personalAccessMessage(PersonalAccessStatus.ownerQuarantined),
      '예전 자료에 연결된 카카오 계정을 확인하지 못해 그대로 두었어요. '
      '아래에서 서버 백업으로 복원하거나, 예전 자료를 비우고 새로 시작하거나, '
      '문의하기로 알려 주세요.',
    );
  });
}
