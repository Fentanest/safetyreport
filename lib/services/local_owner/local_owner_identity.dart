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

  /// 그 밖의 원인(원인 문자열은 [LocalOwnerResult.message]에만 둔다).
  unknown,
}

/// 직접 카카오 주인 확인의 결과.
///
/// - [LocalOwnerVerified]: 확인됨. [memberId]는 숫자 문자열(카카오 앱별 회원번호).
/// - [LocalOwnerCancelled]: 사용자가 로그인을 취소함. 재시도는 FLOW가 정한다.
/// - [LocalOwnerFailure]: 실패. 종류는 [kind]로만 구분한다.
sealed class LocalOwnerResult {
  const LocalOwnerResult();
}

/// 확인됨. [memberId]는 카카오 앱별 회원번호의 숫자 문자열이다.
final class LocalOwnerVerified extends LocalOwnerResult {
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
  /// 카카오 로그인을 수행하고 주인 번호 확인을 시도한다.
  Future<LocalOwnerResult> verify();

  /// 마지막으로 확인한 주인 번호. 확인할 수 없으면 null(→ 거절)이다.
  Future<String?> currentKakaoId();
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
  Future<LocalOwnerResult> verify() async {
    final next = _next;
    if (next != null) {
      if (next is LocalOwnerVerified) _memberId = next.memberId;
      return next;
    }
    final id = _memberId;
    if (id == null || id.isEmpty) {
      return const LocalOwnerFailure(LocalOwnerFailureKind.unknown);
    }
    return LocalOwnerVerified(id);
  }

  @override
  Future<String?> currentKakaoId() async {
    final id = _memberId;
    return (id == null || id.isEmpty) ? null : id;
  }
}
