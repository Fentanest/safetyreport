import 'server_error_message.dart';

/// Structured official API failure; contains neither report ID nor response body.
enum OfficialApiOperation { list, detail }

class OfficialApiException implements Exception, UserFacingError {
  const OfficialApiException({
    required this.operation,
    required this.httpStatus,
    this.appCode,
    this.reportUnavailable = false,
  });

  final OfficialApiOperation operation;
  @override
  final int httpStatus;
  @override
  String get userMessage => operation == OfficialApiOperation.list
      ? '신고 목록을 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.'
      : '신고 상세를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.';
  final String? appCode;

  /// A route-level HTTP 404 alone cannot establish report unavailability.
  final bool reportUnavailable;

  /// 403은 한 신고의 접근 거부일 수도 있어 순회 중에는 연속 상한으로 판단한다.
  bool get requiresImmediateLogin => const [401, 419].contains(httpStatus);
  bool get requiresLogin => const [401, 403, 419].contains(httpStatus);
  String? get transientReason => httpStatus == 429
      ? 'rate_limited'
      : httpStatus >= 500 && httpStatus <= 599
      ? 'server_5xx'
      : null;

  @override
  String toString() =>
      'OfficialApiException(${operation.name}, $httpStatus${appCode == null ? '' : ', $appCode'})';
}

/// Old adapter compatibility: read only the HTTP status position, never an ID.
int? legacyOfficialHttpStatus(Object error) {
  final match = RegExp(
    r'^(?:Exception: )?(?:상세 조회 실패 \([^,()]+, (\d{3})\)|목록 조회 실패 \((\d{3})\)|HTTP (\d{3})(?:\s|$))',
  ).firstMatch(error.toString());
  if (match == null) return null;
  return int.parse(match.group(1) ?? match.group(2) ?? match.group(3)!);
}

/// 앱이 공식 상세 응답을 해석하지 못했다(응답 해석 단계의 형식·형 변환 오류). 같은 응답이면
/// 다시 받아도 같다. 신고 ID·응답 본문을 담지 않고 원인 형식 이름만 담는다.
/// 사용자용 오류가 아니다 — 화면 글은 호출자가 정한다(동기화 로그는 D316 문구).
class OfficialResponseUnreadable implements Exception {
  const OfficialResponseUnreadable(this.causeType);
  final String causeType;
  @override
  String toString() => 'OfficialResponseUnreadable($causeType)';
}
