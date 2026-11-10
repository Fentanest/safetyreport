import 'server_error_message.dart';

/// 전송 재시도를 모두 실패했다. 사용자 안내와 진단용 원인을 분리한다.
class NetworkRequestException implements Exception, UserFacingError {
  const NetworkRequestException(this.message, {required this.cause});

  final String message;
  @override
  String get userMessage => message;
  @override
  int? get httpStatus => null;
  final Object? cause;

  @override
  String toString() => message;
}
