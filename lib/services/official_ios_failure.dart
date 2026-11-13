import 'package:flutter/foundation.dart';
import 'app_platform_capabilities.dart';
import 'official_ios_transport.dart';
import 'safepeople_client_identity.dart';
import 'server_error_message.dart';

/// 아이폰의 공식 연결 실패(전송 오류 T, 지원 대기 P)를 한 곳에서 가려낸다.
///
/// 중간 서비스는 이것을 전파하고 반복 작업의 owner가 실행 중단/항목 실패를 구별한다.
/// 실행 중단을 재시도·null·다음 항목 진행·일반 오류로 바꾸지 않는다.
/// 사용자에게 보이는 마지막 경계만 안내 문구로 바꾼다.
/// 모든 판정은 아이폰 조건 안에서만 참이라 Android 동작에는 영향이 없다.
bool isOfficialIosFailure(Object error) =>
    isIosApp &&
    (error is OfficialIosTransportException ||
        error is OfficialIosIdentityPending);

/// 마지막 경계에서 쓰는 안내. 아이폰의 공식 연결 실패는 정해진 `userMessage`를 그대로 쓰고
/// (URL·토큰·원문 없음), 나머지는 [userErrorMessage]의 기존 규칙을 따른다.
String officialFailureMessage(Object error, {required String fallback}) =>
    isOfficialIosFailure(error)
    ? (error as UserFacingError).userMessage
    : userErrorMessage(error, fallback: fallback);

/// 승인된 항목 한정 실패만 계속한다.
/// invalid_request는 native의 중복 task ID도, body_limit은 헤더 없는 본문도 포함한다.
/// 코드만으로 요청/자료 한정이라고 확정할 수 없는 두 종류는 보수적으로 실행을 멈춘다. 미지 코드와 지원 대기는 항상 실행을 멈춘다.
enum OfficialIosFailureScope { run, item }

const officialIosFailureScopes = <String, OfficialIosFailureScope>{
  'cancelled': OfficialIosFailureScope.run,
  'interrupted': OfficialIosFailureScope.run,
  'engine_unavailable': OfficialIosFailureScope.run,
  'timeout': OfficialIosFailureScope.run,
  'network': OfficialIosFailureScope.run,
  'tls': OfficialIosFailureScope.run,
  'locked': OfficialIosFailureScope.run,
  'identity_storage': OfficialIosFailureScope.run,
  'ipad_pending': OfficialIosFailureScope.run,
  'not_enabled': OfficialIosFailureScope.run,
  'profile_unavailable': OfficialIosFailureScope.run,
  'protocol_error': OfficialIosFailureScope.run,
  'unclassified': OfficialIosFailureScope.run,
  'unsupported_host': OfficialIosFailureScope.item,
  'invalid_request': OfficialIosFailureScope.run,
  'body_limit': OfficialIosFailureScope.run,
  'buffer_limit': OfficialIosFailureScope.item,
};

OfficialIosFailureScope? officialIosFailureScope(Object error) {
  if (!isOfficialIosFailure(error)) return null;
  if (error is OfficialIosTransportException) {
    return officialIosFailureScopes[error.code] ?? OfficialIosFailureScope.run;
  }
  return OfficialIosFailureScope.run;
}

bool stopsOfficialIosRun(Object error) =>
    officialIosFailureScope(error) == OfficialIosFailureScope.run;
bool isOfficialIosItemFailure(Object error) =>
    officialIosFailureScope(error) == OfficialIosFailureScope.item;

/// 로컬 상태에 남기는 종류. 원문·주소·인증 값은 포함하지 않는다.
String officialIosFailureKind(Object error) => switch (error) {
  OfficialIosTransportException(:final code) => code,
  OfficialIosIdentityPending() => 'identity_pending',
  _ => throw ArgumentError('not an official iOS failure'),
};

/// 정리 완료는 기다리되, 이미 실패한 작업의 원인은 정리 오류로 바꾸지 않는다.
/// 정리 오류의 별도 owner는 FlutterError 보고 경계다. 성공 뒤 정리 실패는 그대로 올린다.
Future<void> awaitOfficialIosCleanup(
  Future<void> Function() cleanup, {
  Object? primary,
}) async {
  try {
    await cleanup();
  } catch (error, stack) {
    if (!isIosApp || primary == null) rethrow;
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'official_ios_cleanup',
        context: ErrorDescription('while ending an official request'),
      ),
    );
  }
}
