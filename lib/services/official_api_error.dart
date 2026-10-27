/// Structured official API failure; contains neither report ID nor response body.
enum OfficialApiOperation { list, detail }

class OfficialApiException implements Exception {
  const OfficialApiException({
    required this.operation,
    required this.httpStatus,
    this.appCode,
    this.reportUnavailable = false,
  });

  final OfficialApiOperation operation;
  final int httpStatus;
  final String? appCode;

  /// A route-level HTTP 404 alone cannot establish report unavailability.
  final bool reportUnavailable;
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
