// P2: 공식 계정 변경 진입 게이트(`requireLocalOwnerForChange`) 진리표 고정.
//
// v2.7.5 조건(identity·kakao 일치)을 그대로 두고 폰 DB 주인 표식 대조만
// 더했다. 넓어진 셀은 없고, 좁아진 셀은 1개(표식 불일치 거절)다.
// 206·Supabase·정부 서버를 쓰지 않는다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _reset() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

Future<void> _setOwner(String owner) async {
  final db = await LocalDbService.db;
  await db.insert('sync_meta', {
    'key': LocalDbService.kakaoMemberMetaKey,
    'value': owner,
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_owner_gate_test_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await _reset();
  });

  tearDown(() async {
    LocalDbService.currentKakaoId = realKakao;
    LocalDbService.accountChangeIdentity = realIdentity;
    await LocalDbService.closeDb();
  });

  tearDownAll(() async {
    dir.deleteSync(recursive: true);
  });

  void stub({String? kakao, String? identityKakao}) {
    LocalDbService.currentKakaoId = () async => kakao;
    LocalDbService.accountChangeIdentity = () async => identityKakao == null
        ? null
        : (
            kakaoId: identityKakao,
            fingerprint: 'test-fingerprint',
            connectedAt: 'test-connected-at',
          );
  }

  Future<void> expectRefused() => expectLater(
    LocalDbService.requireLocalOwnerForChange(),
    throwsA(
      isA<ForeignDatabaseException>().having(
        (e) => e.toString(),
        'message',
        contains('카카오 계정을 확인하지 못했어요'),
      ),
    ),
  );

  test('identity 없음 + 직접 확인 있음 → 로컬로 통과 (세션 없는 폰)', () async {
    stub(kakao: '910001', identityKakao: null);
    final checked = await LocalDbService.requireLocalOwnerForChange();
    expect(checked.kakao, '910001');
    expect(checked.localOnly, isTrue);
    expect(checked.identity.kakaoId, '910001');
    // 로컬 identity는 결정적이라 재시작·재개 비교가 안정적이다.
    final again = await LocalDbService.requireLocalOwnerForChange();
    expect(again.identity, checked.identity);
  });

  test('identity 없음 + 주인 표식 일치 → 로컬로 통과', () async {
    stub(kakao: '910001', identityKakao: null);
    await _setOwner('910001');
    final checked = await LocalDbService.requireLocalOwnerForChange();
    expect(checked.localOnly, isTrue);
    expect(checked.identity.kakaoId, '910001');
  });

  test('identity 없음 + 주인 표식 다름 → 거절', () async {
    stub(kakao: '910001', identityKakao: null);
    await _setOwner('910002');
    await expectRefused();
  });

  test('kakao 확인 불가 → 거절 (v2.7.5 동일)', () async {
    stub(kakao: null, identityKakao: '910001');
    await expectRefused();
  });

  test('kakao 확인 불가 + 세션 없음 → 거절', () async {
    stub(kakao: null, identityKakao: null);
    await expectRefused();
  });

  test('206 세션 번호 다름 + 주인 없음 → 거절 (v2.7.5 동일)', () async {
    stub(kakao: '910001', identityKakao: '910002');
    await expectRefused();
  });

  test('206 세션 번호 다름 + 주인 일치 → 거절 (세션 무결성 복원)', () async {
    stub(kakao: '910001', identityKakao: '910002');
    await _setOwner('910001');
    await expectRefused();
  });

  test('주인 표식 다름 + 세션 일치 → 거절 (좁아진 셀)', () async {
    stub(kakao: '910001', identityKakao: '910001');
    await _setOwner('910002');
    await expectRefused();
  });

  test('주인 표식 일치 + 세션 일치 → 통과', () async {
    stub(kakao: '910001', identityKakao: '910001');
    await _setOwner('910001');
    final checked = await LocalDbService.requireLocalOwnerForChange();
    expect(checked.kakao, '910001');
    expect(checked.identity.kakaoId, '910001');
    expect(checked.localOnly, isFalse);
  });

  test('주인 없음 + 세션 일치 → 통과 (v2.7.5 동일, 뒤에서 기록)', () async {
    stub(kakao: '910001', identityKakao: '910001');
    expect(await LocalDbService.dbOwner(), isNull);
    final checked = await LocalDbService.requireLocalOwnerForChange();
    expect(checked.kakao, '910001');
    expect(checked.localOnly, isFalse);
  });
}
