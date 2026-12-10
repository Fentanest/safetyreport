// D274 "공유 새로 시작" — 덩어리 사이 인터페이스 I0-6(설계 `.team/reports/D274-RESTART-DESIGN-v4.md`
// v4.2 §5.2). R2(판정·확인 기록·시작 단계)가 만들고 F1·F2(화면)가 그린다. 여기에는 값만 있고
// 판정·입출력은 없다. 화면 문구는 D306 승인 글을 화면 쪽이 글자 그대로 쓴다(이 파일에 문구 0).
//
// wire 문자열은 OWNER 채널 응답(I0-4)·확인 기록(I0-1)·닫힌 이유 목록(I0-3)과 같다. 모르는 값은
// [fromWire]가 `null`을 돌려주고, 부르는 쪽이 형식 위반으로 다룬다(조용히 다른 값으로 바꾸지 않는다).

/// 재시작 대상 판정 값(설계 §1.2). 이 다섯만 제안·확인 기록에 쓰인다.
enum SharingRestartVerdict {
  /// control 행 `resetState=InProgress`, 교체 대상 없음 — 돌아갈 경로가 없다.
  resetWithoutWorkflow('reset_without_workflow'),

  /// 보조 손상인데 공유 저장소와 묶인 기록(bound)이 없다.
  unboundDamage('unbound_damage'),

  /// 복구를 마친 뒤 제어 기록이 다시 손상됐다(D303).
  damagedAfterRecovery('damaged_after_recovery'),

  /// 제어 행이 실제로 틀렸거나 main 없이 짝 파일만 있다(D305). I/O 실패·읽는 중 바뀜은 아니다.
  controlRowUnreadable('control_row_unreadable'),

  /// 복구 계획이 독립 기록 확인에서 원천 **내용** 사실로 멈췄다(v4.2, 결정 6).
  /// 두 cold start에서 같은 [SharingRestartSourceReason]일 때만 옮긴다.
  sourceMismatchDuringRecovery('source_mismatch_during_recovery');

  const SharingRestartVerdict(this.wire);
  final String wire;

  static SharingRestartVerdict? fromWire(Object? wire) {
    for (final v in values) {
      if (v.wire == wire) return v;
    }
    return null;
  }
}

/// [SharingRestartVerdict.sourceMismatchDuringRecovery]의 원천 사실(I0-3 `sourceReason`, 설계 v4.3 F-4).
/// 모두 파일에서 **다시 계산한** 사실이다. 묶음 이유 문자열(`source_malformed`·native
/// `unsupported_source`)과 I/O가 섞인 이유(`source_unreadable`·`auth_unreadable`)는 여기에 없다.
enum SharingRestartSourceReason {
  /// community DB 파일이 없다(`control_recovery_source.dart:353-354`와 같은 사실).
  sourceCommunityAbsent('source_community_absent'),

  /// community meta `db_incarnation` 행이 없다(읽기 성공·형식 정상에서).
  sourceUuidAbsent('source_uuid_absent'),

  /// auth authority의 `dbUuid`가 community `db_incarnation`과 다르다.
  authScopeInconsistent('auth_scope_inconsistent'),

  /// 남은 복구 계획의 `continuity.bound`(journal)가 community `db_incarnation`과 다르다.
  boundIncarnationMismatch('bound_incarnation_mismatch');

  const SharingRestartSourceReason(this.wire);
  final String wire;

  static SharingRestartSourceReason? fromWire(Object? wire) {
    for (final v in values) {
      if (v.wire == wire) return v;
    }
    return null;
  }
}

/// 제안하지 않거나 적용하지 않은 이유(I0-3 닫힌 목록 전부). native 판정 port의 `not_eligible`·
/// `unreadable` 이유와 Dart 쪽 조건(설계 §1.3)의 이유, 재판정에서 원천 이유가 바뀐 경우를 담는다.
enum SharingRestartRefusal {
  // native `not_eligible`
  healthy('healthy'),
  recoveryInProgress('recovery_in_progress'),
  archiveOrCandidateMismatch('archive_or_candidate_mismatch'),
  quarantineUnfinished('quarantine_unfinished'),
  unsupportedSchema('unsupported_schema'),
  legacyAdoptionInProgress('legacy_adoption_in_progress'),

  /// 보조 손상(probe CONTROL_ONLY)·bound 있음인데 아직 계획이 없다 — 첫 observe가 계획을 세운다(R1 빈칸 결정 A①).
  recoveryPending('recovery_pending'),

  /// 주인 없는 제어 DB 보관 이동(OWNER manifest needs_recovery·needs_manifest_recovery, 결함 쪽, 결정 D).
  archiveOrphan('archive_orphan'),

  /// 제어 family·journal이 없는데 이력은 있다(결정 A③, 사용자 결정 D320: 2.7.6에서 대상 아님).
  controlFamilyLost('control_family_lost'),
  // native `unreadable`
  journalUnreadable('journal_unreadable'),
  probeIoFailed('probe_io_failed'),
  probeChangedWhileReading('probe_changed_while_reading'),
  probeUnexpected('probe_unexpected'),
  lineageUnclassified('lineage_unclassified'),
  portMissing('port_missing'),
  portThrew('port_threw'),

  /// OWNER 제어 DB 보관 manifest를 읽거나 해석하지 못했다(blocked_manifest, 결정 D).
  quarantineManifestInvalid('quarantine_manifest_invalid'),

  /// Dart가 port 응답을 판독하지 못했다(키·값이 I0-4와 다름). native wire가 아니라 Dart 이유다.
  portReplyMalformed('port_reply_malformed'),
  // Dart 쪽 조건
  transferUnresolved('transfer_unresolved'),
  transferInProgress('transfer_in_progress'),
  personalAccountChange('personal_account_change'),
  deletionPending('deletion_pending'),
  sharedStoreUnreadable('shared_store_unreadable'),
  officialScopePending('official_scope_pending'),
  kakaoUnlinked('kakao_unlinked'),
  notAndroid('not_android'),
  // 재판정: 제안 때와 원천 내용 이유가 다르다(두 cold start 같은 이유 조건, v4.2)
  sourceReasonChanged('source_reason_changed');

  const SharingRestartRefusal(this.wire);
  final String wire;

  static SharingRestartRefusal? fromWire(Object? wire) {
    for (final v in values) {
      if (v.wire == wire) return v;
    }
    return null;
  }
}

/// 멈춘 공유 화면에서 "공유 새로 시작"을 보일지에 대한 R2 판정 결과.
sealed class SharingRestartOffer {
  const SharingRestartOffer();
}

/// 제안한다. [sourceReason]은 [verdict]가 원천 이유 판정일 때만 있다.
final class RestartOffered extends SharingRestartOffer {
  const RestartOffered(this.verdict, {this.sourceReason});
  final SharingRestartVerdict verdict;
  final SharingRestartSourceReason? sourceReason;
}

/// 제안하지 않는다(대상이 아니거나 막는 조건이 있다).
final class RestartNotOffered extends SharingRestartOffer {
  const RestartNotOffered(this.reason);
  final SharingRestartRefusal reason;
}

/// 판정에 필요한 판독이 실패했다 — 알 수 없음은 없음이 아니다. 제안 0.
final class RestartOfferUnknown extends SharingRestartOffer {
  const RestartOfferUnknown(this.reason);
  final SharingRestartRefusal reason;
}

/// 공유 저장소에 삭제 대기가 있다. 기존 다시 요청 흐름으로 삭제를 먼저 끝낸 뒤 제안한다(총괄 결정 1).
final class RestartNeedsDeletionFirst extends SharingRestartOffer {
  const RestartNeedsDeletionFirst();
}

/// 카카오 연결 끊김이 확인됐다. 공유 끔과 1회 안내(D290·D296)를 먼저 한다.
final class RestartNeedsUnlinkHandling extends SharingRestartOffer {
  const RestartNeedsUnlinkHandling();
}

/// V4 `unbound_legacy_store_blocked`의 영구 원천 사유(formatVersion 2, 10키 전용).
/// v1 [SharingRestartSourceReason]과 교차 허용하지 않는다.
enum UnboundLegacySourceReason {
  /// `auth_authority` 정상 1행이 남아 있으나 세션이 없거나(`raw == null`) `login_instance`가 일치하지 않아
  /// 채택 전 DB에서 `adoptUnrecordedStore()`가 영구 거절하는 상태.
  permanentAuthorityInstanceLost('permanent_authority_instance_lost'),

  /// `auth_authority` 0행 + `DirectKakaoOwner` 부재 + 비-중립 `context` 또는 귀속 `source_journal` 존재로
  /// 채택 전 DB에서 `adoptUnrecordedStore()`가 영구 거절하는 상태.
  permanentPreAuthorityTraceUnadoptable(
    'permanent_pre_authority_trace_unadoptable',
  );

  const UnboundLegacySourceReason(this.wire);
  final String wire;

  static UnboundLegacySourceReason? fromWire(Object? wire) {
    for (final v in values) {
      if (v.wire == wire) return v;
    }
    return null;
  }
}

/// Only the sharing setup route keeps this offer. Existing restart verdicts retain their wire values.
final class SharingSetupRestartOffer {
  const SharingSetupRestartOffer(this.sourceRef, {this.unboundReason});
  final String sourceRef;
  final UnboundLegacySourceReason? unboundReason;
  bool get isUnboundLegacy => unboundReason != null;

  @override
  bool operator ==(Object other) =>
      other is SharingSetupRestartOffer &&
      other.sourceRef == sourceRef &&
      other.unboundReason == unboundReason;

  @override
  int get hashCode => Object.hash(sourceRef, unboundReason);
}

/// 화면이 그리는 공유 새로 시작 상태(FLOW). R2가 정하고 F2가 그린다. 정상으로 돌아간 경우
/// (`now_healthy`)는 상태를 만들지 않는다 — 공유가 평소대로 돈다.
sealed class CommunityRestartState {
  const CommunityRestartState();
}

/// 안내 + [공유 새로 시작] 버튼(D306 문구 1·2). 확인 창은 문구 3.
final class CommunityRestartOffered extends CommunityRestartState {
  const CommunityRestartOffered(this.verdict);
  final SharingRestartVerdict verdict;
}

/// 확인을 기록했다. 다음 시작에 적용된다(D306 문구 4). 이 프로세스에서는 아무것도 옮기지 않았다.
final class CommunityRestartPendingRelaunch extends CommunityRestartState {
  const CommunityRestartPendingRelaunch();
}

/// 다음 시작의 재판정에서 적용하지 않았다(정상 복귀 `healthy`는 여기 오지 않는다).
final class CommunityRestartNotApplied extends CommunityRestartState {
  const CommunityRestartNotApplied(this.reason);
  final SharingRestartRefusal reason;
}

/// 확인 기록을 읽지 못했다. 공유는 닫히고, 버그 제보 안내에 머문다(D273 둘째 문구, 총괄 결정 5).
/// 개인 기능은 막지 않는다.
final class CommunityRestartRequestUnreadable extends CommunityRestartState {
  const CommunityRestartRequestUnreadable();
}

/// 확인 기록을 쓰지 못했다(확인되지 않음). 승인된 D273 둘째 문구로 보인다 — 실패를 삼키지 않는다.
final class CommunityRestartConfirmFailed extends CommunityRestartState {
  const CommunityRestartConfirmFailed();
}

/// 시작 단계가 두 번 이상 연속으로 끝나지 못했다(또는 그 횟수를 기록하지 못했다). "다시 열어 주세요"는 이미 틀린
/// 약속이라 승인된 D273 둘째 문구로 보인다(R2 수리 1회차). 확인 기록은 `requested`로 남아 다음 시작이 계속 다시 한다.
final class CommunityRestartRepeatedFailure extends CommunityRestartState {
  const CommunityRestartRepeatedFailure();
}

/// 삭제 요청을 먼저 끝내라는 안내(총괄 결정 1). 문구는 총괄이 정한다(설계 §6.1 끝).
final class CommunityRestartDeletionFirst extends CommunityRestartState {
  const CommunityRestartDeletionFirst();
}
