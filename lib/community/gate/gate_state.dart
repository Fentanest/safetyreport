import 'dart:convert';

import 'package:crypto/crypto.dart';

/// 서버(206)를 물어도 되는지의 판정. `no`(연동 안 함)와 `unknown`(확인 못 함,
/// 다음 확인에 맡김)을 구별한다(P2-5). unknown을 no로 합치지 않는다.
enum MayQueryResult { yes, no, unknown }

/// 필수 진입 게이트 판정 순수 함수 (`contracts/community-ingest/gate.md`).
///
/// 순서를 바꾸지 않는다. 먼저 걸린 것이 결과다.
/// 로컬 prefs·SQLite 의 "완료" 값은 이 판정을 건너뛰지 않는다.
class GateState {
  final String state;
  final bool canEnter;
  final List<String> reasons;
  final double? verifiedAgeSeconds;

  /// 저장된 접근 거절에서 온 상태면 그 원문(출처 접두사 포함). 게이트 캐시를 다시 쓸 때
  /// 화면 이름 대신 이 원문을 남겨, 다른 엔진이 읽는 거절 기록이 화면 이름으로 바뀌어
  /// 사라지지 않게 한다. 화면 길이나 접근 허용을 정하지 않는다.
  final String? accessRejectionSource;

  const GateState({
    required this.state,
    required this.canEnter,
    this.reasons = const [],
    this.verifiedAgeSeconds,
    this.accessRejectionSource,
  });

  @override
  String toString() => 'GateState($state, canEnter=$canEnter)';
}

// 필수 동의 정책(버전·동의문 해시·본문)은 앱에 넣어 두지 않는다 — 중앙 status.policy 와 `policy` 액션이 정본이다
// (2026-09-27, contracts/community-ingest/account-api.md). 동의문이 바뀌어도 앱을 새로 배포할 필요가 없다.

/// 게이트 캐시 유효 기간 (화면 이동용 10분).
const Duration communityGateCacheTtl = Duration(seconds: 600);

/// 새 작업(크롤 시작·업로드·초기화·설정 저장·자정 실행) 전 검증 상한 60초.
const Duration communityGateFreshMaxAge = Duration(seconds: 60);

/// 공식 로그인 ID → `dataset_key` (`account-api.md`: 클라이언트 주장값).
String datasetKeyForOfficialId(String officialId) {
  final normalized = officialId.trim().toLowerCase();
  return sha256
      .convert(utf8.encode('safetyreport-dataset|v1|$normalized'))
      .toString();
}

final _accountFingerprint = RegExp(r'^[0-9a-f]{32}$');

/// 계정 지문(`sha256("sr-community-account|v1|" + user_id)` 앞 32 hex)으로 읽을 수 있는 값인가.
bool isAccountFingerprint(Object? value) =>
    value is String && _accountFingerprint.hasMatch(value);

/// Client 모드: 폰 계정 fingerprint 와 서버 연결 계정 fingerprint 가 **다르다고 확인되는가**(CLIENT-RULES 7절).
/// 둘 다 32자리 16진이고 다를 때만 true — 빈 값·형식 틀림·모름은 false(새로 잠그지 않는다, 먹통 방지).
bool serverAccountMismatch(
  String? phoneFingerprint,
  String? serverFingerprint,
) {
  if (!isAccountFingerprint(phoneFingerprint) ||
      !isAccountFingerprint(serverFingerprint)) {
    return false;
  }
  return phoneFingerprint != serverFingerprint;
}

/// Client 계정 일치 판정(7절 표). [serverGate] 는 PC `GET /api/v1/community/gate` 의 `data`(정상 응답일 때만,
/// 닿지 못함·시간 초과·5xx·형식 이상·온보딩 거절·503 미설정이면 null).
/// 반환: 'lock'(다른 계정 확인) | 'unlock'(같은 계정 확인 또는 서버 계정 정보가 사라짐) | 'keep'(판단 근거 없음 — 지금 상태 유지).
String clientAccountVerdict(
  Map<String, Object?>? serverGate,
  String? phoneFingerprint,
) {
  if (serverGate == null || !serverGate.containsKey('account')) return 'keep';
  final account = serverGate['account'];
  if (account == null) return 'unlock';
  if (account is! Map) return 'keep';
  final server = account['fingerprint'];
  if (server is! String) return 'keep';
  if (serverAccountMismatch(phoneFingerprint, server)) return 'lock';
  if (isAccountFingerprint(phoneFingerprint) &&
      isAccountFingerprint(server) &&
      phoneFingerprint == server) {
    return 'unlock';
  }
  return 'keep';
}

/// 현재 정책의 동의가 유효한가. 게이트와 화면은 같은 판정을 사용한다.
/// 상태·필수 버전·필수 해시·동의한 버전/해시를 모두 확인한다.
bool hasCurrentConsent(Map<String, Object?> status) {
  final consent = status['consent'];
  final consentState = consent is Map ? consent['state'] : null;
  final consentPolicy = consent is Map ? consent['policy_version'] : null;
  final consentHash = consent is Map ? consent['consent_text_sha256'] : null;
  final policy = status['policy'];
  final requiredVersion = policy is Map ? policy['required_version'] : null;
  final requiredHash = policy is Map ? policy['consent_text_sha256'] : null;
  return consentState == 'active' &&
      requiredVersion is String &&
      requiredVersion.isNotEmpty &&
      requiredHash is String &&
      requiredHash.isNotEmpty &&
      consentPolicy == requiredVersion &&
      consentHash == requiredHash;
}

GateState evaluateGate({
  required String config,
  required String session,
  Map<String, Object?>? status,
  double? ageSeconds,
  bool invalidated = false,
  double ttlSeconds = 600,
}) {
  // 1. config ≠ ok → config_invalid (fail-closed).
  if (config != 'ok') {
    return const GateState(state: 'config_invalid', canEnter: false);
  }
  // 2. 세션.
  if (session == 'none') {
    return const GateState(state: 'kakao_required', canEnter: false);
  }
  if (session == 'reauth_required') {
    return const GateState(state: 'kakao_reauth_required', canEnter: false);
  }
  if (session == 'unreadable') {
    return const GateState(state: 'session_unreadable', canEnter: false);
  }
  // 3. status 없음·무효화·만료 → verification_required.
  if (status == null ||
      invalidated ||
      ageSeconds == null ||
      ageSeconds > ttlSeconds) {
    return const GateState(state: 'verification_required', canEnter: false);
  }
  final gate = status['gate'];
  final kakao = gate is Map ? gate['kakao'] : null;
  // 4. status.gate.kakao = false → kakao_required.
  if (kakao != true) {
    return const GateState(state: 'kakao_required', canEnter: false);
  }
  // 5. contributor 가 active·none 이 아니면 suspended.
  final contributor = status['contributor'];
  final contributorStatus = contributor is Map ? contributor['status'] : null;
  if (contributorStatus != 'active' && contributorStatus != 'none') {
    return const GateState(state: 'suspended', canEnter: false);
  }
  // 6. 동의: state ≠ active 또는 grant 의 (버전, 동의문 해시) ≠ 중앙의 지금 정책 → consent_required.
  //    앱에 박힌 기준과 비교하지 않는다(PC services/community_gate.py decide 와 같은 규칙).
  if (!hasCurrentConsent(status)) {
    return const GateState(state: 'consent_required', canEnter: false);
  }
  if (contributorStatus != 'active') {
    return const GateState(state: 'verification_required', canEnter: false);
  }
  // 7. 통과.
  return GateState(state: 'ok', canEnter: true, verifiedAgeSeconds: ageSeconds);
}

/// 저장된 접근 거절(`access_explicit_denial_v1` 또는 게이트 캐시의 거절 기록)을 게이트
/// 상태로 바꾸는 **유일한** 경계.
///
/// 거절 기록은 어디서 왔는지 출처 접두사(`gate:`·`writer:`·`status:`·`invalidated:`)를 가질
/// 수 있고, 같은 뜻의 다른 코드(예: `contributor_suspended`)일 수 있다. 저장하는 쪽과 다른
/// 엔진은 이 원문을 그대로 쓰고(`explicitAccessDenial`이 접두사를 떼고 판정한다), 화면·공유
/// 판정은 정확한 게이트 상태 이름을 비교한다(main.dart 계정 복구 화면, sharing_assembly.dart).
/// 그래서 원문은 바꾸지 않고 여기서만 이름으로 바꾼다. 모르는 코드는 닫힌 채
/// `verification_required`와 고정 사유를 단다.
GateState gateStateForAccessRejection(String? stored) {
  var code = stored ?? '';
  const prefixes = ['gate:', 'writer:', 'status:', 'invalidated:'];
  for (var depth = 0; depth < 4; depth++) {
    final hit = prefixes.where(code.startsWith).toList();
    if (hit.isEmpty) break;
    code = code.substring(hit.first.length);
  }
  final state = switch (code) {
    'logout' ||
    'kakao_required' ||
    'login_required' ||
    'kakao_missing' => 'kakao_required',
    'kakao_reauth_required' ||
    'auth_required' ||
    'reauth_required' => 'kakao_reauth_required',
    // 고치기 전 규칙 그대로: 동의·철회 계열은 동의 화면(철회 대기 자체는 호출자가 먼저 본다).
    'consent_required' ||
    'consent_revoked' ||
    'consent_outdated' ||
    'revoke_pending' => 'consent_required',
    'suspended' || 'contributor_suspended' => 'suspended',
    'update_required' || 'client_upgrade_required' => 'update_required',
    'needs_foreground' => 'verification_required',
    'db_owner_mismatch' ||
    'official_account_mismatch' ||
    'official_account_taken' ||
    'official_account_change_required' ||
    'writer_superseded' ||
    'connection_superseded' ||
    'connection_suspended' ||
    'ownership_blocked' ||
    'ownership_excluded' => code,
    _ => null,
  };
  return GateState(
    state: state ?? 'verification_required',
    canEnter: false,
    accessRejectionSource: stored,
    reasons: state == null ? const ['access_rejection_unrecognized'] : const [],
  );
}
