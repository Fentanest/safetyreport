// 공유 상태 서비스의 조립(FLOW). 전송(UPLOAD)·제어(CONTROL) 갈래는 조립된
// 서비스를 읽기만 한다.
//
// - 서버 확인(`serverCheck`): 기존 gate의 새 판정(`requireFresh`). 정본은 서버다.
// - 과거 동의 증거(`priorConsentEvidence`): 이 폰의 ConsentHistory에 남은 실제
//   과거 동의 기록(서버가 알려준 grant·G1). 값을 전부 ok로 바꾸는 migration은
//   하지 않는다.
// 로컬 표시만으로 업로드 권한이 생기지 않는다(서버 허용이 정본).
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../community_store.dart';
import '../consent_history.dart';
import '../gate/gate_state.dart';
import 'sharing_status.dart';

export '../gate/personal_access.dart';
export 'sharing_status.dart';

/// 이 폰에 남은 실제 과거 동의 기록이 있는가(서버를 물어도 되는지의 한 근거).
///
/// - 저장된 206 세션 지문이 있어야 한다(연동한 적 없는 폰은 false).
/// - 그 지문의 이력에 철회·정지가 없고, (a) 현재 DB 주인과 같은 주인으로 확인된
///   G1이 있거나 (b) 서버가 준 동의 grant가 남아 있어야 한다.
/// (b)는 "동의는 했는데 막혔던" 경우를 살린다 — 서버 재확인이 정본이므로
/// 로컬 증거만으로 공유가 시작되지 않는다.
Future<bool> sharingConsentEvidence({
  required CommunityStore? store,
  required Future<String?> Function() dbOwner,
  required Future<String?> Function() sessionFingerprint,
}) async {
  if (store == null) return false;
  final owner = await dbOwner();
  final fingerprint = await sessionFingerprint();
  if (fingerprint == null) return false;
  final history = await ConsentHistory(store).latest(fingerprint);
  if (history == null) return false;
  if (history['local_revoke'] == true || history['suspended'] == true) {
    return false;
  }
  final lastG1 = history['last_g1'];
  if (lastG1 is Map &&
      owner != null &&
      owner.isNotEmpty &&
      lastG1['member'] == owner) {
    return true;
  }
  if (history['consent_state'] == 'active' && history['grant_id'] != null) {
    return true;
  }
  return false;
}

/// `SharingStatusService`를 조립한다. gate의 새 판정을 서버 확인으로 잇는다.
SharingStatusService assembleSharingStatus({
  required Future<GateState> Function() requireFreshSharing,
  CommunityStore? store,
  Future<String?> Function()? dbOwner,
  Future<String?> Function()? sessionFingerprint,
}) {
  return SharingStatusService(
    serverCheck: () async {
      final state = await requireFreshSharing();
      if (state.canEnter) return SharingServerDecision.allowed;
      // 서버가 공유를 거부했음이 분명한 상태만 denied. 일시·확인 중은 unknown.
      return switch (state.state) {
        'consent_required' ||
        'revoke_pending' ||
        'suspended' ||
        'kakao_required' ||
        'kakao_reauth_required' ||
        'server_consent_required' ||
        'official_account_mismatch' ||
        'official_account_taken' ||
        'official_account_change_required' ||
        'db_owner_mismatch' ||
        'client_account_mismatch' ||
        'update_required' => SharingServerDecision.denied,
        _ => SharingServerDecision.unknown,
      };
    },
    priorConsentEvidence: () => sharingConsentEvidence(
      store: store,
      dbOwner: dbOwner ?? LocalDbService.dbOwner,
      sessionFingerprint:
          sessionFingerprint ??
          () => CommunityAuthService.instance.sessionFingerprint(),
    ),
  );
}

/// 조립된 공유 상태(앱 전역). main이 시작 때 한 번 넣는다.
class SharingScope {
  SharingScope._();

  static SharingStatusService? _service;

  static void install(SharingStatusService service) {
    _service = service;
  }

  static SharingStatusService? get service => _service;

  /// 서버를 물어도 되는가(미선택 폰의 206 요청 차단문).
  static Future<bool> mayQueryServer() async =>
      (await _service?.mayQueryServer()) ?? false;

  /// 공유가 실제로 동작해도 되는가(선택 + 서버 허용).
  static Future<bool> isSharingActive() async =>
      (await _service?.check())?.isSharingActive ?? false;

  @visibleForTesting
  static void resetForTest() {
    _service = null;
  }
}
