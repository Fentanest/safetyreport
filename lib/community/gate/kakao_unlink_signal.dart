/// D290 신호 함수 `community-kakao-unlink-check` 의 요청·응답 모양. 이 함수의 계약은
/// 이 파일에만 둔다(`.team/reports/UNLINK-SIGNAL-DESIGN.md` 2절). 전송은
/// `CommunityAccountClient.kakaoUnlinkCheck` 가 공통 전송 경로로 한다.
///
/// 서버가 "끊겼다"고 확실히 답한 것은 200 `{"protocol":1,"unlinked":true}` 하나뿐이다.
/// 그 밖의 어떤 응답·오류도 끊김으로 읽지 않는다.
library;

import 'dart:convert';

enum KakaoUnlinkAnswer {
  /// 200 `unlinked:true` — 카카오 연결이 끊겨 계정이 지워졌다(지우는 중 포함).
  unlinked,

  /// 200 `unlinked:false` — 지금은 표식이 없다. 나중에 달라질 수 있다.
  notUnlinked,

  /// 401 이고 본문 코드가 `auth_required` — 이 증명으로는 물을 수 없다.
  cannotAsk,

  /// 400 — 앱이 요청을 잘못 만들었다. 같은 요청을 되풀이하지 않는다.
  badRequest,

  /// 답 없음: 코드 없는 401·404·429·5xx·네트워크·시간 초과·읽을 수 없는 본문.
  noAnswer,
}

/// 신호 함수의 답과, 서버가 기다리라고 한 시간(429·503 의 `Retry-After`, 초).
class KakaoUnlinkReply {
  const KakaoUnlinkReply(this.answer, {this.retryAfterSeconds});
  final KakaoUnlinkAnswer answer;
  final double? retryAfterSeconds;
}

/// 묻지 못했다 — 서버의 답도 네트워크 장애도 아닌, 앱 안쪽의 실패다.
/// "답 없음"으로 바꾸지 않는다(끝없는 다시 묻기로 보이면 결함이 숨는다).
/// 그래도 끊김의 근거는 아니므로 공유를 끄거나 칸을 지우는 데 쓰지 않는다.
class KakaoUnlinkCheckFault implements Exception {
  const KakaoUnlinkCheckFault(this.kind, {this.detail});

  /// `egressRefused`: 공통 전송 경로가 보내기 전에 거절했다.
  /// `internalError`: 그 밖의 앱 내부 오류(인자·경로 등록·예상 못 한 예외).
  final String kind;

  /// 전송 경로의 거절 코드나 오류 종류 이름. 토큰·비밀·사용자 id 는 넣지 않는다.
  final String? detail;
  @override
  String toString() => 'KakaoUnlinkCheckFault($kind, $detail)';
}

abstract final class KakaoUnlinkSignal {
  static const route = 'community-kakao-unlink-check';

  /// (가) 토큰 증명의 본문. 토큰은 Authorization 헤더로 간다(만료됐어도 된다).
  static const tokenBody = <String, Object?>{'protocol': 1};

  /// (ㄷ) 토큰을 이미 지운 폰: 저장 세션의 사용자 id 와 쓰기 연결 비밀.
  /// 비밀은 연결을 등록할 때 보낸 문자열 그대로다. 다른 키를 넣지 않는다(서버가 400).
  static Map<String, Object?> connectionBody({
    required String userId,
    required String connectionSecret,
  }) => {
    'protocol': 1,
    'user_id': userId,
    'connection_secret': connectionSecret,
  };

  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static final _secret = RegExp(r'^[A-Za-z0-9_-]{43}$');

  /// (ㄷ) 증명으로 보낼 수 있는 모양인가(서버 2-1절과 같은 모양: 사용자 id 는 UUID,
  /// 비밀은 base64url 43자). 앱이 만든 값은 늘 이 모양이다. 아니면 저장 값이 손상된
  /// 것이고 서버는 401 `auth_required` 로 답할 뿐이므로 보내지 않는다.
  static bool connectionProofSendable({
    required String userId,
    required String connectionSecret,
  }) => _uuid.hasMatch(userId) && _secret.hasMatch(connectionSecret);

  /// 서버가 이 함수에 대해 기다리라고 한 시간이 있는 응답인가: 429·503 이고, 앱의 공통
  /// 전송 경로가 서버 대기 중이라 보내지 않고 만들어 준 거절(`cloud_cooldown`)이 아니다.
  /// (그 거절은 서버 전체 대기가 이미 맡고 있다. 이 함수의 대기로 또 적지 않는다.)
  static bool carriesOwnWait(int status, String body) {
    if (status != 429 && status != 503) return false;
    try {
      final json = jsonDecode(body);
      final error = json is Map ? json['error'] : null;
      return !(error is Map && error['code'] == 'cloud_cooldown');
    } catch (_) {
      return true;
    }
  }

  /// 응답 분류. 모양이 조금이라도 다르면 답으로 치지 않는다.
  static KakaoUnlinkAnswer classify(int status, String body) {
    Object? json;
    try {
      json = jsonDecode(body);
    } catch (_) {
      json = null;
    }
    if (status == 200) {
      if (json is Map && json['protocol'] == 1) {
        if (json['unlinked'] == true) return KakaoUnlinkAnswer.unlinked;
        if (json['unlinked'] == false) return KakaoUnlinkAnswer.notUnlinked;
      }
      return KakaoUnlinkAnswer.noAnswer;
    }
    if (status == 400) return KakaoUnlinkAnswer.badRequest;
    if (status == 401) {
      final error = json is Map ? json['error'] : null;
      return error is Map && error['code'] == 'auth_required'
          ? KakaoUnlinkAnswer.cannotAsk
          : KakaoUnlinkAnswer.noAnswer;
    }
    return KakaoUnlinkAnswer.noAnswer;
  }
}
