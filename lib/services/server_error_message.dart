import 'dart:convert';

/// 서버 오류 문장은 화면에 전달하지 않는다. 분류에는 원래 코드를 사용한다.
const kakaoSignInRequiredMessage = '카카오 로그인이 필요해요. 다시 로그인해 주세요.';
const appUpdateRequiredMessage = '앱을 최신 버전으로 업데이트해 주세요.';
const serverRequestFailedMessage = '요청을 처리하지 못했어요. 잠시 뒤 다시 시도해 주세요.';

/// 알려진 코드는 서버 문구보다 앱의 안내를 우선한다.
/// HTTP 상태만으로 로그인 오류라고 판단하지 않는다.
String serverErrorMessage(
  String? code, {
  String fallback = serverRequestFailedMessage,
}) => switch (code) {
  'auth_required' ||
  'kakao_required' ||
  'kakao_reauth_required' ||
  'session_unreadable' => kakaoSignInRequiredMessage,
  'session_revoked' => '카카오 로그인이 만료됐어요. 다시 로그인해 주세요.',
  'consent_required' ||
  'consent_missing' ||
  'consent_grant_unknown' => '신고내용 공유에 동의해 주세요.',
  'consent_revoked' => '신고내용 공유 동의가 철회됐어요. 다시 동의해 주세요.',
  'consent_outdated' ||
  'policy_mismatch' => '동의 내용이 바뀌었어요. 새 내용을 확인하고 다시 동의해 주세요.',
  'stale_grant' => '동의 상태가 바뀌었어요. 최신 상태를 다시 확인해 주세요.',
  'writer_superseded' ||
  'connection_superseded' => '다른 휴대폰에서 공유를 시작했어요. 이 휴대폰에서 다시 연결해 주세요.',
  'writer_conflict' => '다른 휴대폰이 이 신고자 이름으로 공유하고 있어요.',
  'connection_unknown' ||
  'connection_revoked' ||
  'connection_session_mismatch' ||
  'connection_mode_mismatch' => '계정 연결을 다시 확인해 주세요.',
  'connection_suspended' ||
  'contributor_suspended' ||
  'suspended' => '이 계정은 지금 공유할 수 없어요. 운영자에게 문의해 주세요.',
  // 게이트 상태(공유 다시 시작 안내가 막힌 이유로 보인다).
  // 첫 확인 전·상태가 오래됨처럼 다시 누르면 풀리는 경우와, 로컬 DB를 못 엶·자료 주인 미확인·
  // 서버의 신고자 상태처럼 계속되는 경우가 모두 이 상태라 둘 다 사실인 말로 쓴다.
  'verification_required' =>
    "공유 상태를 아직 확인하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
  'revoke_pending' => '공유 동의를 철회하는 중이에요. 철회가 끝나면 다시 동의할 수 있어요.',
  'sharing_unselected' => '공유를 켜지 않았어요. 공유 설정에서 공유를 켜 주세요.',
  'reconnect_preparation_failed' =>
    '이 휴대폰으로 공유를 옮길 준비를 하지 못했어요. 잠시 뒤 다시 눌러 주세요.',
  'rate_limited' => '요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.',
  'busy' ||
  'service_unavailable' ||
  'server_error' => '지금은 서버에 연결하기 어려워요. 잠시 뒤 다시 시도해 주세요.',
  'maintenance' => '서버 점검으로 공유를 잠시 쉬고 있어요. 점검이 끝나면 다시 시작해요.',
  'schema_invalid' ||
  'invalid_request' ||
  'method_not_allowed' ||
  'unsupported_media_type' ||
  'event_type_mismatch' ||
  'raw_invalid' ||
  'raw_reporter_keys_present' ||
  'supplement_invalid' => '보낼 내용을 확인하지 못했어요. 앱을 최신 버전으로 업데이트하고 다시 시도해 주세요.',
  'payload_hash_mismatch' ||
  'raw_hash_mismatch' ||
  'supplement_hash_mismatch' ||
  'client_observation_hash_mismatch' => '보낼 내용이 맞는지 확인하지 못했어요. 다시 시도해 주세요.',
  'payload_too_large' => '보낼 내용이 너무 커요. 앱을 업데이트하고 다시 시도해 주세요.',
  'update_required' ||
  'client_upgrade_required' ||
  'CLIENT_UPGRADE_REQUIRED' ||
  'SERVER_UPGRADE_REQUIRED' ||
  'CLIENT_PROTOCOL_UNSUPPORTED' => appUpdateRequiredMessage,
  'official_account_mismatch' =>
    '연결된 안전신문고 계정과 달라요. 연결해 둔 계정으로 로그인하거나 계정 변경을 마쳐 주세요.',
  'official_account_taken' =>
    '이 안전신문고 계정은 이미 다른 카카오 계정에 연결돼 있어요. 운영자에게 문의해 주세요.',
  'server_login_required' => '연결 화면에서 계정 연결을 마쳐 주세요.',
  'not_found' => '요청한 정보를 찾을 수 없어요.',
  _ => fallback,
};

/// 코드가 없는 서버·외부 오류 문장 전용. 앱 로그·저장 결과·운영 안내에
/// 적용하지 않는다. 이 함수는 입력 문자열의 출처를 판별하지 않는다.
String koreanServerText(Object? value, {required String fallback}) {
  if (value is! String || value.trim().isEmpty) return fallback;
  // 신고번호는 사용자 자료 식별값이므로 영문 오류 문장과 구분한다.
  final prose = value
      // 태그 모양은 평문으로 표시한다. 본문의 영어 오류는 계속 검사한다.
      .replaceAll(RegExp(r'</?[A-Za-z][A-Za-z0-9]*\s*/?>'), '')
      // 기존 작업 로그의 오류 코드와 파서 식별값은 문장이 아니다.
      .replaceAll(RegExp(r'\([A-Za-z][A-Za-z0-9_.:-]*\)'), '')
      .replaceAll(RegExp(r'\bmobile-parser-[0-9]+\b'), '')
      .replaceAll(RegExp(r'\b[A-Z]{2,10}-[0-9-]+\b'), '')
      .replaceAll(
        RegExp(r'\b(?:DB|API|HTTP|URL|RSA|Google|Play|Android)\b'),
        '',
      );
  if (!RegExp(r'[가-힣]').hasMatch(value) ||
      RegExp(r'[A-Za-z]').hasMatch(prose)) {
    return fallback;
  }
  return value;
}

/// 이전 서버의 서로 다른 오류 응답 형식을 화면 안내 하나로 읽는다.
String serverResponseMessage(Object? body, {required String fallback}) {
  if (body is String) {
    try {
      return serverResponseMessage(jsonDecode(body), fallback: fallback);
    } catch (_) {
      return koreanServerText(body, fallback: fallback);
    }
  }
  if (body is! Map) return koreanServerText(body, fallback: fallback);
  final error = body['error'];
  final detail = body['detail'];
  final code =
      body['code'] ??
      (error is Map ? error['code'] : null) ??
      (detail is Map ? detail['code'] : null);
  final text =
      (error is Map ? error['message'] : null) ??
      body['message'] ??
      (detail is Map ? detail['message'] : detail);
  return serverErrorMessage(
    code is String ? code : null,
    fallback: koreanServerText(text, fallback: fallback),
  );
}

/// 공식 로그인 거절 사유는 한글이 있으면 약어·계정 상태 안내까지 그대로 보인다.
String officialLoginRejectionMessage(String reason) =>
    RegExp(r'[가-힣]').hasMatch(reason)
    ? reason
    : '아이디 또는 비밀번호를 확인해 주세요. 계속 로그인할 수 없으면 안전신문고에서 계정 상태를 확인해 주세요.';

/// 표시용 상태만 운반한다. 분류·재시도 판단은 원래 예외 종류가 맡는다.
abstract interface class UserFacingError {
  String get userMessage;
  int? get httpStatus;
}

/// 실제 응답이 있을 때만 HTTP 상태를 뒤에 붙인다. 중지·연결 실패에는 추정하지 않는다.
String httpStatusMessage(
  String message,
  int? status, {
  Iterable<int> statuses = const [],
}) {
  final codes = <int>{
    ?status,
    ...statuses,
  }.where((s) => s >= 100 && s <= 599).toList()..sort();
  if (codes.isEmpty) return message;
  final previous = RegExp(r' \((\d{3}(?:·\d{3})*)\)$').firstMatch(message);
  if (previous != null) {
    codes.addAll(previous.group(1)!.split('·').map(int.parse));
    message = message.substring(0, previous.start);
  }
  final merged = codes.where((s) => s >= 100 && s <= 599).toSet().toList()
    ..sort();
  return '$message (${merged.join('·')})';
}

String userErrorMessage(Object error, {required String fallback}) {
  if (error is UserFacingError) {
    return httpStatusMessage(error.userMessage, error.httpStatus);
  }
  final text = error is FormatException
      ? error.message
      : error.toString().replaceFirst('Exception: ', '');
  return koreanServerText(text, fallback: fallback);
}

int? errorHttpStatus(Object error) =>
    error is UserFacingError ? error.httpStatus : null;
