import 'app_platform_capabilities.dart';
import 'official_ios_transport.dart';
import 'safepeople_client_identity.dart';
import 'server_error_message.dart';

/// 아이폰의 공식 연결 실패(전송 오류 T, 지원 대기 P)를 한 곳에서 가려낸다.
///
/// 중간 서비스의 넓은 catch는 다른 분기보다 먼저 이것을 그대로 다시 던지고(재시도·null·
/// 다음 항목 진행·일반 오류로 바꾸기 금지), 사용자에게 보이는 마지막 경계만 안내 문구로 바꾼다.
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
