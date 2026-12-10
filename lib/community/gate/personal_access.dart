// 개인 사용(조회·동기화·알림) 허용 판정. 서버(206)의 동의·연결·세션을 쓰지 않는다.
//
// 개인 사용의 기준은 초기 설정·복원 때 확인한 로컬 주인·공식 계정·DB 범위다.
// 서버 동의·세션·연결·공유 정지는 공유·커뮤니티 지도만 제한한다. 다른 주인 DB·
// 격리·미완료 계정 변경·파일 손상 보호는 그대로 둔다.
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/local_db_service.dart';
import '../../services/local_owner/direct_kakao_owner.dart';
import '../../services/standalone_auth_service.dart';
import '../client_notice.dart';
import '../update_requirement.dart';

enum PersonalAccessStatus {
  /// 개인 조회·동기화·알림을 쓸 수 있다.
  ok,

  /// 필수 버전 잠금 또는 필수 공지. 표준 잠금 화면이 맡는다.
  locked,

  /// 공식 계정 설정·세션이 없다. 공식 로그인부터 한다.
  noOfficialAccount,

  /// 계정 변경이 끝나지 않았다. 기존 보호가 풀릴 때까지 막는다.
  accountChangePending,

  /// DB 주인이 비었다. 직접 주인 확인으로 기록해야 한다.
  ownerEmpty,

  /// 주인을 알 수 없는 자료가 격리됐다. 복원·정리 없이는 합치지 않는다.
  ownerQuarantined,
}

class PersonalAccessResult {
  const PersonalAccessResult(this.status, [this.detail = '']);

  final PersonalAccessStatus status;
  final String detail;

  bool get allowed => status == PersonalAccessStatus.ok;
}

/// 로컬만 읽는다(네트워크 0). 공식 로그인·주인 확인을 마친 설정에서만 ok.
Future<PersonalAccessResult> checkPersonalAccess({
  required Future<String?> Function() officialAccountId,
}) async {
  if (UpdateRequirement.isLocked ||
      ClientNotice.current.value?['level'] == 'required') {
    return const PersonalAccessResult(PersonalAccessStatus.locked);
  }
  final official = await officialAccountId();
  if (official == null || official.trim().isEmpty) {
    return const PersonalAccessResult(
      PersonalAccessStatus.noOfficialAccount,
    );
  }
  try {
    await LocalDbService.requireAccountChangeComplete();
  } catch (_) {
    return const PersonalAccessResult(
      PersonalAccessStatus.accountChangePending,
    );
  }
  // 저장된 공식 세션이 설정 계정과 같은지 본다(읽기만, 갱신·연결 없음).
  // 세션이 없으면 개인 수집·알림을 돌릴 수 없으므로 로그인부터 한다.
  final session = await StandaloneAuthService.storedSession();
  if (session == null || session.username.trim().toLowerCase() != official.trim().toLowerCase()) {
    return const PersonalAccessResult(
      PersonalAccessStatus.noOfficialAccount,
    );
  }
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  if (prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true) {
    return const PersonalAccessResult(
      PersonalAccessStatus.ownerQuarantined,
    );
  }
  final owner = await LocalDbService.dbOwner();
  if (owner == null || owner.isEmpty) {
    return const PersonalAccessResult(PersonalAccessStatus.ownerEmpty);
  }
  final confirmedMember = prefs.getString(DirectKakaoOwner.prefsMemberIdKey);
  if (confirmedMember != null && confirmedMember.isNotEmpty && confirmedMember != owner) {
    return const PersonalAccessResult(PersonalAccessStatus.ownerQuarantined);
  }
  return const PersonalAccessResult(PersonalAccessStatus.ok);
}

/// 개인 접근이 막혔을 때 설정·복구 화면에 보일 안내(쉬운 말).
String personalAccessMessage(PersonalAccessStatus status) {
  switch (status) {
    case PersonalAccessStatus.ok:
      return '';
    case PersonalAccessStatus.locked:
      return '반드시 확인해야 하는 안내가 있어요. 먼저 확인해 주세요.';
    case PersonalAccessStatus.noOfficialAccount:
      return '안전신문고에 다시 로그인해 주세요.';
    case PersonalAccessStatus.accountChangePending:
      return LocalDbService.officialResetMessage;
    case PersonalAccessStatus.ownerEmpty:
      return '카카오 계정을 확인해야 해요. 안전신문고에 로그인하고 카카오 계정을 확인해 주세요.';
    case PersonalAccessStatus.ownerQuarantined:
      return '예전 자료에 연결된 카카오 계정을 확인하지 못해 그대로 두었어요. 아래에서 서버 백업으로 복원하거나, 예전 자료를 비우고 새로 시작하거나, 문의하기로 알려 주세요.';
  }
}
