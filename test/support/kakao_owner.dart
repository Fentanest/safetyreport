// 가져오기·복원은 주인(카카오 회원번호)이 지금 로그인한 계정과 같은 DB 만 받는다(2026-09-27 사용자 결정).
// 교환 규칙을 보는 기존 시험은 모두 이 계정의 DB 로 한다 — 주인 검사 자체는 test/storage/account_owner_test.dart.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const testKakaoId = '910001';

/// 이 파일의 시험 동안 "지금 로그인한 카카오 계정"을 [testKakaoId] 로 둔다.
/// 가져오기·복원 진입은 저장 번호가 아니라 직전 직접 확인의 일회용 티켓을
/// 요구한다. 시험은 prefs를 리셋한 뒤에 [noteFreshVerifyForTest]로 기록한다
/// (리셋이 티켓을 지우므로 helper 안에서 미리 기록해도 소용없다).
void useTestKakaoAccount() {
  final original = LocalDbService.currentKakaoId;
  setUp(() => LocalDbService.currentKakaoId = () async => testKakaoId);
  tearDown(() => LocalDbService.currentKakaoId = original);
}

/// 직접 확인을 거친 것처럼 일회용 티켓을 기록한다. 번호가 바뀌면 다시 기록한다.
/// 실제 verify()는 티켓을 만들고, 가져오기·복원 1회가 성공하면 소모한다.
Future<void> noteFreshVerifyForTest([String memberId = testKakaoId]) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(DirectKakaoOwner.prefsMemberIdKey, memberId);
  await prefs.setString(DirectKakaoOwner.prefsTicketKey, 'test-ticket');
  await prefs.setString(DirectKakaoOwner.prefsTicketOwnerKey, memberId);
  await prefs.setInt(
    DirectKakaoOwner.prefsTicketGenKey,
    prefs.getInt('native_config_generation') ?? 0,
  );
}

/// 새 확인처럼 티켓을 기록하고 바로 가져온다. 소모성이라 호출마다 기록한다.
Future<int> importFreshDb(String path, [String memberId = testKakaoId]) async {
  await noteFreshVerifyForTest(memberId);
  return LocalDbService.importFromServerDb(path);
}

/// 새 확인처럼 티켓을 기록하고 바로 복원한다. 소모성이라 호출마다 기록한다.
Future<void> restoreFreshDb(
  String backupPath, [
  String memberId = testKakaoId,
]) async {
  await noteFreshVerifyForTest(memberId);
  return LocalDbService.replaceFromBackup(backupPath);
}

/// DB 에 주인을 적는다. 서버 DB 는 `mysafety_sync_meta`, 모바일 DB 는 `sync_meta`.
Future<void> stampOwner(
  DatabaseExecutor db, {
  String table = 'sync_meta',
  String owner = testKakaoId,
}) =>
    db.insert(
      table,
      {'key': LocalDbService.kakaoMemberMetaKey, 'value': owner},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
