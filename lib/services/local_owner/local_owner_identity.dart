/// 206을 거치지 않는 직접 카카오 로그인의 주인 확인 인터페이스.
///
/// FLOW 갈래가 쓰는 접점이다. 이 파일은 206·`CommunityAuthService`에
/// 의존하지 않는다. 실제 확인(카카오 SDK)과 시험용 가짜가 이 모양을 따른다.
///
/// 용어: "로컬 주인"은 폰 DB의 주인(`sync_meta['kakao_member_id']`,
/// 카카오 앱별 회원번호 숫자 문자열)이다. "공유 세션"은 지도 공유용
/// 206 세션으로, 이 파일의 밖(`CommunityAuthService`)이 맡는다.
library;

/// 직접 주인 확인이 실패한 종류.
enum LocalOwnerFailureKind {
  /// 카카오 네이티브 앱 키가 빌드에 없어 SDK를 시작할 수 없음.
  notConfigured,

  /// 카카오톡·카카오계정 로그인 자체를 쓸 수 없음(취소 제외).
  unavailable,

  /// 통신 문제로 번호를 확인하지 못함.
  network,

  /// 화면·공식 계정·DB 범위가 인증 중 바뀜.
  scopeChanged,

  /// 그 밖의 원인(원인 문자열은 [LocalOwnerResult.message]에만 둔다).
  unknown,
}

enum KakaoLoginMethod { talk, account }

enum LocalOwnerConfirmation { accept, chooseAgain, cancel }

/// Display data from one Kakao authentication.
final class LocalOwnerAccount {
  const LocalOwnerAccount({
    required this.memberId,
    required this.method,
    this.nickname,
    this.maskedEmail,
  });

  final String memberId;
  final KakaoLoginMethod method;
  final String? nickname;
  final String? maskedEmail;
}

typedef LocalOwnerInteraction = ({
  Future<KakaoLoginMethod?> Function(bool talkAvailable) chooseMethod,
  Future<LocalOwnerConfirmation> Function(LocalOwnerAccount) confirm,
});

/// 직접 카카오 주인 확인의 결과.
///
/// - [LocalOwnerVerified]: 확인됨. [memberId]는 숫자 문자열(카카오 앱별 회원번호).
/// - [LocalOwnerCancelled]: 사용자가 로그인을 취소함. 재시도는 FLOW가 정한다.
/// - [LocalOwnerFailure]: 실패. 종류는 [kind]로만 구분한다.
sealed class LocalOwnerResult {
  const LocalOwnerResult();
}

/// 확인됨. [memberId]는 카카오 앱별 회원번호의 숫자 문자열이다.
base class LocalOwnerVerified extends LocalOwnerResult {
  const LocalOwnerVerified(this.memberId);

  /// 카카오 앱별 회원번호 숫자 문자열. 토큰·키가 아니다.
  final String memberId;
}

/// 사용자가 카카오 로그인을 취소함.
final class LocalOwnerCancelled extends LocalOwnerResult {
  const LocalOwnerCancelled();
}

/// 실패. 식별값·토큰·키는 담지 않는다.
final class LocalOwnerFailure extends LocalOwnerResult {
  const LocalOwnerFailure(this.kind, [this.message = '']);

  final LocalOwnerFailureKind kind;

  /// 사람에게 보여줄 문장이 아니라 구분용 메모다. 번호·토큰·키를 적지 않는다.
  final String message;
}

/// 206을 거치지 않는 폰 DB 주인 확인자.
///
/// 구현은 카카오에 직접 연결한다. 206·`CommunityAuthService`를 부르지 않는다.
/// 진행 중에 계정·DB가 바뀌면 호출자가 결과를 버린다(결과에 scope를 담지 않음).
abstract class LocalOwnerIdentity {
  /// Authenticate and ask the user to confirm. The result is still a candidate.
  Future<LocalOwnerResult> verify({
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  });

  /// Publish a confirmed candidate after the caller validates its DB scope.
  /// [recordOwner] may stamp an empty DB only after that credential is durable.
  /// Return false from it only when the stamp was definitively refused.
  Future<bool> accept(
    LocalOwnerVerified result, {
    required Future<bool> Function() current,
    Future<bool> Function()? recordOwner,
  });

  /// 마지막으로 확인한 주인 번호. 확인할 수 없으면 null(→ 거절)이다.
  Future<String?> currentKakaoId();

  /// 가져오기·복원·되돌리기 직전에 직접 확인을 하고, 그 1회에만 쓰는 티켓을
  /// 받는다. 취소하면 null, 실패하면 [LocalOwnerFailure]를 던진다.
  /// 티켓은 opaque 객체다(필드를 읽거나 만들지 않는다).
  Future<ImportOwnerTicket?> verifyForImport({
    required ImportPurpose purpose,
    required String sourcePath,
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  });
}

/// 가져오기·복원·되돌리기의 목적. 티켓은 1개 목적에만 묶인다.
enum ImportPurpose { serverImport, backupRestore, revertPrevious }

/// 직전 직접 확인 1회분의 가져오기·복원 티켓.
///
/// opaque 하다: `verifyForImport`로 받아서 가져오기·복원 진입에 그대로
/// 넘긴다. 필드를 읽거나 직접 만들 수 없다(실제 내용은 구현 쪽이 들고
/// 있다). 프로세스 안에서만 유효하고(재시작·백그라운드 경과·새 확인·
/// 계정/DB 개정 변경에 무효), 검증을 통과한 진입 1회는 이후 단계의 성공·
/// 실패와 무관하게 소모한다. 검증 실패·claim 전 읽기 실패는 소모하지 않는다.
abstract class ImportOwnerTicket {
  const ImportOwnerTicket();
}

/// 티켓 거절 사유. 진입은 모두 같은 사용자 문구로 바꾸고, 시험은 이 코드로
/// 무엇이 막혔는지 단언한다(번호·토큰·키 원문을 담지 않는다).
enum ImportTicketFailure {
  /// 슬롯에 티켓이 없음(확인 없음·이미 소모·재시작 후).
  noTicket,

  /// 슬롯과 다른 nonce(옛 티켓·위조).
  staleTicket,

  /// 목적이 다름.
  purposeMismatch,

  /// 번호가 다름(현재 번호·파일 주인과 묶음 대조).
  memberMismatch,

  /// 개정 변경(계정·DB 교체).
  generationMismatch,

  /// 5분 수명 경과.
  expired,

  /// 원본 경로·스테이징 다이제스트 불일치.
  sourceMismatch,
}

/// 티켓 검증·소모 실패. 진입이 사용자 문구로 바꾼다.
final class ImportTicketRejected implements Exception {
  const ImportTicketRejected(this.code);

  final ImportTicketFailure code;

  @override
  String toString() => 'ImportTicketRejected($code)';
}

/// 두 주인 표식이 같은 계정인지 비교한다.
///
/// 빈 값·null은 같은 계정으로 보지 않는다. 지도 연동 때
/// "206 로그인 번호 == 폰 DB 주인 == 직접 확인 번호" 검사의 한 칸으로 쓴다.
bool sameLocalOwner(String? a, String? b) {
  if (a == null || a.isEmpty || b == null || b.isEmpty) return false;
  return a == b;
}

/// 시험용 가짜 구현. 206·카카오 SDK를 쓰지 않는다.
final class FakeLocalOwnerIdentity implements LocalOwnerIdentity {
  FakeLocalOwnerIdentity({String? memberId, LocalOwnerResult? next})
    : _memberId = memberId,
      _next = next;

  String? _memberId;
  LocalOwnerResult? _next;

  /// 다음 [verify]가 돌려줄 결과를 미리 정한다.
  // ignore: use_setters_to_change_properties
  void answer(LocalOwnerResult result) {
    _next = result;
  }

  /// 확인된 번호를 미리 정한다.
  // ignore: use_setters_to_change_properties
  void setMemberId(String? memberId) {
    _memberId = memberId;
  }

  @override
  Future<LocalOwnerResult> verify({
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  }) async {
    final next = _next;
    if (next != null) return next;
    final id = _memberId;
    if (id == null || id.isEmpty) {
      return const LocalOwnerFailure(LocalOwnerFailureKind.unknown);
    }
    return LocalOwnerVerified(id);
  }

  @override
  Future<bool> accept(
    LocalOwnerVerified result, {
    required Future<bool> Function() current,
    Future<bool> Function()? recordOwner,
  }) async {
    if (!await current()) return false;
    final previous = _memberId;
    _memberId = result.memberId;
    if (recordOwner != null && !await recordOwner()) {
      _memberId = previous;
      return false;
    }
    return true;
  }

  @override
  Future<String?> currentKakaoId() async {
    final id = _memberId;
    return (id == null || id.isEmpty) ? null : id;
  }

  @override
  Future<ImportOwnerTicket?> verifyForImport({
    required ImportPurpose purpose,
    required String sourcePath,
    required LocalOwnerInteraction interaction,
    required bool Function() current,
    Future<Object?> Function()? databaseScope,
  }) async {
    // 가짜 티켓은 만들지 않는다. 가져오기·복원 시험은 실제
    // `DirectKakaoOwner`(가짜 backend)와 실제 issuer로 돌린다.
    throw UnsupportedError(
      'fake tickets are not issued; use a real DirectKakaoOwner',
    );
  }
}
