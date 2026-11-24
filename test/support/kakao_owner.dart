import 'dart:convert';

// 가져오기·복원은 주인(카카오 회원번호)이 지금 로그인한 계정과 같은 DB 만 받는다(2026-09-27 사용자 결정).
// 교환 규칙을 보는 기존 시험은 모두 이 계정의 DB 로 한다 — 주인 검사 자체는 test/storage/account_owner_test.dart.
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:kakao_flutter_sdk_user/kakao_flutter_sdk_user.dart' as kakao;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const testKakaoId = '910001';

/// 이 파일의 시험 동안 "지금 로그인한 카카오 계정"을 [testKakaoId] 로 둔다.
/// 가져오기·복원 진입은 직전 직접 확인의 일회용 티켓을 요구한다.
/// 시험은 [restoreFreshDb]로 확인+진입을 한 번에 한다.
void useTestKakaoAccount() {
  final original = LocalDbService.currentKakaoId;
  setUp(() => LocalDbService.currentKakaoId = () async => testKakaoId);
  tearDown(() => LocalDbService.currentKakaoId = original);
}

/// 직접 카카오 로그인의 시험용 뒷면. 실제 SDK·206을 쓰지 않고,
/// 실제 `DirectKakaoOwner.verifyForImport`로 진짜 티켓을 만든다.
class FakeDirectKakaoBackend implements DirectKakaoBackend {
  FakeDirectKakaoBackend({this.memberId = 910001});

  int memberId;
  bool talkInstalled = true;

  /// 던지게 할 로그인 오류(없으면 성공). 취소 흉내는 호출부가 만든다.
  Object? loginError;
  Future<void> Function()? beforeLogin;

  @override
  Future<void> ensureInitialized(String nativeAppKey) async {}

  @override
  Future<bool> isKakaoTalkInstalled() async => talkInstalled;

  final List<(KakaoLoginMethod, String)> attempts = [];
  String? nickname;
  String? maskedEmail;

  @override
  Future<kakao.OAuthToken> login(KakaoLoginMethod method, String nonce) async {
    attempts.add((method, nonce));
    await beforeLogin?.call();
    final error = loginError;
    if (error != null) throw error;
    return fixtureKakaoToken(nonce);
  }

  @override
  Future<LocalOwnerAccount> account(
    kakao.OAuthToken token,
    KakaoLoginMethod method,
  ) async => LocalOwnerAccount(
    memberId: '$memberId',
    method: method,
    nickname: nickname,
    maskedEmail: maskedEmail,
  );
}

final LocalOwnerInteraction acceptTestOwner = (
  chooseMethod: (talkAvailable) async =>
      talkAvailable ? KakaoLoginMethod.talk : KakaoLoginMethod.account,
  confirm: (_) async => LocalOwnerConfirmation.accept,
);

kakao.OAuthToken fixtureKakaoToken(String nonce) {
  final payload = base64Url.encode(
    utf8.encode(
      jsonEncode({
        'exp': DateTime.utc(2099).millisecondsSinceEpoch ~/ 1000,
        'nonce': nonce,
      }),
    ),
  );
  return kakao.OAuthToken(
    'fixture-access',
    DateTime.utc(2099),
    null,
    null,
    null,
    idToken: 'fixture.$payload.signature',
  );
}

/// Most storage tests need a ticket issuer without configuring platform
/// credential channels. This fixture has no accepted Kakao credential.
class _TicketOnlyStorage extends FlutterSecureStorage {
  const _TicketOnlyStorage();

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => null;
}

/// 직전 확인처럼 일회용 티켓을 만든다(실제 issuer 사용, 가짜 backend).
/// 번호가 바뀌면 다시 부른다. 성공한 진입이 티켓 1개를 소모한다.
Future<ImportOwnerTicket> freshTicketForTest(
  String sourcePath, {
  String memberId = testKakaoId,
  ImportPurpose purpose = ImportPurpose.serverImport,
}) async {
  final owner = DirectKakaoOwner(
    backend: FakeDirectKakaoBackend(memberId: int.parse(memberId)),
    storage: const _TicketOnlyStorage(),
    nativeAppKey: 'test-key',
  );
  final ticket = await owner.verifyForImport(
    purpose: purpose,
    interaction: acceptTestOwner,
    current: () => true,
    sourcePath: sourcePath,
  );
  assert(ticket != null, 'test backend must verify');
  return ticket!;
}

/// 새 확인처럼 티켓을 만들고 바로 복원한다. 소모성이라 호출마다 확인한다.
Future<void> restoreFreshDb(
  String backupPath, [
  String memberId = testKakaoId,
  String? scopeRoot,
]) async {
  // 시험용 명시 루트: 호출자가 주면 쓰고, 아니면 백업 옆 임시 namespace
  // (시험 임시 폴더 안 — 전역 가변 정적 없음).
  return LocalDbService.replaceFromBackup(
    backupPath,
    ticket: await freshTicketForTest(
      backupPath,
      memberId: memberId,
      purpose: ImportPurpose.backupRestore,
    ),
    scopeRoot: scopeRoot ?? '$backupPath.scope',
  );
}

/// DB 에 주인을 적는다. 서버 DB 는 `mysafety_sync_meta`, 모바일 DB 는 `sync_meta`.
Future<void> stampOwner(
  DatabaseExecutor db, {
  String table = 'sync_meta',
  String owner = testKakaoId,
}) => db.insert(table, {
  'key': LocalDbService.kakaoMemberMetaKey,
  'value': owner,
}, conflictAlgorithm: ConflictAlgorithm.replace);
