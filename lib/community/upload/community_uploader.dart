import '../lease_liveness.dart';
import '../attestation/attestation_issue.dart';
import '../gate/status_verification.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../v3/normal_due.dart';
import '../auth/auth_commit_fence.dart'
    show AuthExecutionContext, AuthFenceWait, AuthFreshSharingRequired;
import '../diagnostics/runtime_diagnostics.dart';
import 'share_upload_service.dart';
import 'upload_controller.dart';
import '../sharing/sharing_status.dart';
import '../../services/sync_operation_admission.dart'
    show SyncAdmissionDenied, SyncAdmissionReason, SyncSqlParticipation;
import '../v3/normal_backlog.dart';
import '../v3/normal_observation.dart' show normalContributor;
import '../gate/status_read_cache.dart';
import '../gate/access_evidence.dart'
    show AccessEvidence, confirmedAccessDenial, unconfirmedAccessDenial;
import '../capture/latest_uploads.dart';
import '../gate/community_account_client.dart';
import '../ownership/upload_gate.dart';
import '../ownership/send_coordinator.dart' show communityUploadRequestInterval;
import '../v3/legacy_outbox.dart';
import '../v3/persistence.dart';
import 'staging_status_view.dart';
import '../../services/app_storage_scope.dart';
import '../v3/app_runtime.dart';
import 'upload_lease.dart';
import '../v3/capability.dart';
import '../v3/client.dart';
import '../v3/run_identity.dart';
import '../v3/wire.dart' show InvalidV3UploadTrigger;
import '../../services/community_auth_config.dart';
import '../../services/work_log.dart';
import '../cloud_availability.dart';
import '../client_notice.dart';
import '../capture/raw_ingest.dart';
// 커뮤니티 업로더 — 공통 업로드 제어 UC-1(contracts/upload-control, PC `services/community_uploader.py` 와 같은 규칙·같은 순서).
//
// requestCommunityUpload(trigger) 하나가 realtime/manual/midnight/recovery/rebuild/reshare 를 모두 처리한다.
// - Client·데모 모드·삭제 정리 대기·게이트(requireFresh 60) → 영속 전송 제어(upload_control: 서비스·계정 cooldown)
//   → lease(`upload`, 실행별 owner `run:<uuid>:<trigger>`)
// - manual/midnight/recovery 면 현재 context 의 미ACK journal 을 outbox 에 넣는다(영수증 없는 옛 완료 기록은 다시 확인받는다)
// - 신고마다 보낼 수 있는 가장 앞 revision 하나만 후보(뒤 revision 이 먼저 가지 않음), 요청당 ≤20건·envelope UTF-8 ≤256KiB·신고당 1건
// - 실제 HTTP 요청마다 그 요청의 이벤트만 attempt_count+1. 요청 전 lease heartbeat(소유권을 잃으면 멈춤), 요청 간격 ≥1.1초,
//   실행 예산(요청 25개·90초) — 남으면 more_pending(앱 제어기가 곧바로 다시 깨운다)
// - 응답은 UC-1 로 판정: durable ACK(+receipt)만 완료(journal 기록+outbox 삭제 한 트랜잭션), 누락 ACK 는 백오프,
//   형식 오류는 invalid_ack(재시도, dead_letter 아님), 일시 장애면 남은 배치를 보내지 않고 cooldown, 413·payload 오류는 배치 이분
// - 401 은 거절된 토큰으로 실제 강제 갱신 1회(isolate 간 잠금) → 재전송. 갱신 네트워크 실패는 offline, 갱신 토큰 폐기는 auth_required
// - upload_runs 는 요청을 보냈거나 조치가 필요한 실행만 기록(최근 500행·30일). 미전송 사본은 정리하지 않는다
//
// Client 모드·데모 모드에서는 어떤 업로드·등록도 하지 않는다.
import 'dart:async';
import '../notify/user_action_notifier.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../models/app_mode.dart';
import '../../services/community_auth_service.dart'
    show CommunityAuthService, CommunityTokenResult, CommunityTokenStatus;
import '../capture/community_capture.dart';
import '../capture/reshare.dart';
import '../capture/server_completed.dart' show deletionCleanupPending;
import '../community_store.dart';
import '../update_requirement.dart';
import '../upload_pause.dart';
import 'community_ingest_client.dart';
import 'upload_policy.dart' as policy;
import 'upload_work_log.dart';
import '../../services/secure_storage_migration.dart';

export 'upload_lease.dart'
    show uploadLeaseDuration, uploadLeaseRenewBefore, uploadRequestResponseLimit;

export '../../services/community_auth_service.dart'
    show CommunityTokenResult, CommunityTokenStatus;

/// T5 의 CommunityGate 를 주입받는 인터페이스 (테스트는 가짜).
/// Opt-in for an ordinary background legacy upload only. Campaign/challenge
/// and fresh-status recovery never receive this cached permission.
abstract interface class BackgroundUploadGateCheck {
  Future<bool> allowStatusFailure();
  Future<bool> permitsV3();
}

abstract class CommunityGateCheck {
  /// 60초 이내 검증된 gate 상태면 true.
  Future<bool> requireFresh();

  /// 마지막 확인에서 막힌 게이트 상태(consent_required·kakao_reauth_required 등). 통과했거나 모르면 null.
  String? get blockedState;

  /// 403 수신·철회 감지 시 캐시 무효화.
  void invalidate(String reason);
}

/// Optional synchronous fence for a live foreground authentication owner.
abstract class CommunityGenerationFence {
  Object get generation;
}

abstract class CommunityScopeFence {
  String? get contributorFingerprint;
}

/// 토큰 공급 (CommunityAuthService.getAccessTokenResult, 테스트는 가짜).
abstract class CommunityTokenSource {
  /// [rejected]: 서버가 401 로 거절한 토큰. 주면 실제로 강제 갱신한다(같은 토큰을 다시 주지 않음).
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected});
}

/// 앱 모드 공급 (ReportProvider/AppMode — 직접 의존하지 않기 위해 주입).
typedef CommunityAppModeSource = Future<AppMode> Function();

const int maxEventsPerRequest = 20;
const int maxBodyBytes = 256 * 1024;
const int runMaxRequests = 25;
const Duration runMaxDuration = Duration(seconds: 90);
const Duration minRequestInterval = communityUploadRequestInterval;
const int pageRows = 200;
const int runsKeepRows = 500;
const Duration runsKeepAge = Duration(days: 30);

/// 기록하는 결과(요청을 보냈거나 사용자 조치가 필요한 것). no_pending·not_due·cooldown·busy_other_run 은 상태만 돌려준다.
const Set<String> _recordedWithoutRequests = {
  'needs_auth',
  'needs_consent',
  'blocked_gate',
  'writer_superseded',
  'ownership_blocked',
  'server_superseded',
  'ownership_unconfirmed',
  'failed',
};
const Set<String> _rerunTriggers = {
  'manual',
  'midnight',
  'recovery',
  'reshare',
};
const Set<String> _enqueueTriggers = {'manual', 'midnight', 'recovery'};

/// UC-1 영수증(UUID) 형식의 SQLite GLOB — upload_policy 의 UUID 규칙과 같다(PC `RECEIPT_GLOB`).
final String receiptGlob = [
  8,
  4,
  4,
  4,
  12,
].map((n) => '[0-9a-f]' * n).join('-');

/// legacy 업로더가 지금 writer 의 대기 행을 고를 때 보는 귀속 조건.
/// `_frontRows`·`_sendableCount` 와 유지보수 대기열 판정이 이 조각을 함께 쓴다.
/// local_dataset_id 는 일부러 보지 않는다(P2-B option (a)): 회전해도 같은
/// dataset 이면 계속 전송 대상이다. 그래서 회전으로 물러난 local_dataset_id
/// 행이라도 이 조건을 만족하면 아직 보낼 수 있는 행이다.
const String legacyUploadScopePredicate =
    'j.project_namespace IS ? AND j.contributor_fingerprint IS ?'
    ' AND j.connection_id IS ? AND j.consent_grant_id IS ?';

/// 귀속 조건 위에, 지금 고르려면 막힌 이유가 없어야 한다.
const String legacyUploadBlockedReasonClear =
    " AND (j.blocked_reason IS NULL OR j.blocked_reason='')";

const String legacyUploadScopeFilter =
    ' AND $legacyUploadScopePredicate$legacyUploadBlockedReasonClear';

/// `_frontRows` 가 이번 실행에서 고르는 outbox state.
const Set<String> legacyUploadPickStates = {
  'pending',
  'retry_wait',
  'auth_required',
};

/// `_sendableCount`·`_frontRows` 하위 질의가 대기·전송 중으로 세는 outbox state.
/// 전송 중인 `in_flight`(죽은 실행이면 다음 실행이 `retry_wait`로 되돌린다)까지 포함한다.
const Set<String> legacyUploadLiveStates = {
  'pending',
  'retry_wait',
  'in_flight',
  'auth_required',
};

/// [states] 를 SQLite `IN (...)` 목록으로 만든다.
String legacyUploadStatesIn(Set<String> states) =>
    '(${states.map((s) => "'$s'").join(',')})';

const String _ctxFilter = legacyUploadScopeFilter;

/// 실행 결과. [result] 는 UC-1 결과 코드(sent·partial·no_pending·not_due·cooldown·busy_other_run·needs_auth·
/// needs_consent·blocked_gate·writer_superseded·ownership_blocked·failed·more_pending).
class UploadRunResult {
  const UploadRunResult({
    required this.runId,
    required this.result,
    this.counts = const {},
    this.errorCode,
    this.requestIds = const [],
    this.nextAttemptAt,
    this.retrySharingGate = false,
    this.madeV3Progress = false,
    // P2-B: runId가 gate 확정 뒤 scope에서 계산된 keyed id인지. 아니면
    // (로그아웃·dataset 없음·resolver 실패) 임의 UUID이며 envelope join에
    // 쓸 수 없다. errorCode를 바꾸지 않고 이 사실만 표시한다.
    this.runIdKeyed = true,
  });

  final String runId;
  final String result;
  final Map<String, int> counts;
  final String? errorCode;
  final List<String> requestIds;

  /// cooldown 이면 다음 시도 가능 시각(UTC ISO).
  final String? nextAttemptAt;

  /// A fresh sharing check could not decide. The controller may recheck after
  /// back-off. This flag never grants permission to enter a run or send.
  final bool retrySharingGate;

  /// A completed normal V3 selection window settled at least one stored ACK.
  final bool madeV3Progress;

  /// gate 확정 뒤 scope에서 계산된 keyed id인지. false면 임의 UUID다.
  final bool runIdKeyed;

  void recordDiagnostic() => RuntimeDiagnostics.uploadRunResult(
    result,
    errorCode: errorCode,
    retrySharingGate: retrySharingGate,
  );
}

/// 지도 탭 패널용 상태(현재 context 계정 것만, UC-1 §1-7). 원문·토큰 없음. 시각은 UTC ISO.
class UploadStatus {
  const UploadStatus({
    required this.pending,
    this.countsAreReports = true,
    required this.blocked,
    this.storageUnconfirmed = 0,
    required this.deadLetter,
    required this.lastResult,
    required this.lastFinishedAt,
    required this.reshareCandidateCount,
    required this.lastProjection,
    this.states = const {},
    this.blockedReasons = const {},
    this.authRequired = 0,
    this.quarantined = 0,
    this.stored = 0,
    this.published = 0,
    this.oldestUnsentAt,
    this.nextRetryAt,
    this.isV3 = false,
    this.receiptCheckAt,
    this.receiptWaitingCount = 0,
    this.serverProcessing = 0,
    this.normalUploadRunning = false,
    this.normalNextRetryAt,
    this.lastCentralAckAt,
    this.lastCentralAckUnknown = false,
    this.unreadSources = 0,
    this.legacy = const LegacySummary(),
    this.controlState = 'ready',
    this.controlUntil,
    this.controlReason,
    this.lastRequest,
    this.attestationIssue,
  });

  /// False for historical v3 run totals: these are diagnostic event counts.
  final bool countsAreReports;
  final AttestationIssue? attestationIssue;

  /// 대기+재시도 대기+전송 중.
  final int pending;
  final int blocked;
  final int storageUnconfirmed;
  final int deadLetter;
  final String? lastResult;
  final String? lastFinishedAt;
  final int reshareCandidateCount;

  /// 마지막 ACK 의 projection_status 요약 (패널 문구용).
  final String? lastProjection;
  final Map<String, int> states;
  final Map<String, int> blockedReasons;
  final int authRequired;
  final int quarantined;

  /// 중앙 저장 확인(durable ACK) 건수와 그 중 지도 반영(published) 건수.
  final int stored;
  final int published;
  final String? oldestUnsentAt;
  final String? nextRetryAt;
  final bool isV3;

  /// Last-run receipt polling status. Ordinary sends use the controller fields.
  final String? receiptCheckAt;
  final int receiptWaitingCount, serverProcessing;
  final bool normalUploadRunning;
  final String? normalNextRetryAt;

  final String? lastCentralAckAt;

  /// 옛 v3_status(acked_at 없음)로 저장 건수는 있는데 확인 시각을 모를 때 true.
  /// 패널이 "기록 없음" 대신 모순 없는 문구를 낸다.
  final bool lastCentralAckUnknown;

  /// 읽지 못한 원문(source) 수: 전송 시점 재조회가 반복 실패해 소진된 것.
  /// v3 lane 진단으로 패널에 보인다.
  final int unreadSources;
  final LegacySummary legacy;

  /// ready | cooling_down | probing.
  final String controlState;
  final String? controlUntil;
  final String? controlReason;

  /// 마지막 요청 id 앞 8자.
  final String? lastRequest;
}

class _Row {
  _Row(this.data);
  final Map<String, Object?> data;
  Map<String, Object?>? event;
  String? reason;
  String get eventId => data['event_id'] as String;
  String get reportId => data['source_report_id'] as String;
  int get attempts => (data['attempt_count'] as int?) ?? 0;
  set attempts(int v) => data['attempt_count'] = v;
}

class _RunState {
  String? errorCode;
  String? nextAttemptAt;
}

class _Drain {
  _Drain(this.owner);
  final String owner; // 이 실행의 lease owner — 보류 행 정리는 아직 내 것인 행만
  final List<List<_Row>> queue = []; // 이분한 배치(같은 event_id·payload 로 다시 보냄)
  bool succeeded = false; // 이번 실행에서 형식이 유효한 ACK 를 받았는가(= envelope·연결은 정상)
  final List<(_Row, String)> suspects =
      []; // 모호한 400/422 를 단건으로 받은 행(대조 요청 결과로 판정)
  bool singleNext = false;
}

class _Sent {
  const _Sent({this.token, this.httpStatus, this.notSent = false});
  final String? token;
  final int? httpStatus;
  final bool notSent;
}

/// 2026-09-28: status_correction 발급 중단 — 구버전이 적어 둔 미전송 잔여 행을 보내지 않고
/// blocked 로 보존한다(PC `block_superseded_corrections` 와 같은 규칙).
///
/// 대상: outbox 대기(pending/retry_wait/auth_required) 중 journal event_type='status_correction' 인 행 +
/// outbox 에 없고 미ACK 인 같은 event_type journal 행(journal blocked_reason 표시로 enqueue 제외).
/// 이미 전송돼 ACK 를 받은 행(역사 기록)은 건드리지 않는다. 반환=새로 차단한 outbox 행 수.
/// `IN (?, ?, ...)` 자리표시자 묶음. 비어 있으면 ''를 돌려줘 호출 SQL이
/// 봉인 없음 때와 바이트 단위로 같게 한다.
String _inPlaceholders(Iterable<Object?> values) =>
    values.isEmpty ? '' : '(${values.map((_) => '?').join(',')})';

/// Sticky-v3 sealed scopes for legacy-SQL exclusion (P2-A).
///
/// [fpDatasets] maps an account fingerprint to its sealed datasets (activation
/// values record the fingerprint present at seal time). [legacyDatasets] are
/// datasets sealed before the fingerprint was recorded — matched dataset-wide.
class SealedScopes {
  const SealedScopes({
    this.legacyDatasets = const {},
    this.fpDatasets = const {},
  });
  final Set<String> legacyDatasets;
  final Map<String, Set<String>> fpDatasets;
  bool get isEmpty => legacyDatasets.isEmpty && fpDatasets.isEmpty;
}

/// 대상: outbox 대기(pending/retry_wait/auth_required) 중 journal event_type='status_correction' 인 행 +
/// outbox 에 없고 미ACK 인 같은 event_type journal 행(journal blocked_reason 표시로 enqueue 제외).
/// 이미 전송돼 ACK 를 받은 행(역사 기록)은 건드리지 않는다. 반환=새로 차단한 outbox 행 수.
///
/// [exclude]: sticky v3에 봉인된 scope. 봉인된 outbox는 legacy가
/// 건드리지 않는다(P2-A) — journal·outbox 양쪽 UPDATE에서 제외한다.
/// NULL fingerprint/dataset 행은 귀속을 알 수 없어 제외하지 않는다.
Future<int> blockSupersededCorrections(
    {CommunityStore? store, SealedScopes exclude = const SealedScopes()}) async {
  final s = store ?? await CommunityStore.open();
  final journalArgs = <Object?>[];
  final journalCond = _sealedCondition(exclude, journalArgs,
      datasetCol: 'dataset_key', fpCol: 'contributor_fingerprint');
  final sealedJournal =
      journalCond.isEmpty ? '' : ' AND NOT ($journalCond)';
  final outboxArgs = <Object?>[];
  final outboxCond = _sealedCondition(exclude, outboxArgs,
      datasetCol: 'dataset_key', fpCol: 'contributor_fingerprint');
  final sealedOutbox = outboxCond.isEmpty
      ? ''
      : ' AND event_id NOT IN (SELECT event_id FROM source_journal'
        ' WHERE $outboxCond)';
  return s.transaction((tx) async {
    final hit = await tx.rawQuery(
      "SELECT 1 FROM source_journal WHERE event_type='status_correction' AND ack_status IS NULL"
      " AND (blocked_reason IS NULL OR blocked_reason='')$sealedJournal LIMIT 1",
      journalArgs,
    );
    if (hit.isEmpty) return 0;
    await tx.rawUpdate(
      "UPDATE source_journal SET blocked_reason='blocked:deprecated_status_correction'"
      " WHERE event_type='status_correction' AND ack_status IS NULL"
      " AND (blocked_reason IS NULL OR blocked_reason='')$sealedJournal",
      journalArgs,
    );
    return await tx.rawUpdate(
      "UPDATE outbox SET state='blocked', last_error_code='deprecated_status_correction',"
      " lease_owner=NULL, lease_until=NULL WHERE state IN ('pending','retry_wait','auth_required')"
      " AND event_id IN (SELECT event_id FROM source_journal WHERE event_type='status_correction')"
      '$sealedOutbox',
      outboxArgs,
    );
  });
}

/// Sealed-scope match for one journal row: true when the row's own
/// (fingerprint, dataset) was sealed, or its dataset carries a legacy seal.
/// [datasetCol]/[fpCol] are the column references (with or without alias).
/// Appended args go to [args]. Empty when nothing is sealed.
///
/// NULL safety (P2-A): the match is always true/false, never NULL. A NULL
/// dataset cannot be attributed to any sealed scope, so the row stays a
/// legacy candidate instead of vanishing from every legacy query
/// (`NOT (NULL)` would filter it out of nextDueAt/selection/cleanup and
/// park it forever). Same NULL policy for journal-direct and outbox-subquery
/// conditions.
String _sealedCondition(SealedScopes sealed, List<Object?> args,
    {required String datasetCol, required String fpCol}) {
  final parts = <String>[];
  if (sealed.legacyDatasets.isNotEmpty) {
    parts.add('$datasetCol IN ${_inPlaceholders(sealed.legacyDatasets)}');
    args.addAll(sealed.legacyDatasets);
  }
  sealed.fpDatasets.forEach((fp, datasets) {
    if (datasets.isEmpty) return;
    parts.add('($fpCol IS ?'
        ' AND $datasetCol IN ${_inPlaceholders(datasets)})');
    args.add(fp);
    args.addAll(datasets);
  });
  if (parts.isEmpty) return '';
  return '($datasetCol IS NOT NULL AND (${parts.join(' OR ')}))';
}

/// One `upload` admission ticket for a single uploader run (issue 100).
/// The early lease acquire and the idempotent re-acquire inside `_runUpload`
/// share this object, so `released` is recorded exactly once even though the
/// lease may be released from more than one unwind path. All values are closed
/// enums; the lease owner never enters a record.
class _UploadLeaseTicket {
  _UploadLeaseTicket(this.ticket);
  final int ticket;
  bool _closed = false;

  void released(AdmissionTicketReason reason) {
    if (_closed) return;
    _closed = true;
    RuntimeDiagnostics.admissionTicket(
      AdmissionTicketStage.released,
      leaseKind: AdmissionLeaseKind.upload,
      holderKind: AdmissionHolderKind.uploader,
      ticket: ticket,
      reason: reason,
    );
  }

  void renewLost() {
    if (_closed) return;
    _closed = true;
    RuntimeDiagnostics.admissionTicket(
      AdmissionTicketStage.expired,
      leaseKind: AdmissionLeaseKind.upload,
      holderKind: AdmissionHolderKind.uploader,
      ticket: ticket,
      reason: AdmissionTicketReason.renewLost,
    );
  }
}

class CommunityUploader {
  /// 테스트 전용: v3 활성화 강제. null이면 컴파일 flavor와 서버 광고를 따른다.
  /// DB fixture로 v3 분기를 실제 호출하기 위해서만 쓴다.
  @visibleForTesting
  static bool? stagingBranchForTest;

  /// M4c 시험 전용: v3 runtime(open+upload)을 대체해 keyed work_log begin과
  /// envelope run id의 순서·동일성을 관측한다. 제품에서는 항상 null이다.
  @visibleForTesting
  static Future<Map<String, int>> Function(
    Map<String, Object?> context,
    String trigger,
    String leaseOwner,
    String fixedRunId,
    UploadRunSnapshot? fixedRunScope,
  )?
  v3RuntimeUploadForTest;

  /// Test seam: replaces the network fetch (decision logic stays real).
  /// The P1-3 regression test drives [3] → fail/[1]/[] through the real
  /// uploader path with this stub. Never bypasses the decision itself.
  @visibleForTesting
  static Future<Map<String, Object?>?> Function(Map<String, Object?>)?
      fetchV3AdvertisementForTest;

  /// Scheduling-side activation check (P3-3): local record only, no fetch.
  /// nextDueAt must not hit the network on every wake-up calculation.
  Future<bool> _isV3ActiveLocal(Map<String, Object?> context) async {
    if (stagingBranchForTest != null) return stagingBranchForTest!;
    if (isStagingBuild) return true;
    final key = await _v3ActivationKey(context);
    return key != null && await _isV3Active(key);
  }

  /// Scope key for the sticky v3 decision: (owner, dataset).
  /// Deliberately WITHOUT local_dataset_id (P2-B option (a)): a dataset
  /// rotation (restore, server DB fetch, mode switch) creates a new local id
  /// but the same dataset stays v3-active, so the first run after rotation
  /// cannot silently fall back to legacy and touch the stocked outbox.
  /// (D23 named (owner, dataset, local); the local part is dropped here so a
  /// rotation keeps the seal. See status for the recorded deviation.)
  /// Null when owner/dataset are unknown — then no record is read or written.
  Future<String?> _v3ActivationKey(Map<String, Object?> context) async {
    try {
      final owner = await CommunityAuthService.instance.sessionUserId();
      final dataset = context['dataset_key'];
      if (owner == null || dataset is! String) return null;
      return 'v3_activation:$owner/$dataset';
    } catch (_) {
      return null;
    }
  }

  Future<bool> _isV3Active(String scopeKey) async {
    try {
      return await (await _openStore()).meta(scopeKey) != null;
    } catch (_) {
      return false;
    }
  }

  /// P2-A: activation 값에 봉인 당시의 계정 지문을 함께 적는다. 행 귀속
  /// (fingerprint, dataset) 판정의 근거다. 지문 없는 옛값은 dataset 단위
  /// 봉인(legacy)으로 읽는다.
  Future<void> _markV3Active(
      String scopeKey, Map<String, Object?> context) async {
    try {
      final store = await _openStore();
      if (await store.meta(scopeKey) == null) {
        final fp = context['contributor_fingerprint'];
        await store.setMeta(
            scopeKey,
            jsonEncode({
              'since': isoUtc(_now()),
              if (fp is String && fp.isNotEmpty)
                'contributor_fingerprint': fp,
            }));
      }
    } catch (_) {}
  }

  /// Sticky-v3 sealed scopes (P2-A): (account fingerprint, dataset) pairs,
  /// plus legacy dataset-wide seals whose activation value predates the
  /// recorded fingerprint. A legacy row is sealed when its OWN original scope
  /// matches — the seal is never re-derived from the current session, so an
  /// owner switch cannot unseal the previous owner's outbox.
  Future<SealedScopes> _sealedScopes(CommunityStore store) async {
    try {
      final rows = await store.db.rawQuery(
        "SELECT key, value FROM meta WHERE substr(key,1,14)='v3_activation:'",
      );
      final legacy = <String>{};
      final fp = <String, Set<String>>{};
      for (final row in rows) {
        final key = row['key'] as String? ?? '';
        final slash = key.indexOf('/', 'v3_activation:'.length);
        if (slash < 0) continue;
        final ds = key.substring(slash + 1);
        if (ds.isEmpty) continue;
        String? rowFp;
        try {
          final parsed = jsonDecode(row['value'] as String) as Map;
          final f = parsed['contributor_fingerprint'];
          if (f is String && f.isNotEmpty) rowFp = f;
        } catch (_) {}
        if (rowFp == null) {
          legacy.add(ds);
        } else {
          (fp[rowFp] ??= {}).add(ds);
        }
      }
      return SealedScopes(legacyDatasets: legacy, fpDatasets: fp);
    } catch (_) {
      return const SealedScopes();
    }
  }

  /// journal 조인 SELECT용 봉인 제외 조각(별칭 [alias]). 비어 있으면 ''라서
  /// 봉인 없음 때 SQL이 바이트 단위로 같다. 인자는 [args]에 덧붙인다.
  /// NULL fingerprint/dataset 행은 귀속을 알 수 없어 제외하지 않는다.
  String _sealedExclusion(
      SealedScopes sealed, List<Object?> args, String alias) {
    final cond = _sealedCondition(sealed, args,
        datasetCol: '$alias.dataset_key',
        fpCol: '$alias.contributor_fingerprint');
    if (cond.isEmpty) return '';
    return ' AND NOT ($cond)';
  }

  /// outbox 단독 UPDATE용 봉인 제외 조각. 인자는 [args]에 덧붙인다.
  String _sealedOutboxExclusion(SealedScopes sealed, List<Object?> args) {
    final cond = _sealedCondition(sealed, args,
        datasetCol: 'dataset_key', fpCol: 'contributor_fingerprint');
    if (cond.isEmpty) return '';
    return ' AND event_id NOT IN (SELECT event_id FROM source_journal'
        ' WHERE $cond)';
  }

  /// A1-2 v3 lane routing with sticky activation (D23) and staging default
  /// (D24). Never falls back to legacy silently:
  /// - staging builds always use v3 (no fetch, no advertisement gate).
  /// - live `[3]` activates the scope and uses v3.
  /// - an active scope stays v3: genuine non-`[3]` lists run the v3 lane
  ///   (which surfaces `ingest_stopped`); null/malformed/`[1]`-shaped answers
  ///   throw `capability_unavailable` for retry. The caller turns it into a
  ///   cooldown retry, never into legacy sends.
  Future<V3Activation> _resolveV3Activation(
      Map<String, Object?> context) async {
    if (stagingBranchForTest != null) {
      return stagingBranchForTest! ? V3Activation.v3 : V3Activation.v2;
    }
    // D24: staging builds always use v3 (no fetch, no advertisement gate).
    if (isStagingBuild) return V3Activation.v3;
    Map<String, Object?>? live;
    try {
      live = fetchV3AdvertisementForTest != null
          ? await fetchV3AdvertisementForTest!(context)
          : await _fetchV3Advertisement(context);
    } catch (_) {
      live = null;
    }
    final scopeKey = await _v3ActivationKey(context);
    final contracts = live?['ingest'] is Map
        ? (live!['ingest'] as Map)['contracts']
        : null;
    // M1b: 형식 오류(비-int 원소 포함)는 capability가 아니라 malformed로 취급한다.
    // 활성 scope가 문자열 '3' 같은 오형식을 확정 중단으로 오인해 v3 lane에
    // 들어가면 안 되고, capability_unavailable 재시도여야 한다(D23).
    final isIntContracts =
        contracts is List && contracts.every((e) => e is int);
    if (isIntContracts && contracts.contains(3)) {
      if (scopeKey != null) await _markV3Active(scopeKey, context);
      return V3Activation.v3;
    }
    final active =
        scopeKey != null && await _isV3Active(scopeKey);
    if (active) {
      if (!isIntContracts) {
        // Null/비리스트/비-int 원소: 재시도, legacy 복귀 없음.
        throw const V3Failure('capability_unavailable', retryable: true);
      }
      final definitiveStop = !contracts.contains(3) &&
          !(contracts.length == 1 && contracts.first == 1);
      if (definitiveStop) {
        // Genuine stop: run the v3 lane so it surfaces ingest_stopped.
        return V3Activation.v3;
      }
      // Null/malformed/auth-fallback [1]: retry, never legacy.
      throw const V3Failure('capability_unavailable', retryable: true);
    }
    // Never activated: stateless decision (bundled default denies).
    return resolveV3Activation(
      isStagingBuild: false,
      liveStatus: live,
      bundledAdvertiseV3: kBundledAdvertiseV3,
    );
  }

  /// Fetch the server-advertised ingest contracts, or null when unavailable.
  /// Unconfigured builds, missing sessions and any error all mean null —
  /// routing treats that as "no advertisement" (never as v3 permission).
  Future<Map<String, Object?>?> _fetchV3Advertisement(
      Map<String, Object?> context) async {
    try {
      final config = CommunityAuthConfig.fromEnvironment;
      if (config.supabaseUrl.isEmpty || config.publishableKey.isEmpty) {
        return null;
      }
      final auth = CommunityAuthService.instance;
      final client = http.Client();
      try {
        final api = V3Http(
          statusReads: StatusReadCache.shared,
          origin: config.supabaseUrl,
          publicKey: config.publishableKey,
          client: client,
          current: () async => true,
          token: ({rejected}) async =>
              (await auth.getAccessTokenResult(rejected: rejected))
                  .accessToken,
        );
        final response = await api
            .post('community-account/status', {
              'protocol': 1,
              'connection_id': context['connection_id'],
            })
            .timeout(const Duration(seconds: 15));
        return response;
      } finally {
        client.close();
      }
    } catch (_) {
      return null;
    }
  }

  CommunityUploader({
    required this.sharing,
    this.participation,
    required this.gate,
    required this.tokens,
    required this.appMode,
    required this.supabaseUrl,
    required this.publishableKey,
    required this.clientVersion,
    http.Client? httpClient,
    Future<CommunityStore> Function()? openStore,
    @visibleForTesting
    Future<V3AppRuntime> Function(SharingStatusService, SyncSqlParticipation?)?
        openV3RuntimeForTest,
    Random? random,
    Future<bool> Function()? demoMode,
    DateTime Function()? now,
    Future<void> Function(Duration)? sleep,
    int Function()? monotonicMs,
    this.onProgress,
    this.requestBudget = runMaxRequests,
    this.bodyLimit = maxBodyBytes,
  }) : _httpClient = httpClient,
       _openStore = openStore ?? (() => CommunityStore.open()),
       _openV3RuntimeForTest = openV3RuntimeForTest,
       _random = random ?? Random.secure(),
       _demoMode = demoMode ?? (() async => false),
       _nowFn = now ?? (() => DateTime.now().toUtc()),
       _sleepFn =
           sleep ??
           ((d) => d > Duration.zero
               ? Future<void>.delayed(d)
               : Future<void>.value()),
       _monotonicFn = monotonicMs ?? _stopwatchMs;

  final SharingStatusService sharing;
  final SyncSqlParticipation? participation;
  final CommunityGateCheck gate;
  final CommunityTokenSource tokens;
  final CommunityAppModeSource appMode;
  final String supabaseUrl;
  final String publishableKey;
  final String clientVersion;
  final void Function(String message)? onProgress;
  final http.Client? _httpClient;
  final Future<CommunityStore> Function() _openStore;
  final Future<V3AppRuntime> Function(SharingStatusService, SyncSqlParticipation?)?
      _openV3RuntimeForTest;
  final Random _random;
  final Future<bool> Function() _demoMode;
  final DateTime Function() _nowFn;
  final Future<void> Function(Duration) _sleepFn;
  final int Function() _monotonicFn;

  /// 실행 예산(요청 수)·envelope 한도. 테스트가 줄여 본다(PC 는 모듈 상수를 바꿔 끼운다).
  final int requestBudget;
  final int bodyLimit;

  static final Stopwatch _clock = Stopwatch()..start();
  static int _stopwatchMs() => _clock.elapsedMilliseconds;

  // 같은 isolate 의 동시 호출은 진행 중 실행에 합류한다(다른 isolate 는 lease 가 막는다).
  static ({
    Future<UploadRunResult> result,
    int sequence,
    String trigger,
    UploadProgress progress,
  })? _active;
  static int _runSeq = 0; // 이 isolate 에서 시작한 실행 수(합류 판단용)

  DateTime _now() => _nowFn().toUtc();

  void _progress(String message) {
    try {
      onProgress?.call(message);
    } catch (_) {} // 로그 표시 실패가 영속 업로드를 막지 않게 한다.
  }

  String _backoffAt(int attempts, [int? hint]) {
    final seconds = policy.retryDelaySeconds(
      max(1, attempts),
      _random.nextDouble(),
      hint,
    );
    return isoUtc(_now().add(Duration(microseconds: (seconds * 1e6).round())));
  }

  // ── 공개 API ───────────────────────────────────────────────────────────────

  /// 업로드 1회 실행. 같은 isolate 의 동시 호출은 진행 중 실행에 합류한다. 합류한 호출이 manual/midnight/recovery/reshare 면
  /// 진행 중 실행이 끝난 뒤 자기 실행을 하고 그 결과를 돌려준다(enqueue 가 빠지지 않게, PC 와 같음).
  Future<UploadRunResult> requestCommunityUpload(String trigger) =>
      sharing.uploadFreshness == null || _active != null
      ? _traceUploadRequest(
          trigger,
          () => RuntimeDiagnostics.uploadFailureScope(
            () => _requestWhileSharing(trigger),
          ),
        )
      : drainFreshUpload(trigger);

  Future<UploadRunResult> _traceUploadRequest(
    String trigger,
    Future<UploadRunResult> Function() request,
  ) {
    if (RuntimeDiagnostics.currentUploadProgress != null) return request();
    return RuntimeDiagnostics.traceUploadRun(
      UploadProgress(now: _now),
      trigger,
      () async {
        final result = await request();
        result.recordDiagnostic();
        return result;
      },
    );
  }

  /// Called by the foreground controller or headless dispatch after its
  /// independent preparation. Each segment completes all resource cleanup
  /// before this coordinator can start a new status check.
  Future<UploadRunResult> drainFreshUpload(
    String trigger, {
    bool Function()? canContinue,
    Future<UploadRunResult> Function(Future<UploadRunResult> Function())?
    runSegment,
  }) => _traceUploadRequest(
    trigger,
    () => _drainFreshUpload(
      trigger,
      canContinue: canContinue,
      runSegment: runSegment,
    ),
  );

  Future<UploadRunResult> _drainFreshUpload(
    String trigger, {
    bool Function()? canContinue,
    Future<UploadRunResult> Function(Future<UploadRunResult> Function())?
    runSegment,
  }) async {
    if (sharing.uploadFreshness == null) return requestCommunityUpload(trigger);
    final slice = UploadSlice();
    var noProgress = 0;
    UploadRunResult finish(UploadRunResult result, {bool backOff = false}) {
      if (slice.progress == 0 && !backOff) return result;
      return UploadRunResult(
        runId: result.runId,
        result: result.result,
        counts: result.counts,
        errorCode: result.errorCode,
        requestIds: result.requestIds,
        nextAttemptAt: result.nextAttemptAt,
        retrySharingGate: result.retrySharingGate || backOff,
        madeV3Progress: result.madeV3Progress || slice.progress > 0,
        runIdKeyed: result.runIdKeyed,
      );
    }

    for (var segment = 0; ; segment++) {
      if (segment > 0 &&
          (!await slice.matches(await _openStore()) ||
              canContinue?.call() == false ||
              participation?.isLive == false)) {
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.preflight,
          code: 'context_mismatch',
        );
        return finish(const UploadRunResult(
          runId: '',
          result: 'blocked_gate',
          errorCode: 'context_mismatch',
          runIdKeyed: false,
        ));
      }
      final inherited =
          AuthExecutionContext.current != null ||
          CloudAvailability.operationWriteExecutor != null ||
          SharingStatusService.insideUploadLease;
      if (!inherited) {
        final SharingServerDecision readiness;
        try {
          readiness = await RuntimeDiagnostics.uploadStep(
            UploadStep.sharingCheck,
            sharing.ensureUploadEntry,
          );
        } on AuthFenceWait catch (error) {
          // 세그먼트 전환 사이에 메인 엔진이 lease를 잡으면 이 경로는 정상
          // 경합이다. 예외로 올리지 않고 다음 시도로 넘긴다(busy 판정 보존).
          if (error.code != 'busy_other_run') rethrow;
          return finish(
            UploadRunResult(
              runId: '',
              result: 'busy_other_run',
              errorCode: error.code,
              runIdKeyed: false,
            ),
          );
        }
        if (readiness != SharingServerDecision.allowed) {
          RuntimeDiagnostics.uploadStall(
            UploadStallPhase.sharingActive,
            code: 'sharing_not_allowed',
          );
          return finish(UploadRunResult(
            runId: '',
            result: 'blocked_gate',
            errorCode: 'sharing_not_allowed',
            runIdKeyed: false,
            retrySharingGate: readiness == SharingServerDecision.unknown,
          ));
        }
      }
      if (canContinue?.call() == false || participation?.isLive == false) {
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.preflight,
          code: 'busy_other_run',
        );
        return const UploadRunResult(
          runId: '',
          result: 'busy_other_run',
          runIdKeyed: false,
        );
      }
      final before = slice.progress;
      Future<UploadRunResult> run() => RuntimeDiagnostics.uploadFailureScope(
        () =>
            _requestWhileSharing(trigger, slice: slice, resuming: segment > 0),
      );
      UploadRunResult result;
      try {
        result = await (runSegment == null ? run() : runSegment(run));
      } on AuthFreshSharingRequired catch (error) {
        result = UploadRunResult(
          runId: '',
          result: 'more_pending',
          errorCode: error.code,
          runIdKeyed: false,
        );
      }
      if (result.errorCode != 'fresh_status_required' || inherited) {
        return finish(result);
      }
      if (slice.progress == before) {
        noProgress++;
      } else {
        noProgress = 0;
      }
      if (segment >= 4 ||
          noProgress >= 2 ||
          canContinue?.call() == false ||
          participation?.isLive == false) {
        return finish(result, backOff: noProgress >= 2);
      }
      await _sleepFn(minRequestInterval);
    }
  }

  Future<UploadRunResult> _requestWhileSharing(
    String trigger, {
    UploadSlice? slice,
    bool resuming = false,
  }) async {
    final SharingStatus status;
    try {
      status = await RuntimeDiagnostics.uploadStep(
        UploadStep.sharingCheck,
        sharing.check,
      );
    } on AuthFreshSharingRequired catch (error) {
      return UploadRunResult(
        runId: '',
        result: 'more_pending',
        errorCode: error.code,
        runIdKeyed: false,
      );
    } catch (error, trace) {
      if (error is AuthFenceWait && error.code == 'busy_other_run') {
        // 다른 실행이 lease를 잡은 정상 경합이다. 실패로 기록하지 않고
        // 다음 시도로 넘긴다.
        return UploadRunResult(
          runId: '',
          result: 'busy_other_run',
          errorCode: error.code,
          runIdKeyed: false,
        );
      }
      RuntimeDiagnostics.failureLocation(
        RuntimeDiagFailureStage.uploadPreflight,
        error,
        trace,
      );
      RuntimeDiagnostics.uploadStall(UploadStallPhase.sharingActive, error: error);
      rethrow;
    }
    if (!status.isSharingActive) {
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.sharingActive,
        code: 'sharing_not_allowed',
      );
      return UploadRunResult(
        runId: '',
        result: 'blocked_gate',
        errorCode: 'sharing_not_allowed',
        runIdKeyed: false,
        retrySharingGate: status.awaitingServer,
      );
    }
    final arrived = _runSeq; // 내가 도착하기 전까지 시작된 실행 수
    final waits = _enqueueTriggers.contains(trigger);
    if (waits) _waitingEnqueue[trigger] = (_waitingEnqueue[trigger] ?? 0) + 1;
    try {
      return await _requestCommunityUpload(trigger, arrived, slice, resuming);
    } finally {
      if (waits) _waitingEnqueue[trigger] = _waitingEnqueue[trigger]! - 1;
    }
  }

  /// 새 실행을 시작할 때: enqueue 가 필요한 호출이 기다리고 있으면 realtime 시작을 그 트리거로 올린다
  /// (realtime 이 연달아 먼저 시작해도 기다리는 manual/midnight/recovery 가 굶지 않는다 — PC `_effective_trigger` 와 같음).
  @visibleForTesting
  static String effectiveTrigger(String trigger) {
    if (_enqueueTriggers.contains(trigger) || trigger == 'reshare') {
      return trigger;
    }
    for (final waiting in const ['midnight', 'recovery', 'manual']) {
      if ((_waitingEnqueue[waiting] ?? 0) > 0) return waiting;
    }
    return trigger;
  }

  @visibleForTesting
  static final Map<String, int> waitingEnqueueForTest = _waitingEnqueue;
  static final Map<String, int> _waitingEnqueue = {};

  Future<UploadRunResult> _requestCommunityUpload(
    String trigger,
    int arrived,
    UploadSlice? slice,
    bool resuming,
  ) async {
    while (true) {
      final active = _active;
      if (active == null) break;
      if (resuming) {
        return const UploadRunResult(
          runId: '',
          result: 'busy_other_run',
          runIdKeyed: false,
        );
      }
      RuntimeDiagnostics.uploadJoined(UploadJoin.uploader, active.progress);
      final joined = await active.result;
      // enqueue 가 필요한 호출은 **내가 도착한 뒤 시작한** 실행의 결과만 자기 것으로 쓴다(자정 key 를 앞선 실행의 결과로 끝내지 않게).
      // manual/midnight/recovery 는 그 실행도 enqueue 해야 하고, reshare 는 이미 outbox 에 넣었으므로 뒤에 시작한 어느 실행이든 된다.
      // 앞선 실행이면 다시 돌아 새 실행을 시작하거나 뒤에 시작한 실행에 합류한다 — 재귀·무한 대기 없음(PC 와 같음).
      if (!_rerunTriggers.contains(trigger)) return joined;
      if (active.sequence > arrived &&
          (trigger == 'reshare' || _enqueueTriggers.contains(active.trigger))) {
        return joined;
      }
    }
    final progress = RuntimeDiagnostics.currentUploadProgress;
    if (progress == null) {
      // A detached request can outlive the trace it inherited while joining.
      return _traceUploadRequest(
        trigger,
        () => _requestCommunityUpload(trigger, arrived, slice, resuming),
      );
    }
    final effective = effectiveTrigger(trigger);
    final done = Completer<UploadRunResult>();
    _active = (
      result: done.future,
      sequence: ++_runSeq,
      trigger: effective,
      progress: progress,
    );
    done.complete(
      _runOwned(effective, slice).whenComplete(() {
        // The owner body has unwound and awaited resource cleanup before
        // handing off. Its age never authorizes a replacement.
        _active = null;
      }),
    );
    return done.future;
  }

  Future<UploadRunResult> _runOwned(String trigger, UploadSlice? slice) async {
    final step = RuntimeDiagnostics.uploadStep;
    // D26수정: work_log run_id는 실행마다 고유 id다. keyed 재사용은 native
    // recover가 과거 terminal로 active를 지워 interrupted를 소실시키므로 N1에서
    // 쓰지 않는다(native 변경 없음). W3 join은 work_log에 대해 unknown을
    // 받아들이고, uploader run 기록·envelope의 keyed id로 join한다.
    // Mutual exclusion은 실행별 고유 `leaseOwner`를 work_log 행보다 먼저
    // 획득해 보장한다. busy 실행은 work_log 행 없이 끝난다.
    // P2-B: keyed run id는 gate·context 확정 뒤 _runUpload 안에서 한 번만
    // 계산한다. 여기서 미리 만들면 gate 갱신 전 snapshot이 envelope에
    // 고정된다. busy 경로용 임시 id만 둔다.
    var runId = newUuidV4(_random);
    final leaseOwner = LeaseLiveness.system.mint();
    UploadRunResult result;
    // The early lease is released here as well as inside _runUpload: whichever
    // path finishes first wins, double release is harmless.
    CommunityStore? leasedStore;
    _UploadLeaseTicket? leaseTicket;
    var releaseReason = AdmissionTicketReason.normal;
    try {
      final earlyStore = await step(UploadStep.uploaderLease, _openStore);
      final acquired = await step(
        UploadStep.uploaderLease,
        () async {
          // Read the previous `upload` row inside the same transaction that
          // acquires it: a dead/expired takeover is observed atomically with
          // the acquisition and adds no extra write transaction (issue 100).
          AdmissionTicketReason? takeover;
          final ok = await earlyStore.transaction((tx) async {
            final prev = await earlyStore.leaseRow('upload', tx);
            if (prev != null) {
              final prevOwner = prev['owner'];
              if (prevOwner is String && prevOwner != leaseOwner) {
                final prevUntil = prev['until'];
                if (earlyStore.isLeaseOwnerDead(prevOwner)) {
                  takeover = AdmissionTicketReason.deadOwner;
                } else if (prevUntil is String &&
                    prevUntil.compareTo(isoUtc(_now())) <= 0) {
                  takeover = AdmissionTicketReason.expiredRow;
                }
              }
            }
            return earlyStore.acquireLease(
              'upload',
              leaseOwner,
              uploadLeaseDuration,
              executor: tx,
            );
          });
          if (ok) {
            final ticket = RuntimeDiagnostics.nextAdmissionTicket();
            if (takeover != null) {
              RuntimeDiagnostics.admissionTicket(
                AdmissionTicketStage.takeover,
                leaseKind: AdmissionLeaseKind.upload,
                holderKind: AdmissionHolderKind.uploader,
                ticket: ticket,
                reason: takeover!,
              );
            }
            RuntimeDiagnostics.admissionTicket(
              AdmissionTicketStage.acquired,
              leaseKind: AdmissionLeaseKind.upload,
              holderKind: AdmissionHolderKind.uploader,
              ticket: ticket,
            );
            leaseTicket = _UploadLeaseTicket(ticket);
          }
          return ok;
        },
      );
      if (!acquired) {
        RuntimeDiagnostics.admissionTicket(
          AdmissionTicketStage.refused,
          leaseKind: AdmissionLeaseKind.upload,
          holderKind: AdmissionHolderKind.uploader,
          reason: AdmissionTicketReason.busyLease,
        );
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.preflight,
          code: 'busy_other_run',
        );
        result = UploadRunResult(
          runId: runId,
          result: 'busy_other_run',
          runIdKeyed: false,
        );
      } else {
        leasedStore = earlyStore;
        // _runUpload이 gate 확정 뒤 resolve한 id·keyed 여부. 예외로 _runUpload이
        // 값을 못 돌려줄 때 failed 기록이 같은 id를 공유하게 한다.
        var resolvedRunId = runId;
        bool? resolvedKeyed;
        try {
          final workLog = UploadWorkLog();
          Future<UploadRunResult> run() => _runUpload(
            runId,
            trigger,
            leaseOwner,
            workLog: workLog,
            slice: slice,
            leaseTicket: leaseTicket,
            onResolved: (id, keyed) {
              resolvedRunId = id;
              resolvedKeyed = keyed;
            },
          );
          result = await step(
            UploadStep.uploaderRun,
            () => workLog.run<UploadRunResult>(
              () => sharing.uploadFreshness == null
                  ? run()
                  : SharingStatusService.withUploadLease(run),
              result: (r) => r.result == 'failed'
                  ? WorkResult.failed
                  : [
                      'sent',
                      'no_pending',
                      'server_superseded',
                    ].contains(r.result)
                  ? WorkResult.completed
                  : WorkResult.deferred,
              counts: (r) => WorkCounts(
                attempted: r.counts.entries
                    .where((entry) => entry.key != 'ownership_unconfirmed')
                    .fold(0, (a, entry) => a + entry.value),
                succeeded:
                    (r.counts['accepted'] ?? 0) +
                    (r.counts['stored'] ?? 0) +
                    (r.counts['duplicate'] ?? 0),
                failed: (r.counts['rejected'] ?? 0),
              ),
            ),
          );
        } on AuthFreshSharingRequired catch (error) {
          result = UploadRunResult(
            runId: resolvedRunId,
            result: 'more_pending',
            errorCode: error.code,
            runIdKeyed: resolvedKeyed ?? false,
          );
        } catch (e, trace) {
          final coalesced = e is AuthFenceWait && e.code == 'driver_Coalesced';
          if (!coalesced) {
            releaseReason = AdmissionTicketReason.exception;
            RuntimeDiagnostics.uploadRunException(e, trace);
          }
          RuntimeDiagnostics.failureLocation(
            RuntimeDiagFailureStage.upload,
            e,
            trace,
          );
          result = UploadRunResult(
            runId: resolvedRunId,
            result: coalesced ? 'busy_other_run' : 'failed',
            errorCode: coalesced ? e.code : e.runtimeType.toString(),
            runIdKeyed: resolvedKeyed ?? false,
          );
          try {
            await _recordRun(
              await _openStore(),
              trigger,
              isoUtc(_now()),
              result,
            );
          } catch (_) {}
        }
      }
    } catch (error, trace) {
      releaseReason = AdmissionTicketReason.exception;
      RuntimeDiagnostics.uploadRunException(error, trace);
      RuntimeDiagnostics.failureLocation(
        RuntimeDiagFailureStage.uploadPreflight,
        error,
        trace,
      );
      RuntimeDiagnostics.uploadStall(UploadStallPhase.preflight, error: error);
      result = UploadRunResult(
        runId: runId,
        result: 'failed',
        errorCode: 'internal',
        runIdKeyed: false,
      );
    } finally {
      final store = leasedStore;
      if (store != null) {
        try {
          await step(
            UploadStep.uploaderRelease,
            () => store.releaseLease('upload', leaseOwner),
          );
        } catch (error, trace) {
          // The work has already settled. Report release failure and leave
          // the persisted lease to govern admission of the next request.
          RuntimeDiagnostics.uploadRunException(error, trace);
          RuntimeDiagnostics.failureLocation(
            RuntimeDiagFailureStage.upload,
            error,
            trace,
          );
        }
      }
      // Exactly one close per ticket: the early release here or a renew loss
      // from inside _runUpload, whichever happens first.
      leaseTicket?.released(releaseReason);
    }
    return result;
  }

  /// 다음에 깨어날 시각: 신고별 가장 앞 대기 행의 next_retry_at 과 전송 제어 next_attempt_at 중 가장 이른 것.
  /// 전송 제어가 cooling_down 이면 그 시각 전에는 깨지 않는다. 보낼 것이 없으면 null.
  Future<DateTime?> nextDueAt() async {
    if (!await sharing.mayQueryServer()) return null;
    final store = await _openStore();
    final ctx = await store.activeContext();
    if (ctx == null) return null;
    if (await _isV3ActiveLocal(ctx)) {
      final auth = CommunityAuthService.instance;
      final owner = await auth.sessionUserId();
      if (owner == null ||
          await auth.sessionFingerprint() != ctx['contributor_fingerprint']) {
        return null;
      }
      final state = SqlV3State.readOnly(
        store.db,
        v3StateScope(
          owner: owner,
          dataset: ctx['dataset_key'],
          local: await store.localDatasetId(),
        ),
      );
      final now=DateTime.now().toUtc();
      final journalDue=await normalJournalNextDue(db:store.db,scope:ShareUploadScope(projectNamespace:projectNamespace(supabaseUrl),ownerId:owner,datasetKey:ctx['dataset_key'] as String,localDatasetId:await store.localDatasetId(),consentGrantId:ctx['consent_grant_id'] as String),context:ctx,now:now);
      final ownership = await OwnershipUploadGate.forStore(store);
      final applied = await ownership?.appliedView();
      final requestDue = await v3NextDue(state, now: now,
        ownershipRevision: applied?.accountControlRevision,
        ownershipScope: ownership == null ? null : {
          'origin': supabaseUrl, 'owner': ownership.owner,
          'login': ownership.loginInstance, 'db': ownership.dbNamespace,
        });
      return journalDue==null ? requestDue : requestDue==null || journalDue.isBefore(requestDue) ? journalDue : requestDue;
    }
    final (control, waitUntil, _) = await _controlGate(store, _scopes(ctx));
    if (control == 'cooldown') return waitUntil;
    // P2-A: 봉인 행은 legacy 다음 기상 계산에서도 제외한다.
    final sealed = await _sealedScopes(store);
    final sealedOuter = <Object?>[];
    final sealedInner = <Object?>[];
    final rows = await store.db.rawQuery(
      "SELECT MIN(COALESCE(o.next_retry_at, '')) AS due FROM source_journal j JOIN outbox o ON o.event_id=j.event_id"
      ' JOIN (SELECT j2.source_report_id AS rid, MIN(j2.source_revision) AS rev FROM source_journal j2'
      " JOIN outbox o2 ON o2.event_id=j2.event_id WHERE o2.state IN ('pending','retry_wait','in_flight','auth_required')"
      '${_ctxFilter.replaceAll('j.', 'j2.')}${_sealedExclusion(sealed, sealedInner, 'j2')} GROUP BY j2.source_report_id) f'
      ' ON f.rid=j.source_report_id AND f.rev=j.source_revision'
      " WHERE o.state IN ('pending','retry_wait','auth_required')$_ctxFilter${_sealedExclusion(sealed, sealedOuter, 'j')}",
      [..._ctxArgs(ctx), ...sealedInner, ..._ctxArgs(ctx), ...sealedOuter],
    );
    final value = rows.isEmpty ? null : rows.first['due'] as String?;
    if (value == null) return null;
    return value.isEmpty ? _now() : DateTime.tryParse(value)?.toUtc();
  }

  /// 지도 탭 패널용 상태.
  Future<UploadStatus> uploadStatus({
    bool Function()? isCancelled,
    bool includeAttestationIssue = false,
  }) async {
    void checkCancelled() => NormalUploadBacklogCancelled.check(isCancelled);
    Future<T> read<T>(UploadStep phase, Future<T> Function() action) async {
      checkCancelled();
      final result = await RuntimeDiagnostics.uploadStep(phase, action);
      checkCancelled();
      return result;
    }

    final store = await read(UploadStep.panelOpenStore, _openStore);
    final ctx = await read(UploadStep.panelContext, store.activeContext);
    final fingerprint = ctx?['contributor_fingerprint'];
    final v3Active = ctx != null &&
        await read(UploadStep.panelUploadLane, () => _isV3ActiveLocal(ctx));
    final last = await read(
      UploadStep.panelRun,
      () => store.db.rawQuery(
        'SELECT * FROM upload_runs ORDER BY started_at DESC LIMIT 1',
      ),
    );
    final states = {
      for (final s in [
        'pending',
        'retry_wait',
        'in_flight',
        'auth_required',
        'blocked',
        'dead_letter',
      ])
        s: 0,
    };
    final reasons = <String, int>{};
    String? oldest, nextRetry, lastAck, lastProjection;
    var quarantined = 0, stored = 0, published = 0;
    var lastAckUnknown = false;
    var storageUnconfirmed = 0, serverProcessing = 0;
    var unreadSources = 0;
    if (!v3Active && ctx != null && fingerprint != null) {
      // One latest saved, eligible report in the active account/consent/dataset
      // scope. Historical outbox rows remain evidence, never current failures.
      const panelFrom = latestUploadFrom;
      final args = <Object?>[
        await store.localDatasetId(),
        projectNamespace(supabaseUrl),
        ctx['dataset_key'],
        fingerprint,
        ctx['consent_grant_id'],
      ];
      checkCancelled();
      for (final row in await store.db.rawQuery(
        'SELECT o.state AS s, COUNT(*) AS n$panelFrom'
        ' AND j.ack_status IS NULL GROUP BY o.state',
        args,
      )) {
        if (row['s'] != null) states[row['s'] as String] = row['n'] as int;
      }
      checkCancelled();
      for (final row in await store.db.rawQuery(
        "SELECT COALESCE(j.blocked_reason, o.last_error_code, 'unknown') AS reason, COUNT(*) AS n"
        "$panelFrom AND j.ack_status IS NULL AND o.state IN ('blocked','dead_letter') GROUP BY reason",
        args,
      )) {
        reasons[row['reason'] as String] = row['n'] as int;
      }
      checkCancelled();
      final pendingRow = (await store.db.rawQuery(
        'SELECT MIN(j.captured_at) AS oldest, MIN(o.next_retry_at) AS next$panelFrom'
        " AND j.ack_status IS NULL AND o.state IN ('pending','retry_wait','in_flight','auth_required')",
        args,
      )).first;
      oldest = pendingRow['oldest'] as String?;
      nextRetry = pendingRow['next'] as String?;
      checkCancelled();
      final acked = (await store.db.rawQuery(
        "SELECT MAX(j.acked_at) AS last, SUM(j.ack_status='quarantined') AS q,"
        " SUM(j.ack_status IS NOT NULL) AS n,"
        " SUM(j.ack_status IS NOT NULL AND j.projection_status='published') AS p$panelFrom",
        args,
      )).first;
      lastAck = acked['last'] as String?;
      quarantined = (acked['q'] as int?) ?? 0;
      stored = (acked['n'] as int?) ?? 0;
      published = (acked['p'] as int?) ?? 0;
      checkCancelled();
      final projection = await store.db.rawQuery(
        'SELECT j.projection_status$panelFrom AND j.projection_status IS NOT NULL'
        ' ORDER BY j.acked_at DESC LIMIT 1',
        args,
      );
      lastProjection = projection.isEmpty
          ? null
          : projection.first['projection_status'] as String?;
      checkCancelled();
    }
    var controlState = 'ready';
    String? controlUntil, controlReason;
    if (ctx != null) {
      final (mode, until, reason) = await read(
        UploadStep.panelControl,
        () => _controlGate(store, _scopes(ctx), checkCancelled: checkCancelled),
      );
      if (mode == 'cooldown') {
        controlState = 'cooling_down';
        controlUntil = until == null ? null : isoUtc(until);
        controlReason = reason;
      } else if (mode == 'probe') {
        controlState = 'probing';
      }
    }
    // TODO: Load reshare candidates only when an explicit reshare UI returns.
    // Keep the internal API; ordinary status polling must not scan its history.
    String? lastRequest;
    if (last.isNotEmpty) {
      try {
        final ids =
            (jsonDecode(last.first['request_ids'] as String? ?? '[]') as List)
                .cast<Object?>();
        if (ids.isNotEmpty) {
          final id = '${ids.last}';
          lastRequest = id.length > 8 ? id.substring(0, 8) : id;
        }
      } catch (_) {}
    }
    final auth = CommunityAuthService.instance;
    final owner = await read(UploadStep.panelAccount, auth.sessionUserId);
    V3ActivePanelNumbers? v3;
    AttestationIssue? attestationIssue;
    // Use the same local lane decision as the upload scheduler. The first run
    // may already have committed ACKs before it publishes an outcome.
    if (v3Active) {
      final savedJson = await store.meta('v3_status:$fingerprint');
      checkCancelled();
      v3 = parseV3ActiveNumbers(savedJson: savedJson, activeCtx: ctx);
      final local = await store.localDatasetId();
      final backlog = await read(
        UploadStep.panelBacklog,
        () => readNormalUploadBacklog(
          db: store.db,
          namespace: projectNamespace(supabaseUrl),
          local: local,
          context: ctx,
          owner: owner,
          isCancelled: isCancelled,
        ),
      );
      states['pending'] = backlog.pending;
      states['blocked'] =
          backlog.blocked + backlog.unconfirmed + backlog.cannotSend;
      storageUnconfirmed = backlog.unconfirmed;
      serverProcessing = backlog.serverProcessing;
      stored = backlog.completed;
      published = backlog.published;
      lastAck = await read(
        UploadStep.panelLastStorage,
        () => readV3LastStorageConfirmation(
          store.db,
          owner: owner,
          local: local,
          context: ctx,
          isCancelled: isCancelled,
        ),
      );
      lastAckUnknown = lastAck == null && stored > 0;
      oldest = backlog.oldest;
      nextRetry = v3?.nextRetryAt;
      if (includeAttestationIssue &&
          backlog.pending > 0 &&
          owner != null &&
          normalContributor(owner) == fingerprint) {
        final authSession = await auth.uploadAttestationSessionIdentity();
        final scope = uploadAttestationIssueScope(
          origin: supabaseUrl,
          authSession: authSession,
          context: ctx,
          localDataset: local,
          dbIncarnation: await store.meta('db_incarnation'),
        );
        if (scope != null) {
          checkCancelled();
          final issue = await AttestationIssueStore.loadForUpload(owner, scope);
          if (issue != null &&
              authSession == await auth.uploadAttestationSessionIdentity()) {
            final currentContext = await store.activeContext();
            if (currentContext != null &&
                scope == uploadAttestationIssueScope(
                  origin: supabaseUrl,
                  authSession: authSession,
                  context: currentContext,
                  localDataset: await store.localDatasetId(),
                  dbIncarnation: await store.meta('db_incarnation'),
                )) {
              attestationIssue = issue;
            }
          }
        }
        checkCancelled();
      }
    }
    if (ctx != null) {
      // v3 lane 진단(P2-C): 소진된 원문 수를 읽히는 곳으로 올린다.
      // queue 표가 없거나(구 설치·정식 경로) scope이 다르면 0이다.
      try {
        final localId = await store.localDatasetId();
        checkCancelled();
        // 와일드카드는 접두사 1개만 쓰고, 값 부분의 LIKE 특수문자는 이스케이프한다.
        final tail = '${ctx['dataset_key']}/$localId'
            .replaceAll('\\', '\\\\')
            .replaceAll('%', '\\%')
            .replaceAll('_', '\\_');
        final like = '%/$tail';
        final rows = await read(UploadStep.panelUnread, () => store.db.rawQuery(
          "SELECT COUNT(DISTINCT source_id) n FROM v3_source_queue WHERE delivery='pending' AND source_state='unavailable_exhausted' AND scope LIKE ? ESCAPE '\\'",
          [like],
        ));
        unreadSources = (rows.single['n'] as int?) ?? 0;
      } on NormalUploadBacklogCancelled {
        rethrow;
      } catch (_) {
        unreadSources = 0;
      }
      checkCancelled();
    }
    var legacy = const LegacySummary();
    if (owner != null && ctx != null) {
      final local = await store.localDatasetId();
      checkCancelled();
      legacy = await read(
        UploadStep.panelLegacy,
        () => LegacyOutbox.summary(
          store.db,
          v3StateScope(owner: owner, dataset: ctx['dataset_key'], local: local),
        ),
      );
    }
    final controller = CommunityUploadController.instance;
    final scheduledAt = controller.scheduledAt;
    return UploadStatus(
      legacy: legacy,
      pending:
          states['pending']! + states['retry_wait']! + states['in_flight']!,
      blocked: states['blocked']!,
      storageUnconfirmed: storageUnconfirmed,
      deadLetter: states['dead_letter']!,
      lastResult: last.isEmpty ? null : last.first['result'] as String?,
      lastFinishedAt: last.isEmpty
          ? null
          : last.first['finished_at'] as String?,
      reshareCandidateCount: 0,
      lastProjection: lastProjection,
      states: states,
      blockedReasons: reasons,
      authRequired: states['auth_required']!,
      quarantined: quarantined,
      stored: stored,
      published: published,
      oldestUnsentAt: oldest,
      nextRetryAt: nextRetry,
      isV3: v3Active,
      receiptCheckAt: v3?.nextRetryAt,
      receiptWaitingCount: v3?.retryWait ?? 0,
      serverProcessing: serverProcessing,
      normalUploadRunning: controller.isRunning,
      normalNextRetryAt: v3Active
          ? (scheduledAt == null ? null : isoUtc(scheduledAt))
          : nextRetry,
      lastCentralAckAt: lastAck,
      lastCentralAckUnknown: lastAckUnknown,
      unreadSources: unreadSources,
      controlState: controlState,
      controlUntil: controlUntil,
      controlReason: controlReason,
      lastRequest: lastRequest,
      attestationIssue: attestationIssue,
    );
  }

  /// 재동의·takeover 뒤 사용자가 명시적으로 요청한 reshare.
  Future<UploadRunResult> requestReshare() async {
    if (!await sharing.isSharingActive()) return const UploadRunResult(runId:'',result:'blocked_gate',errorCode:'sharing_not_allowed',runIdKeyed:false);
    final store = await _openStore();
    if (await appMode() != AppMode.standalone || await _demoMode()) {
      return UploadRunResult(
        runId: newUuidV4(_random),
        result: 'blocked_gate',
        errorCode: 'client_mode',
        runIdKeyed: false,
      );
    }
    if (!await gate.requireFresh()) {
      return UploadRunResult(
        runId: newUuidV4(_random),
        result: _gateResult(gate.blockedState),
        errorCode: gate.blockedState ?? 'gate_not_fresh',
        runIdKeyed: false,
      );
    }
    final latest = await store.db.rawQuery('''
SELECT rl.source_report_id AS id FROM report_latest rl
JOIN source_journal j ON j.event_id = rl.event_id
WHERE j.blocked_reason IS NULL
ORDER BY rl.source_report_id
''');
    await verifyReshareSourceGrants(store, latest.map((row) => row['id'] as String));
    var issued = 0;
    for (final row in latest) {
      final id = await issueReshare(row['id'] as String, store: store);
      if (id != null) issued++;
    }
    if (issued == 0) {
      return UploadRunResult(
        runId: newUuidV4(_random),
        result: 'no_pending',
        counts: {'reshare_issued': 0},
        runIdKeyed: false,
      );
    }
    return requestCommunityUpload('reshare');
  }

  /// 삭제 성공 알림 뒤 (T5 카드가 호출).
  Future<void> onContributionsDeleted(DateTime deletedAt) async {
    final store = await _openStore();
    await _onDeleted(store, deletedAt);
  }

  // ── 실행 ───────────────────────────────────────────────────────────────────

  static String _gateResult(String? state) {
    if (state == 'writer_superseded' ||
        state == 'connection_superseded' ||
        state == 'invalidated:writer_superseded') {
      return 'writer_superseded';
    }
    final s = state ?? '';
    if (s.contains('consent') || s.contains('suspend')) return 'needs_consent';
    if (s.contains('kakao') || s.contains('session') || s.contains('auth')) {
      return 'needs_auth';
    }
    return 'blocked_gate';
  }

  Future<UploadRunResult> _runUpload(
    String runId,
    String trigger,
    String leaseOwner, {
    void Function(String runId, bool keyed)? onResolved,
    UploadWorkLog? workLog,
    UploadSlice? slice,
    _UploadLeaseTicket? leaseTicket,
  }) async {
    final store = await _openStore();
    final started = isoUtc(_now());
    final counts = {
      'sent': 0,
      'acked': 0,
      'dead': 0,
      'blocked': 0,
      'retry': 0,
      'quarantined': 0,
      'requests': 0,
    };
    final requestIds = <String>[];
    final state = _RunState();
    // P2-B: gate·context 확정 뒤 resolve를 시도하기 전까지는 null이다.
    // resolve를 시도했는데 keyed가 아니면 결과 코드에 표시한다.
    bool? resolvedKeyed;
    var preflight = true;

    Future<UploadRunResult> finish(
      String result, {
      bool retrySharingGate = false,
      bool madeV3Progress = false,
    }) async {
      if (preflight) {
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.preflight,
          code: state.errorCode ?? result,
        );
      }
      final out = UploadRunResult(
        runId: runId,
        result: result,
        counts: Map.of(counts),
        errorCode: state.errorCode,
        runIdKeyed: resolvedKeyed ?? false,
        requestIds: List.of(requestIds),
        nextAttemptAt: state.nextAttemptAt,
        retrySharingGate: retrySharingGate,
        madeV3Progress: madeV3Progress,
      );
      await _recordRun(store, trigger, started, out);
      _progress(
        '보냄 ${counts['sent']}건 · 서버에 저장된 것 ${counts['acked']}건 · 다시 시도할 것 ${counts['retry']}건 ($result)'
        '${state.errorCode == null ? '' : ' (${state.errorCode})'}',
      );
      return out;
    }

    if (await appMode() != AppMode.standalone || await _demoMode()) {
      state.errorCode = 'client_mode'; // 폰이 writer 가 아니다(Client·데모) — 기록하지 않는다
      RuntimeDiagnostics.uploadStall(UploadStallPhase.preflight, code: 'client_mode');
      return UploadRunResult(
        runId: runId,
        result: 'blocked_gate',
        errorCode: state.errorCode,
        runIdKeyed: false,
      );
    }
    // 삭제 뒤 로컬 차단이 끝나기 전에는 아무것도 보내지 않는다(Sol H-03, PC 와 같음).
    if (await deletionCleanupPending(store: store)) {
      state.errorCode = 'deletion_cleanup_pending';
      return finish('blocked_gate');
    }
    // 필수 버전 잠금(CLIENT-RULES 6절): 업데이트 전에는 보내지 않는다(행은 그대로 남는다).
    if ((await UpdateRequirement.load()).locked) {
      state.errorCode = 'update_required';
      return finish('blocked_gate');
    }
    // 업로드 일시 중지(5절): 중지 동안 업로드 시도 0회. 재개 확인은 status(주기·재개 시각 1회)가 한다.
    final pause = await UploadPause.read(store);
    if (pause != null) {
      final now = _now();
      final wake = pause.wakeAt;
      final nowSeconds = now.toUtc().millisecondsSinceEpoch ~/ 1000;
      // D4: 재개 시각(+지터)이 지났는데 아직 중지로 남아 있으면 status 를 한 번 불러 본다. 풀렸으면 그대로 이어서 올린다.
      final overdue = wake != null && wake <= nowSeconds;
      if (!overdue || !await UploadPause.probeResume(store, now: now)) {
        state.errorCode = 'maintenance';
        // 지난 시각은 돌려주지 않는다 — 확인을 못 했으면 다음 시도는 지금 + 60초 이상(지연 0 반복 금지).
        state.nextAttemptAt = wake == null
            ? null
            : isoUtc(
                overdue
                    ? now.toUtc().add(UploadPause.probeGap)
                    : DateTime.fromMillisecondsSinceEpoch(
                        wake * 1000,
                        isUtc: true,
                      ),
              );
        return finish('cooldown');
      }
    }
    if (await CloudAvailability.shared?.coolingDown() ?? false) {
      state.errorCode = 'cloud_cooldown';
      state.nextAttemptAt = CloudAvailability.shared!.nextAttemptAt
          ?.toUtc()
          .toIso8601String();
      return finish('cooldown');
    }
    if (!await gate.requireFresh()) {
      final blocked = gate.blockedState;
      state.errorCode = blocked ?? 'gate_not_fresh';
      final result = _gateResult(blocked);
      return finish(
        result,
        retrySharingGate:
            result == 'blocked_gate' &&
            sharingDecisionForBlockedGate(blocked) ==
                SharingServerDecision.unknown &&
            !confirmedAccessDenial(blocked ?? ''),
      );
    }
    final ctx = await store.activeContext();
    if (ctx == null ||
        (gate is CommunityScopeFence &&
            (gate as CommunityScopeFence).contributorFingerprint !=
                ctx['contributor_fingerprint'])) {
      return finish('needs_auth');
    }
    if (gate is CommunityGenerationFence) {
      ctx['_gateGeneration'] = (gate as CommunityGenerationFence).generation;
    }
    if (slice != null && !await slice.matches(store, capture: true)) {
      state.errorCode = 'context_mismatch';
      return finish('blocked_gate');
    }
    final epoch = ctx['writer_epoch'];
    if (epoch is! int || epoch < 1) {
      state.errorCode = 'writer_epoch_missing'; // 지어낸 epoch 로 보내지 않는다
      return finish('blocked_gate');
    }
    // P2-B: keyed id는 gate·context·owner 검증이 끝난 이 scope에서 한 번만
    // 계산한다. gate 전 snapshot과 gate 후 snapshot을 혼용하지 않으며,
    // 이 runId를 uploader 결과·envelope가 공유한다. dataset·owner가 없어
    // keyed를 만들 수 없으면 임의 UUID를 쓰되 결과 코드에 표시한다.
    // 누적 P2-A: id와 함께 전체 scope snapshot을 고정한다. 광고 조회 await
    // 동안 local이 회전해도 고정 id와 새로 읽은 scope를 섞지 않고, 진입·전송
    // fence에서 대조해 중단한다.
    var keyed = false;
    UploadRunSnapshot? runSnapshot;
    // M4c: work_log 상관에 쓸 로그인 identity를 snapshot과 같은 시점에 고정한다.
    // owner가 snapshot owner와 다르면 keyed work_log를 시작하지 않는다.
    ({String owner, String loginEpoch})? pinnedIdentity;
    try {
      final resolveOwner =
          await CommunityAuthService.instance.sessionUserId();
      if (ctx['dataset_key'] is String && resolveOwner != null) {
        runSnapshot = await resolveUploadRunSnapshot(
            store: store, context: ctx, owner: resolveOwner);
        runId = runSnapshot.runId;
        keyed = true;
        // WorkLog.begin과 같은 규칙: 보안 저장소 준비 전에는 identity가 없다.
        final identity = await SecureStorageMigration.isDone()
            ? await CommunityAuthService.instance.workLogIdentity()
            : null;
        if (identity != null && identity.owner == resolveOwner) {
          pinnedIdentity = identity;
        }
      }
    } catch (_) {
      runSnapshot = null;
    }
    resolvedKeyed = keyed;
    onResolved?.call(runId, keyed);
    final scopes = _scopes(ctx);
    final (control, waitUntil, lastError) = await _controlGate(store, scopes);
    if (control == 'cooldown') {
      state.errorCode = lastError;
      state.nextAttemptAt = waitUntil == null ? null : isoUtc(waitUntil);
      return finish('cooldown');
    }
    // P1-A: lease owner is the unique per-execution id passed in, not the
    // keyed run id. Same-owner re-acquire always succeeds; a different live
    // owner means another execution is running.
    final owner = leaseOwner;
    if (!await store.acquireLease(
      'upload',
      owner,
      uploadLeaseDuration,
    )) {
      return finish('busy_other_run');
    }
    preflight = false;
    V3Activation activation;
    try {
      activation = await _resolveV3Activation(ctx);
    } on V3Failure catch (e) {
      RuntimeDiagnostics.uploadStall(UploadStallPhase.v3Admission, error: e);
      // Sticky-active but unusable advertisement (D23): retry, never legacy.
      state.errorCode = e.code;
      if (e.code == 'writer_superseded') {
        await UserActionNotifier.setWriterSuperseded(true);
        gate.invalidate(e.code);
        return finish('writer_superseded');
      }
      if (e.retryable) state.nextAttemptAt = isoUtc(_now().add(e.retryAfter));
      return finish(e.retryable ? 'cooldown' : 'blocked_gate');
    }
    if (activation == V3Activation.v3 &&
        gate is BackgroundUploadGateCheck &&
        !await (gate as BackgroundUploadGateCheck).permitsV3()) {
      state.errorCode = 'fresh_status_required';
      RuntimeDiagnostics.uploadStall(
        UploadStallPhase.v3Admission,
        code: 'fresh_status_required',
      );
      return finish('cooldown');
    }
    if (activation == V3Activation.v3) {
      // 누적 P2-A 진입 fence: 광고 조회 await 동안 local이 회전했으면 고정
      // id(L1)와 새 scope(L2)를 섞지 않고 이 실행을 중단한다. 다음 실행이
      // 새 scope의 id로 다시 시작한다. runtime 진입·전송 fence가 2차로
      // 같은 snapshot을 대조한다.
      if (keyed && runSnapshot != null) {
        try {
          final snapshot = runSnapshot;
          final liveLocal = await store.localDatasetId();
          final liveCtx = await store.activeContext();
          final liveOwner =
              await CommunityAuthService.instance.sessionUserId();
          if (!snapshot.matches(
              owner: liveOwner, context: liveCtx, local: liveLocal)) {
            state.errorCode = 'context_mismatch';
            RuntimeDiagnostics.uploadStall(
              UploadStallPhase.v3Admission,
              code: 'context_mismatch',
            );
            return await finish('blocked_gate');
          }
        } catch (_) {}
      }
      // M4c: keyed work_log는 진입 fence를 통과한 직후, 세션 발급·ingest 전에
      // 시작한다. K는 위에서 고정한 snapshot.runId 하나다. 로그인 identity가
      // 바뀌었으면 시작하지 않고 중단한다(같은 실행을 새 K로 갈아 끼우지 않음).
      final pinned = pinnedIdentity;
      final snapshotForLog = runSnapshot;
      if (workLog != null &&
          slice?.keyedLogEntered != true &&
          keyed &&
          snapshotForLog != null &&
          pinned != null) {
        final entered = await workLog.enterKeyed(
          runId: runId,
          snapshotOwner: snapshotForLog.owner,
          pinned: pinned,
          // 비동기 경계마다: 고정 snapshot 범위(owner·context·local)와 lease.
          stillValid: () async {
            try {
              final liveOwner =
                  await CommunityAuthService.instance.sessionUserId();
              final liveCtx = await store.activeContext();
              final liveLocal = await store.localDatasetId();
              if (!snapshotForLog.matches(
                  owner: liveOwner, context: liveCtx, local: liveLocal)) {
                return false;
              }
              final renewed = await store.renewLease(
                'upload',
                owner,
                uploadLeaseDuration,
              );
              if (!renewed) leaseTicket?.renewLost();
              return renewed;
            } catch (_) {
              return false;
            }
          },
        );
        if (!entered) {
          state.errorCode = 'context_mismatch';
          RuntimeDiagnostics.uploadStall(
            UploadStallPhase.v3Admission,
            code: 'context_mismatch',
          );
          return await finish('blocked_gate');
        }
        slice?.keyedLogEntered = true;
      }
      V3AppRuntime? runtime;
      var phase = UploadStallPhase.v3Admission;
      try {
        final beforeProgress = slice?.progress;
        final Map<String, int> outcome;
        final runtimeHook = v3RuntimeUploadForTest;
        if (runtimeHook != null) {
          phase = UploadStallPhase.v3Execution;
          outcome = await runtimeHook(ctx, trigger, owner, runId, runSnapshot);
        } else {
          runtime = await (_openV3RuntimeForTest?.call(sharing, participation) ??
              V3AppRuntime.open(sharing: sharing, participation: participation));
          // open()은 호출 시점의 새 identity를 잡는다. keyed work_log를 시작한
          // 실행이라면 그 identity가 고정한 것과 같아야 한다(다르면 중단).
          if (pinned != null &&
              (runtime.identity.owner != pinned.owner ||
                  runtime.identity.loginEpoch != pinned.loginEpoch)) {
            RuntimeDiagnostics.uploadStall(
              UploadStallPhase.v3Admission,
              code: 'context_mismatch',
            );
            throw const V3Failure('context_mismatch', retryable: false);
          }
          phase = UploadStallPhase.v3Execution;
          outcome = await runtime.upload(
            ctx,
            clientVersion,
            trigger,
            ownsLease: () async {
              final renewed = await store.renewLease(
                'upload',
                owner,
                uploadLeaseDuration,
              );
              if (!renewed) leaseTicket?.renewLost();
              return renewed;
            },
            leaseOwner: owner,
            fixedRunId: runId,
            fixedRunScope: runSnapshot,
            slice: slice,
          );
        }
        counts['sent'] = outcome['sent']!;
        counts['acked'] = outcome['acked']!;
        final superseded = outcome['superseded'] ?? 0;
        final unconfirmed = outcome['ownership_unconfirmed'] ?? 0;
        if (unconfirmed > 0) counts['ownership_unconfirmed'] = unconfirmed;
        if (superseded > 0) counts['superseded'] = superseded;
        counts['blocked'] = outcome['blocked']!;
        final schemaRejected = outcome['schema_rejected'] ?? 0;
        if (schemaRejected > 0) {
          counts['quarantined'] = schemaRejected;
          state.errorCode = 'schema_invalid';
        }
        counts['receipt_waiting'] = outcome['waiting']!;
        counts['published'] = outcome['published']!;
        counts['not_public'] = outcome['not_public']!;
        // 최근 확인 시각은 저장 건수와 같은 v3 outcome JSON에 둔다.
        // 새로 받은 ACK가 없으면 이전 시각을 유지한다.
        final v3key = 'v3_status:${ctx['contributor_fingerprint']}';
        final advanced = slice == null
            ? outcome['acked']! > 0
            : slice.progress != beforeProgress;
        final prior = parseV3ActiveNumbers(
          savedJson: await store.meta(v3key),
          activeCtx: ctx,
        );
        await store.setMeta(
          v3key,
          jsonEncode({
            'context': ctx,
            'counts': outcome,
            'acked_at': outcome['acked']! > 0 && advanced
                ? isoUtc(_now())
                : prior?.ackedAt,
            'next_retry_at': outcome['waiting']! > 0
                ? isoUtc(_now().add(const Duration(minutes: 15)))
                : null,
          }),
        );
        _progress(
          '서버가 받은 ${outcome['acked']}건 · 저장 확인 중 ${outcome['waiting']}건 · 지도에 나옴 ${outcome['published']}건 · 지도에 안 나옴 ${outcome['not_public']}건'
          '${superseded > 0 ? ' · 더 최신 자료가 있어 건너뜀 $superseded건' : ''}'
          '${unconfirmed > 0 ? ' · 저장 여부 확인 필요 $unconfirmed건' : ''}',
        );
        if (outcome['yielded_for_fresh_status'] == 1) {
          state.errorCode = 'fresh_status_required';
          return await finish('more_pending', madeV3Progress: advanced);
        }
        if (outcome['ownership_blocked'] == 1) {
          state.errorCode = 'ownership_blocked';
          return await finish('ownership_blocked');
        }
        return await finish(
          outcome['waiting']! > 0 || outcome['blocked']! > 0
              ? 'partial'
              : outcome['acked'] == 0 && superseded > 0
              ? 'server_superseded'
              : outcome['acked'] == 0 && unconfirmed > 0
              ? 'ownership_unconfirmed'
              // 보낸 것도 저장된 것도 없는 정상 종료는 '서버에 저장됨'(sent)이 아니라
              // 보낼 자료가 없었던 것이다(no_pending).
              : outcome['sent'] == 0 && outcome['acked'] == 0 && schemaRejected == 0
              ? 'no_pending'
              : 'sent',
          madeV3Progress: advanced,
        );
      } on AuthFreshSharingRequired catch (error) {
        // The upload's real native unit has settled. Wake the normal lane,
        // whose next run checks the gate before entering another unit.
        state.errorCode = error.code;
        RuntimeDiagnostics.uploadStall(UploadStallPhase.v3Admission, error: error);
        return await finish('more_pending');
      } on SharingStatusUnknown catch (error) {
        state.errorCode = error.code;
        RuntimeDiagnostics.uploadStall(phase, error: error);
        return await finish('blocked_gate', retrySharingGate: true);
      } on InvalidV3UploadTrigger {
        state.errorCode = InvalidV3UploadTrigger.code;
        RuntimeDiagnostics.uploadStall(
          UploadStallPhase.preflight,
          code: InvalidV3UploadTrigger.code,
        );
        return await finish('blocked_gate');
      } on SyncAdmissionDenied catch (error) {
        final ownership = error.reason == SyncAdmissionReason.ownershipBlocked;
        if (ownership) {
          state.errorCode = 'ownership_blocked';
          RuntimeDiagnostics.uploadStall(
            phase,
            code: state.errorCode,
            error: error,
          );
          return await finish('ownership_blocked');
        }
        final rejection = await store.meta('access_explicit_denial_v1');
        final undecided =
            rejection != null && unconfirmedAccessDenial(rejection);
        state.errorCode = undecided
            ? 'sharing_status_unknown'
            : 'sharing_not_allowed';
        RuntimeDiagnostics.uploadStall(
          phase,
          code: state.errorCode,
          error: error,
        );
        return await finish('blocked_gate', retrySharingGate: undecided);
      } on V3Failure catch (e) {
        RuntimeDiagnostics.uploadStall(phase, error: e);
        state.errorCode = e.reason ?? e.code;
        if (e.code == 'writer_superseded') {
          await UserActionNotifier.setWriterSuperseded(true);
          gate.invalidate(e.code);
          return await finish('writer_superseded');
        }
        if (e.code == 'ownership_blocked' && e.queueHold) {
          switch (e.reason) {
            case 'ownership_snapshot_pending':
            case 'ownership_refresh_pending':
            case 'ownership_snapshot_expired':
              state.nextAttemptAt = isoUtc(_now().add(e.retryAfter));
              return await finish('cooldown');
            default:
              return await finish('ownership_blocked');
          }
        }
        if (e.retryable) state.nextAttemptAt = isoUtc(_now().add(e.retryAfter));
        return await finish(e.retryable ? 'cooldown' : 'blocked_gate');
      } catch (error) {
        RuntimeDiagnostics.uploadStall(phase, error: error);
        rethrow;
      } finally {
        runtime?.client.close();
        await store.releaseLease('upload', owner);
      }
    }
    final ownership = await OwnershipUploadGate.forStore(store);
    if ((await ownership?.read())?.blocked == true) {
      state.errorCode = 'ownership_blocked';
      return finish('ownership_blocked');
    }
    final client = CommunityIngestClient(
      supabaseUrl: supabaseUrl,
      publishableKey: publishableKey,
      httpClient: _httpClient,
      clientVersion: clientVersion,
    );
    try {
      // P2-A: 이전 봉인 scope의 legacy outbox는 이 실행의 legacy 복구·정리·
      // 선택에서 제외한다. 새 dataset은 미활성으로 시작해도 봉인 행은 그대로다.
      final sealed = await _sealedScopes(store);

      final sealedArgs = <Object?>[];
      final sealedOutbox = _sealedOutboxExclusion(sealed, sealedArgs);
      final now = isoUtc(_now());
      // 죽은 실행이 남긴 in_flight(만료·빈 lease)만 되돌린다 — attempt 는 그대로
      await store.db.rawUpdate(
        "UPDATE outbox SET state='retry_wait', next_retry_at=?, lease_owner=NULL, lease_until=NULL"
        " WHERE state='in_flight' AND (lease_until IS NULL OR lease_until < ?)"
        '$sealedOutbox',
        [now, now, ...sealedArgs],
      );
      // 잔여 status_correction 은 보내지 않는다(PC 와 같음).
      try {
        counts['blocked'] = counts['blocked']! +
            await blockSupersededCorrections(
                store: store, exclude: sealed);
      } catch (_) {}
      if (trigger == 'manual' ||
          trigger == 'midnight' ||
          trigger == 'recovery') {
        try {
          await _enqueueUnacked(store, trigger, sealed);
        } catch (_) {}
      }
      final probing = control == 'probe';
      if (probing) await _controlProbing(store, scopes);
      return await _drain(
        store,
        client,
        owner,
        trigger,
        ctx,
        scopes,
        probing,
        counts,
        requestIds,
        state,
        finish,
        sealed,
        leaseTicket,
      );
    } finally {
      client.close();
      try {
        await store.releaseLease('upload', owner);
      } catch (_) {}
    }
  }

  Future<UploadRunResult> _drain(
    CommunityStore store,
    CommunityIngestClient client,
    String owner,
    String trigger,
    Map<String, Object?> ctx,
    Map<String, String> scopes,
    bool probing,
    Map<String, int> counts,
    List<String> requestIds,
    _RunState state,
    Future<UploadRunResult> Function(String) finish,
    // P2-A: 봉인 scope의 legacy outbox 제외 집합(호출자가 lease 안에서 확정).
    SealedScopes sealed,
    _UploadLeaseTicket? leaseTicket,
  ) async {
    final started = _monotonicFn();
    final run = _Drain(owner);
    final tried = <String>{}; // 이번 실행에서 결과가 정해진 행(다시 고르지 않음)
    var refreshed = false;
    var hadProblem = false;
    var budgetHit = false;
    int? lastRequestAt;
    while (true) {
      if (counts['requests']! >= requestBudget ||
          _monotonicFn() - started >= runMaxDuration.inMilliseconds) {
        budgetHit = true; // 남은 것은 앱 제어기가 곧바로 이어서(요청 간격은 다음 실행도 지킨다)
        break;
      }
      if (!await _sameScope(store, ctx)) {
        state.errorCode = 'scope_changed';
        return finish('blocked_gate');
      }
      List<_Row> batch;
      if (run.queue.isNotEmpty) {
        batch = run.queue.removeAt(0);
      } else {
        final rows = await _frontRows(
          store,
          ctx,
          isoUtc(_now()),
          pageRows,
          tried,
          sealed,
        );
        if (rows.isEmpty) break;
        final single = probing || run.singleNext;
        final parked = <String>[];
        final (built, oversize) = await _buildBatch(
          store,
          rows,
          ctx,
          trigger,
          single ? 1 : maxEventsPerRequest,
          parked: parked,
        );
        batch = built;
        tried.addAll(parked);
        if (oversize.isNotEmpty) {
          for (final row in oversize) {
            await _deadLetter(store, [row], row.reason!);
            tried.add(row.eventId);
          }
          counts['dead'] = counts['dead']! + oversize.length;
          hadProblem = true;
        }
        if (batch.isEmpty) {
          // Parked v2 rows (waiting for v2) do not end the run: the next front row may be a v1 row.
          if (oversize.isNotEmpty || parked.isNotEmpty) continue;
          break;
        }
      }
      if (lastRequestAt != null) {
        final wait =
            minRequestInterval.inMilliseconds -
            (_monotonicFn() - lastRequestAt);
        if (wait > 0) await _sleepFn(Duration(milliseconds: wait));
      }
      if (!await store.renewLease('upload', owner, uploadLeaseDuration)) {
        leaseTicket?.renewLost();
        state.errorCode = 'lease_lost'; // 요청 직전 heartbeat — 소유권을 잃었으면 보내지 않는다
        await _holdSuspects(store, run, state);
        return finish('busy_other_run');
      }
      var (sent, interp) = await _send(
        store,
        client,
        owner,
        batch,
        ctx,
        trigger,
        counts,
        requestIds,
      );
      lastRequestAt = _monotonicFn();
      if (interp.kind == 'error' &&
          interp.errorClass == 'auth_required' &&
          sent.httpStatus == 401 &&
          !refreshed &&
          sent.token != null) {
        refreshed = true;
        final rejected = sent.token!;
        final t = await tokens.getAccessTokenResult(rejected: rejected);
        final token = t.accessToken;
        if (t.status == CommunityTokenStatus.ok &&
            token != null &&
            token.isNotEmpty &&
            token != rejected) {
          // 재전송도 새 요청이다: 요청 간격을 지킨 뒤 요청 직전에 소유권 heartbeat
          final wait =
              minRequestInterval.inMilliseconds -
              (_monotonicFn() - lastRequestAt);
          if (wait > 0) await _sleepFn(Duration(milliseconds: wait));
          if (!await store.renewLease('upload', owner, uploadLeaseDuration)) {
            leaseTicket?.renewLost();
            // 아직 내 것인 행만 되돌린다
            await store.transaction(
              (tx) =>
                  _retryRows(tx, batch, 'lease_lost', null, null, owner: owner),
            );
            state.errorCode = 'lease_lost';
            await _holdSuspects(store, run, state);
            return finish('busy_other_run');
          }
          (sent, interp) = await _send(
            store,
            client,
            owner,
            batch,
            ctx,
            trigger,
            counts,
            requestIds,
            token: token,
          );
          lastRequestAt = _monotonicFn();
        } else if (t.status == CommunityTokenStatus.temporarilyUnavailable) {
          interp = policy.errorOf('offline', null, code: 'auth_unavailable');
        } else {
          interp = policy.errorOf('auth_required', 401, code: 'auth_required');
        }
      }
      if (!await _sameScope(store, ctx)) {
        state.errorCode = 'context_changed';
        return finish('blocked_gate');
      }
      if (interp.code == 'ownership_blocked' && sent.notSent) {
        state.errorCode = 'ownership_blocked';
        await _holdSuspects(store, run, state);
        return finish('ownership_blocked');
      }
      for (final row in batch) {
        tried.add(row.eventId);
      }
      if (interp.kind == 'ack') {
        await _applyAck(store, batch, interp, counts, ctx);
        _progress(
          '보내는 중: 보냄 ${counts['sent']}건 · 서버에 저장된 것 ${counts['acked']}건 · 다시 시도할 것 ${counts['retry']}건',
        );
        for (final scope in scopes.values) {
          await _controlMark(store, scope, ready: true);
        }
        probing = false;
        run.succeeded = true;
        run.singleNext = false;
        if (run.suspects.isNotEmpty) {
          // 같은 envelope 로 다른 이벤트가 저장됐다 → 앞서 거절된 단건은 그 이벤트 문제
          for (final (row, code) in run.suspects) {
            await _deadLetter(store, [row], code);
          }
          counts['dead'] = counts['dead']! + run.suspects.length;
          run.suspects.clear();
        }
        if (interp.missing.isNotEmpty ||
            counts['dead']! > 0 ||
            counts['blocked']! > 0) {
          hadProblem = true;
        }
        continue;
      }
      final outcome = await _applyError(
        store,
        batch,
        interp,
        scopes,
        counts,
        state,
        run,
      );
      _progress(
        '보내는 중: 보냄 ${counts['sent']}건 · 서버에 저장된 것 ${counts['acked']}건 · 다시 시도할 것 ${counts['retry']}건'
        '${state.errorCode == null ? '' : ' (${state.errorCode})'}',
      );
      if (outcome == 'continue') {
        continue; // 이분·대조는 문제가 아니다 — 최종 결과는 격리·차단·재시도 집계로 정한다
      }
      await _holdSuspects(store, run, state);
      return finish(outcome);
    }
    if (run.suspects.isNotEmpty) {
      // 대조할 다른 이벤트가 없었다 — 원인을 모르므로 버리지 않고 보류
      await _holdSuspects(store, run, state);
      return finish('failed');
    }
    if (counts['requests'] == 0 && counts['dead'] == 0) {
      return finish(
        await _sendableCount(store, ctx, sealed) > 0 ? 'not_due' : 'no_pending',
      );
    }
    final remaining = await _sendableCount(store, ctx, sealed);
    if (remaining > 0 &&
        (budgetHit ||
            (await _frontRows(
              store,
              ctx,
              isoUtc(_now()),
              1,
              const {},
              sealed,
            )).isNotEmpty)) {
      return finish('more_pending'); // 자정 key 를 끝났다고 적지 않는다
    }
    if (hadProblem ||
        counts['retry']! > 0 ||
        counts['dead']! > 0 ||
        counts['blocked']! > 0) {
      return finish('partial');
    }
    return finish(remaining == 0 ? 'sent' : 'not_due');
  }

  /// 실제 HTTP 요청 1회. 요청 전 토큰 확보(실패면 보내지 않음·attempt 미집계) → in_flight+attempt → 전송.
  Future<(_Sent, policy.Interpretation)> _send(
    CommunityStore store,
    CommunityIngestClient client,
    String owner,
    List<_Row> batch,
    Map<String, Object?> ctx,
    String trigger,
    Map<String, int> counts,
    List<String> requestIds, {
    String? token,
  }) async {
    if (token == null) {
      CommunityTokenResult t;
      try {
        t = await tokens.getAccessTokenResult();
      } catch (_) {
        t = const CommunityTokenResult(
          CommunityTokenStatus.temporarilyUnavailable,
        );
      }
      if (t.status != CommunityTokenStatus.ok ||
          (t.accessToken ?? '').isEmpty) {
        final offline = t.status == CommunityTokenStatus.temporarilyUnavailable;
        return (
          const _Sent(notSent: true),
          policy.errorOf(
            offline ? 'offline' : 'auth_required',
            null,
            code: offline
                ? 'auth_unavailable'
                : (t.status == CommunityTokenStatus.notConfigured
                      ? 'community_unconfigured'
                      : 'auth_required'),
          ),
        );
      }
      token = t.accessToken!;
    }
    if (batch.any((r) => r.data['enqueued_trigger'] == 'raw_backfill')) {
      trigger = 'raw_backfill';
    }
    final envelope = _envelope(ctx, trigger, [
      for (final row in batch) row.event!,
    ]);
    var body = utf8.encode(jsonEncode(envelope));
    if (body.length > (envelope['protocol'] == 2 ? 1024 * 1024 : bodyLimit)) {
      return (
        const _Sent(notSent: true),
        policy.errorOf('request_too_large', null, code: 'payload_too_large'),
      );
    }
    final ownership = await OwnershipUploadGate.forStore(
      store,
      current: () => _sameScope(store, ctx),
    );
    if (ownership == null && gate is BackgroundUploadGateCheck &&
        await (gate as BackgroundUploadGateCheck).allowStatusFailure()) {
      return (const _Sent(notSent: true), policy.errorOf('server_busy', null,
        code: 'ownership_context_unavailable', hint: 60));
    }
    final evidence = AccessEvidence(store, await SharedPreferences.getInstance());
    final statusAttempt = await evidence.begin();
    var statusAnswered = false;
    try {
      if (ownership != null) {
        final accounts = CommunityAccountClient(
          statusReads: StatusReadCache.shared,
          supabaseUrl: supabaseUrl,
          publishableKey: publishableKey,
          client: _httpClient,
        );
        final access = token;
        final status = await accounts.status(
          accessToken: access,
          connectionId: ctx['connection_id'] as String?,
        );
        statusAnswered = true;
        await ownership.acceptStatus(
          status.raw,
          () => accounts.ownershipSnapshot(accessToken: access),
        );
        await ownership.requireAllowed();
      }
    } on OwnershipUploadHold {
      return (
        const _Sent(notSent: true),
        policy.errorOf('server_busy', 403, code: 'ownership_blocked', hint: 60),
      );
    } on FormatException {
      return (
        const _Sent(notSent: true),
        policy.errorOf(
          'server_busy',
          null,
          code: 'ownership_control_unavailable',
          hint: 60,
        ),
      );
    } on CommunityAccountError catch (error) {
      if (error.isAuth || error.httpStatus == 403) gate.invalidate(error.code);
      if (error.serviceUnavailable && !statusAnswered) {
        await evidence.markStatusUnknown(
          statusAttempt, probeWait: error.code == 'cloud_cooldown',
        );
      }
      final fallback = statusAnswered && error.serviceUnavailable &&
          error.httpStatus != 429 && error.httpStatus != 503 &&
          gate is BackgroundUploadGateCheck &&
          await (gate as BackgroundUploadGateCheck).allowStatusFailure();
      if (!fallback || ownership == null || await ownership.appliedView() == null) {
        return (
          const _Sent(notSent: true),
          policy.errorOf(
            error.isAuth ? 'auth_required' : 'server_busy',
            error.httpStatus, code: error.code, hint: 60,
          ),
        );
      }
      try {
        await ownership.requireAllowed();
      } on OwnershipUploadHold {
        return (
          const _Sent(notSent: true),
          policy.errorOf('server_busy', 403, code: 'ownership_blocked', hint: 60),
        );
      }
    }
    if (envelope['protocol'] == 2) {
      // D90: v2 raw upload (authenticated, not device-signed) carries the own
      // account_upload.revision of the snapshot the status step just applied.
      // The envelope is rebuilt on every send, so a stale value never replays.
      final acr = ownership == null ? '0' : await ownership.signingRevision();
      if (acr == null) {
        // D90: nothing is built or sent without an applied complete snapshot.
        return (
          const _Sent(notSent: true),
          policy.errorOf(
            'server_busy',
            null,
            code: 'ownership_snapshot_pending',
            hint: 60,
          ),
        );
      }
      envelope['account_control_revision'] = acr;
      body = utf8.encode(jsonEncode(envelope));
    }
    if (!await _sameScope(store, ctx) ||
        !await _markInFlight(store, batch, owner, ctx)) {
      return (
        const _Sent(notSent: true),
        policy.errorOf('auth_required', null, code: 'scope_changed'),
      );
    }
    counts['requests'] = counts['requests']! + 1;
    counts['sent'] = counts['sent']! + batch.length;
    final transport = await client.postEnvelopeBytes(
      token,
      body,
      compressed: envelope['protocol'] == 2,
      ownership: ownership,
      current: () async => !await hasPendingStatusVerification(store.db),
    );
    if (transport.status == 403 && transport.body != null) {
      try {
        final value = jsonDecode(utf8.decode(transport.body!));
        if (value is Map) {
          await ownership?.accept(value, OwnershipControlSource.denial);
          final err = value['error'];
          if (err is Map && err['code'] == 'ownership_refresh_required') {
            await ownership?.markRefreshNeeded();
          }
        }
      } on FormatException {
        /* unknown 403 retains pending rows below */
      }
    }
    final decodedPolicy = policy.interpretResponse(
      [for (final row in batch) row.eventId],
      transport.status,
      transport.headers,
      transport.body,
      _now(),
      protocol: envelope['protocol'] as int,
    );
    final interp =
        transport.status == 403 && decodedPolicy.errorClass == 'server_busy'
        ? policy.errorOf(
            'server_busy',
            403,
            code: decodedPolicy.code,
            hint: max(decodedPolicy.hint ?? 0, 60),
            requestId: decodedPolicy.requestId,
          )
        : decodedPolicy;
    if (interp.code == 'maintenance' && transport.status == 503) {
      // 서버 점검(업로드 일시 중지): 중지 판정·재개 시각을 저장한다(백그라운드 isolate 도 같은 값을 본다).
      try {
        await UploadPause.applyMaintenance(
          store,
          UploadPause.maintenanceError(transport.body),
        );
      } catch (_) {}
    }
    if (await _sameScope(store, ctx)) {
      if (interp.kind == 'ack') {
        // A stored ACK means the server accepts this app version: lift the 426 flag
        // whether or not the response carries a notice.
        try {
          final data = jsonDecode(utf8.decode(transport.body!));
          final has = data is Map && data.containsKey('client_notice');
          await ClientNotice.save(
            store,
            has ? data['client_notice'] : null,
            authoritative: has,
            clearUpgrade: true,
          );
        } catch (_) {}
      } else if (transport.status == 426 ||
          interp.code == 'client_upgrade_required') {
        await ClientNotice.markUpgradeRequired(store);
      }
    }
    if (interp.requestId != null && interp.requestId!.isNotEmpty) {
      requestIds.add(interp.requestId!);
    }
    return (_Sent(token: token, httpStatus: transport.status), interp);
  }

  /// 요청 단위 오류 → 행 상태·전송 제어. 반환: 'continue'(이분·대조 계속) 또는 실행 결과 코드.
  Future<String> _applyError(
    CommunityStore store,
    List<_Row> batch,
    policy.Interpretation interp,
    Map<String, String> scopes,
    Map<String, int> counts,
    _RunState state,
    _Drain run,
  ) async {
    final cls = interp.errorClass!;
    final code = interp.code ?? cls;
    state.errorCode = code;
    if (code == 'ownership_blocked') {
      // A definitive hold keeps the immutable observations. Release rows
      // already marked in-flight so a later authorized wake can retry them.
      await store.transaction(
        (tx) => _retryRows(tx, batch, code, interp.hint, interp.requestId),
      );
      counts['retry'] = counts['retry']! + batch.length;
      return 'ownership_blocked';
    }
    if (cls == 'request_too_large' || cls == 'payload_invalid') {
      final ambiguous =
          cls == 'payload_invalid' &&
          policy.ambiguousPayloadCodes.contains(code);
      if (batch.length > 1) {
        // 같은 event_id·payload 로 반씩 다시(단건만 격리)
        final half = batch.length ~/ 2;
        await store.transaction((tx) async {
          for (final row in batch) {
            await tx.rawUpdate(
              "UPDATE outbox SET state='pending', lease_owner=NULL, lease_until=NULL WHERE event_id=?",
              [row.eventId],
            );
          }
        });
        run.queue.insert(0, batch.sublist(half));
        run.queue.insert(0, batch.sublist(0, half));
        return 'continue';
      }
      if (ambiguous && !run.succeeded) {
        // 단건 schema_invalid/invalid_request 인데 이번 실행에서 정상 저장된 것이 없다 → envelope 공통 문제일 수 있다.
        run.suspects.add((batch.first, code));
        if (run.suspects.length >= 2) {
          return 'failed'; // 다른 이벤트도 같은 거절 → 공통 문제: 버리지 않고 모두 보류(_holdSuspects)
        }
        run.singleNext = true; // 다음 이벤트 하나로 대조
        return 'continue';
      }
      await _deadLetter(
        store,
        batch,
        cls == 'payload_invalid' ? code : 'payload_too_large',
      );
      counts['dead'] = counts['dead']! + batch.length;
      return 'continue';
    }
    if (code == 'maintenance') {
      // 503 maintenance 는 일시적이다: 행은 retry_wait, 다음 시도 = 재개 시각(+지터, 없으면 Retry-After),
      // 시도 횟수는 올리지 않는다(in_flight 로 올린 1회를 되돌린다). 남은 배치는 보내지 않는다.
      final pause = await UploadPause.read(store);
      final wake = pause?.wakeAt;
      final at = wake != null
          ? DateTime.fromMillisecondsSinceEpoch(wake * 1000, isUtc: true)
          : _now().add(
              Duration(
                seconds: max(interp.hint ?? 0, uploadPauseDefaultRetrySeconds),
              ),
            );
      await store.transaction((tx) async {
        for (final row in batch) {
          await tx.rawUpdate(
            "UPDATE outbox SET state='retry_wait', next_retry_at=?, last_error_code=?,"
            ' attempt_count=MAX(attempt_count-1,0), last_request_id=COALESCE(?, last_request_id),'
            ' lease_owner=NULL, lease_until=NULL WHERE event_id=?',
            [isoUtc(at), code, interp.requestId, row.eventId],
          );
        }
      });
      counts['retry'] = counts['retry']! + batch.length;
      state.nextAttemptAt = isoUtc(at);
      return 'cooldown';
    }
    if (code == 'client_upgrade_required') {
      // A refused app version is not a row defect: keep the rows (retry_wait, long backoff)
      // and let the updated app, a status without the notice, or a stored ACK release them.
      await store.transaction(
        (tx) => _retryRows(tx, batch, code, 3600, interp.requestId),
      );
      counts['retry'] = counts['retry']! + batch.length;
      return 'failed';
    }
    final scopeKind = policy.retryableClasses[cls];
    if (scopeKind != null) {
      await store.transaction(
        (tx) => _retryRows(tx, batch, code, interp.hint, interp.requestId),
      );
      counts['retry'] = counts['retry']! + batch.length;
      final until = await _controlMark(
        store,
        scopes[scopeKind]!,
        errorCode: code,
        hint: interp.hint,
      );
      state.nextAttemptAt = until == null ? null : isoUtc(until);
      return cls == 'request_rejected'
          ? 'failed'
          : 'cooldown'; // 남은 배치는 보내지 않는다
    }
    if (cls == 'auth_required') {
      await store.transaction((tx) async {
        for (final row in batch) {
          await tx.rawUpdate(
            "UPDATE outbox SET state='auth_required', last_error_code=?, next_retry_at=?,"
            ' lease_owner=NULL, lease_until=NULL WHERE event_id=?',
            [
              code,
              _backoffAt(row.attempts == 0 ? 1 : row.attempts),
              row.eventId,
            ],
          );
        }
      });
      counts['retry'] = counts['retry']! + batch.length;
      gate.invalidate(code);
      return 'needs_auth';
    }
    // consent_rejected / connection_rejected: 명시적 거절 → blocked(보존), 게이트 무효화
    await store.transaction((tx) async {
      for (final row in batch) {
        await tx.rawUpdate(
          "UPDATE outbox SET state='blocked', last_error_code=?, lease_owner=NULL, lease_until=NULL WHERE event_id=?",
          [code, row.eventId],
        );
        await tx.rawUpdate(
          'UPDATE source_journal SET blocked_reason=? WHERE event_id=?',
          ['blocked:$code', row.eventId],
        );
      }
    });
    counts['blocked'] = counts['blocked']! + batch.length;
    if (code == 'writer_superseded') {
      await UserActionNotifier.setWriterSuperseded(true);
      gate.invalidate(code);
      return 'writer_superseded';
    }
    gate.invalidate(code);
    return cls == 'consent_rejected' ? 'needs_consent' : 'blocked_gate';
  }

  /// 모호한 400/422 단건들: 원인이 envelope(공통)인지 이벤트인지 모르면 버리지 않고 백오프로 보류한다.
  /// 아직 이 실행이 잡고 있는 in_flight 행만 바꾼다(lease 를 잃은 뒤 새 실행이 회수한 행을 덮지 않게).
  Future<void> _holdSuspects(
    CommunityStore store,
    _Drain run,
    _RunState state,
  ) async {
    if (run.suspects.isEmpty) return;
    await store.transaction((tx) async {
      for (final (row, code) in run.suspects) {
        await tx.rawUpdate(
          "UPDATE outbox SET state='retry_wait', next_retry_at=?, last_error_code=?, lease_owner=NULL,"
          " lease_until=NULL WHERE event_id=? AND state='in_flight' AND lease_owner=?",
          [
            _backoffAt(row.attempts == 0 ? 1 : row.attempts),
            code,
            row.eventId,
            run.owner,
          ],
        );
      }
    });
    state.errorCode ??= run.suspects.first.$2;
    run.suspects.clear();
  }

  // ── 영속 전송 제어(UC-1 §1-4) ─────────────────────────────────────────────

  Map<String, String> _scopes(Map<String, Object?> ctx) {
    final ns = projectNamespace(supabaseUrl);
    return {
      'service': 'service:$ns',
      'account': 'account:$ns:${ctx['contributor_fingerprint'] ?? '-'}',
    };
  }

  /// ('ready'|'probe'|'cooldown', 대기 끝 시각, 마지막 오류). cooling_down 이고 시각 전이면 cooldown.
  Future<(String, DateTime?, String?)> _controlGate(
    CommunityStore store,
    Map<String, String> scopes, {
    void Function()? checkCancelled,
  }) async {
    var probe = false;
    DateTime? waitUntil;
    String? lastError;
    for (final scope in scopes.values) {
      checkCancelled?.call();
      final rows = await store.db.rawQuery(
        'SELECT * FROM upload_control WHERE scope=?',
        [scope],
      );
      if (rows.isEmpty || rows.first['state'] == 'ready') continue;
      final until = DateTime.tryParse(
        '${rows.first['next_attempt_at'] ?? ''}',
      )?.toUtc();
      if (until != null && until.isAfter(_now())) {
        if (waitUntil == null || until.isAfter(waitUntil)) {
          waitUntil = until;
          lastError = rows.first['last_error_code'] as String?;
        }
      } else {
        probe = true;
      }
    }
    if (waitUntil != null) return ('cooldown', waitUntil, lastError);
    return (probe ? 'probe' : 'ready', null, null);
  }

  /// 일시 장애면 cooling_down(연속 실패+1, next = now + max(서버 지시, 백오프)), [ready] 면 ready.
  Future<DateTime?> _controlMark(
    CommunityStore store,
    String scope, {
    bool ready = false,
    String? errorCode,
    int? hint,
  }) async {
    final now = _now();
    return store.transaction((tx) async {
      final rows = await tx.rawQuery(
        'SELECT consecutive_failures FROM upload_control WHERE scope=?',
        [scope],
      );
      final failures = rows.isEmpty
          ? 0
          : (rows.first['consecutive_failures'] as int? ?? 0);
      // SQLite 3.9+ (Android 7+): insert/update in this same write transaction.
      // Do not REPLACE: preserve the existing row and its update semantics.
      Future<void> save(Map<String, Object?> values) async {
        if (rows.isEmpty) {
          await tx.insert('upload_control', {'scope': scope, ...values});
        } else {
          await tx.update(
            'upload_control',
            values,
            where: 'scope=?',
            whereArgs: [scope],
          );
        }
      }

      if (ready) {
        await save({
          'state': 'ready',
          'next_attempt_at': null,
          'consecutive_failures': 0,
          'last_error_code': null,
          'updated_at': isoUtc(now),
        });
        return null;
      }
      final next = failures + 1;
      final seconds = policy.retryDelaySeconds(
        next,
        _random.nextDouble(),
        hint,
      );
      final until = now.add(Duration(microseconds: (seconds * 1e6).round()));
      await save({
        'state': 'cooling_down',
        'next_attempt_at': isoUtc(until),
        'consecutive_failures': next,
        'last_error_code': errorCode,
        'updated_at': isoUtc(now),
      });
      return until;
    });
  }

  Future<void> _controlProbing(
    CommunityStore store,
    Map<String, String> scopes,
  ) => store.transaction((tx) async {
    for (final scope in scopes.values) {
      await tx.rawUpdate(
        "UPDATE upload_control SET state='probing', updated_at=? WHERE scope=? AND state='cooling_down'",
        [isoUtc(_now()), scope],
      );
    }
  });

  // ── enqueue ────────────────────────────────────────────────────────────────

  /// manual/midnight/recovery: 현재 context 의 미ACK journal → outbox.
  /// P2-A: [sealed] dataset의 봉인 행은 legacy 정리·복구에서 제외한다.
  Future<void> _enqueueUnacked(CommunityStore store, String trigger,
      [SealedScopes sealed = const SealedScopes()]) async {
    final context = await store.activeContext();
    if (context == null) return;
    final namespace = projectNamespace(supabaseUrl);
    final at = isoUtc(_now());
    final sealedJArgs = <Object?>[];
    // journal 직접 조건과 서브쿼리 안 journal 조건에 같은 조각을 쓴다.
    final sealedJ = _sealedExclusion(sealed, sealedJArgs, 'j');
    final sealedPlainArgs = <Object?>[];
    final sealedPlainCond = _sealedCondition(sealed, sealedPlainArgs,
        datasetCol: 'dataset_key', fpCol: 'contributor_fingerprint');
    final sealedPlain =
        sealedPlainCond.isEmpty ? '' : ' AND NOT ($sealedPlainCond)';
    final sealedOutboxArgs = <Object?>[];
    final sealedOutbox = _sealedOutboxExclusion(sealed, sealedOutboxArgs);
    await store.transaction((tx) async {
      // 예전 코드가 durable 확인 없이 완료로 적은 행(영수증 없음·형식 틀림)은 같은 event_id 로 다시 확인받는다(UC-1 — 중앙은
      // duplicate 로 영수증을 돌려준다). 현재 연결·동의의 것만(PC 와 같음).
      // UC-1 과 같은 UUID 판정(소문자 16진 8-4-4-4-12, 길이만 보지 않는다)을 SQL GLOB 한 문장으로 — 이력을 메모리로 읽지 않는다
      await tx.rawUpdate(
        'UPDATE source_journal SET ack_status=NULL, receipt_id=NULL, acked_at=NULL, projection_status=NULL'
        " WHERE ack_status IN ('accepted','duplicate','no_change','stale_ignored','quarantined')"
        ' AND (receipt_id IS NULL OR receipt_id NOT GLOB ?)'
        ' AND contributor_fingerprint IS ? AND connection_id IS ? AND consent_grant_id IS ?'
        '$sealedPlain',
        [
          receiptGlob,
          context['contributor_fingerprint'],
          context['connection_id'],
          context['consent_grant_id'],
          ...sealedPlainArgs,
        ],
      );
      // durable ACK 를 받은 journal 은 다시 보내지 않는다(PC 와 같은 조건 — 2026-09-26 감사 SOL-01).
      // 예전 버전이 ACK 뒤에 다시 만든 대기 행은 정리한다.
      await tx.rawDelete(
        'DELETE FROM outbox WHERE state IN (\'pending\',\'retry_wait\') AND event_id IN ('
        'SELECT event_id FROM source_journal WHERE ack_status IS NOT NULL)'
        '$sealedOutbox',
        sealedOutboxArgs,
      );
      // Reissue retires the old queue entry while retaining its journal.
      // A later recovery run must not resurrect that evidence, even when the
      // current connection happens to equal the retired event's connection.
      final rows = await tx.rawQuery(
        '''
SELECT j.event_id AS event_id FROM source_journal j
LEFT JOIN outbox o ON o.event_id = j.event_id
WHERE o.event_id IS NULL AND j.ack_status IS NULL AND j.blocked_reason IS NULL
AND j.project_namespace = ? AND j.contributor_fingerprint = ?
AND j.connection_id = ? AND j.consent_grant_id = ?$sealedJ
AND NOT EXISTS (
  SELECT 1 FROM source_journal replacement
  WHERE replacement.local_dataset_id=j.local_dataset_id
    AND replacement.source_report_id=j.source_report_id
    AND replacement.event_type='reshare' AND replacement.source_revision>j.source_revision
    AND replacement.project_namespace=j.project_namespace AND replacement.dataset_key IS j.dataset_key
    AND replacement.contributor_fingerprint IS j.contributor_fingerprint
    AND replacement.consent_grant_id IS j.consent_grant_id
)
''',
        [
          namespace,
          context['contributor_fingerprint'],
          context['connection_id'],
          context['consent_grant_id'],
          ...sealedJArgs,
        ],
      );
      for (final row in rows) {
        await tx.insert('outbox', {
          'event_id': row['event_id'],
          'state': 'pending',
          'attempt_count': 0,
          'enqueued_trigger': trigger,
          'enqueued_at': at,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      // 현재 context 와 다른 귀속의 대기 행은 보존·표시한다.
      // 단, sticky v3 봉인 scope의 행은 legacy가 건드리지 않는다(P2-A).
      // (불일치 OR 묶음을 괄호로 묶는다 — AND인 봉인 조건이 마지막 항에만
      // 걸리면 앞의 OR 항이 봉인을 뚫는다.)
      await tx.rawUpdate(
        '''
UPDATE outbox SET state='blocked', last_error_code='context_mismatch'
WHERE state IN ('pending','retry_wait') AND event_id IN (
SELECT j.event_id FROM source_journal j WHERE
(j.project_namespace != ? OR j.contributor_fingerprint IS NOT ?
OR j.connection_id IS NOT ? OR j.consent_grant_id IS NOT ?)$sealedJ)
''',
        [
          namespace,
          context['contributor_fingerprint'],
          context['connection_id'],
          context['consent_grant_id'],
          ...sealedJArgs,
        ],
      );
    });
  }

  // ── 후보 선택 ──────────────────────────────────────────────────────────────

  List<Object?> _ctxArgs(Map<String, Object?> ctx) => [
    projectNamespace(supabaseUrl),
    ctx['contributor_fingerprint'],
    ctx['connection_id'],
    ctx['consent_grant_id'],
  ];

  /// 신고마다 보낼 수 있는 가장 앞 revision 하나(그 행이 due 일 때만). 앞 revision 이 대기 중이면 그 신고는 건너뛴다.
  /// P2-A: [sealed] dataset의 봉인 행은 legacy 선택에서 제외한다.
  Future<List<_Row>> _frontRows(
    CommunityStore store,
    Map<String, Object?> ctx,
    String now,
    int limit,
    Set<String> exclude, [
    SealedScopes sealed = const SealedScopes(),
  ]) async {
    // While the server does not accept v2, a v2 row parked for it must not hold back the newer v1 row of the
    // same report (the v2 -> v1 fallback issues that v1 event); once v2 is back the parked row is the front again.
    final statusText = await store.meta('ingest_status');
    final v2Ready =
        statusText != null &&
        rawV2Ready((jsonDecode(statusText) as Map).cast<String, Object?>());
    final skipParked = v2Ready
        ? ''
        : " AND COALESCE(o2.last_error_code,'')<>'v2_unavailable'";
    final sealedOuter = <Object?>[];
    final sealedInner = <Object?>[];
    final sealedOuterSql = _sealedExclusion(sealed, sealedOuter, 'j');
    final sealedInnerSql = _sealedExclusion(sealed, sealedInner, 'j2');
    final rows = await store.db.rawQuery(
      'SELECT o.event_id, o.attempt_count, o.state, o.enqueued_trigger, j.source_report_id, j.source_revision, j.event_type, j.captured_at,'
      ' j.payload_sha256, j.eligible, j.writer_epoch, j.report_number FROM source_journal j JOIN outbox o ON o.event_id=j.event_id'
      ' JOIN (SELECT j2.source_report_id AS rid, MIN(j2.source_revision) AS rev FROM source_journal j2'
      " JOIN outbox o2 ON o2.event_id=j2.event_id WHERE o2.state IN ${legacyUploadStatesIn(legacyUploadLiveStates)}$skipParked"
      '${_ctxFilter.replaceAll('j.', 'j2.')}$sealedInnerSql GROUP BY j2.source_report_id) f'
      ' ON f.rid=j.source_report_id AND f.rev=j.source_revision'
      " WHERE o.state IN ${legacyUploadStatesIn(legacyUploadPickStates)} AND (o.next_retry_at IS NULL OR o.next_retry_at <= ?)"
      '$_ctxFilter$sealedOuterSql ORDER BY j.source_revision ASC LIMIT ?',
      [
        ..._ctxArgs(ctx),
        ...sealedInner,
        now,
        ..._ctxArgs(ctx),
        ...sealedOuter,
        limit + exclude.length
      ],
    );
    return [
      for (final r in rows)
        if (!exclude.contains(r['event_id']))
          _Row(Map<String, Object?>.from(r)),
    ].take(limit).toList();
  }

  /// P2-A: [sealed] dataset의 봉인 행은 legacy 선택 수에서 제외한다.
  Future<int> _sendableCount(
    CommunityStore store,
    Map<String, Object?> ctx, [
    SealedScopes sealed = const SealedScopes(),
  ]) async {
    final sealedArgs = <Object?>[];
    final sealedSql = _sealedExclusion(sealed, sealedArgs, 'j');
    final rows = await store.db.rawQuery(
      'SELECT COUNT(*) AS n FROM outbox o JOIN source_journal j ON j.event_id=o.event_id'
      " WHERE o.state IN ${legacyUploadStatesIn(legacyUploadLiveStates)}$_ctxFilter$sealedSql",
      [..._ctxArgs(ctx), ...sealedArgs],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// 저장된 불변 필드를 그대로 쓴다(event_id·event_type·revision·writer_epoch·captured_at·payload·sha).
  /// 중앙은 같은 event_id 의 재전송에서 이 값들이 다르면 conflict 로 본다 — 현재 context 의 epoch 로 바꾸지 않는다.
  Map<String, Object?> _event(_Row row, String payloadJson) => {
    'event_id': row.eventId,
    'event_type': row.data['event_type'],
    'source_system': 'safetyreport',
    'source_report_id': row.reportId,
    'report_number': row.data['report_number'],
    'source_revision': row.data['source_revision'],
    'writer_epoch': row.data['writer_epoch'],
    'captured_at': row.data['captured_at'],
    if (row.data['_raw_event'] != null)
      ...(jsonDecode(row.data['_raw_event'] as String) as Map)
          .cast<String, Object?>()
    else ...{
      'payload': jsonDecode(payloadJson),
      'payload_sha256': row.data['payload_sha256'],
    },
  };

  Map<String, Object?> _envelope(
    Map<String, Object?> ctx,
    String trigger,
    List<Map<String, Object?>> events,
  ) => {
    'protocol': events.isNotEmpty && events.first.containsKey('raw') ? 2 : 1,
    'contract': events.isNotEmpty && events.first.containsKey('raw')
        ? 'community-ingest-v2'
        : 'community-ingest-v1',
    'source_app': 'safetyreport-mobile',
    'source_mode': 'standalone',
    'connection_id': ctx['connection_id'],
    'consent_grant_id': ctx['consent_grant_id'],
    'policy_version': ctx['policy_version'],
    'client_version': clientVersion,
    'parser_version': mobileParserVersion,
    'trigger': events.any((e) => e['event_type'] == 'reshare')
        ? 'reshare'
        : const {
            'realtime',
            'manual',
            'midnight',
            'recovery',
            'rebuild',
            'reshare',
            'raw_backfill',
          }.contains(trigger)
        ? trigger
        : 'manual',
    'events': events,
  };

  /// (배치, 단건 초과·읽을 수 없음으로 격리한 행). envelope 전체 UTF-8 바이트를 정확히 계산한다(빈 envelope + 이벤트 + 쉼표).
  Future<(List<_Row>, List<_Row>)> _buildBatch(
    CommunityStore store,
    List<_Row> rows,
    Map<String, Object?> ctx,
    String trigger,
    int maxEvents, {
    List<String>? parked,
  }) async {
    final base = utf8
        .encode(jsonEncode(_envelope(ctx, trigger, const [])))
        .length;
    final batch = <_Row>[];
    final oversize = <_Row>[];
    var total = base;
    final reports = <String>{};
    final statusText = await store.meta('ingest_status');
    final v2Ready =
        statusText != null &&
        rawV2Ready((jsonDecode(statusText) as Map).cast<String, Object?>());
    for (final row in rows) {
      if (batch.length >= maxEvents) break;
      if (reports.contains(row.reportId)) continue;
      final found = await store.db.rawQuery(
        'SELECT payload_json,raw_event_json FROM source_journal WHERE event_id=?',
        [row.eventId],
      );
      if (found.isEmpty) continue;
      row.data['_raw_event'] = found.first['raw_event_json'];
      // v2 rows wait while the server does not accept v2 (status ingest.contracts lacks 2 / 503);
      // the app is back on v1 from the next status check. v1 rows (no raw) are always sendable as v1,
      // including rows queued before the switch to v2 — they are never blocked for lacking raw.
      if (row.data['_raw_event'] != null && !v2Ready) {
        await store.db.update(
          'outbox',
          {
            'state': 'retry_wait',
            'next_retry_at': isoUtc(_now().add(const Duration(minutes: 1))),
            'last_error_code': 'v2_unavailable',
          },
          where: 'event_id=?',
          whereArgs: [row.eventId],
        );
        parked?.add(row.eventId);
        continue;
      }
      if (batch.isNotEmpty &&
          (batch.first.data['_raw_event'] != null) !=
              (row.data['_raw_event'] != null)) {
        continue;
      }
      final epoch = row.data['writer_epoch'];
      if (epoch is! int || epoch < 1) {
        oversize.add(
          row..reason = 'writer_epoch_missing',
        ); // 지어낸 epoch 로 보내지 않는다
        continue;
      }
      final Map<String, Object?> event;
      try {
        event = _event(row, found.first['payload_json'] as String);
      } catch (_) {
        oversize.add(row..reason = 'payload_unreadable');
        continue;
      }
      final size = utf8.encode(jsonEncode(event)).length;
      final limit = event.containsKey('raw') ? 1024 * 1024 : bodyLimit;
      if (base + size > limit) {
        oversize.add(row..reason = 'payload_too_large');
        continue;
      }
      final extra = size + (batch.isEmpty ? 0 : 1);
      if (total + extra > limit) continue;
      if (event.containsKey('raw') &&
          gzip
                  .encode(
                    utf8.encode(
                      jsonEncode(
                        _envelope(ctx, trigger, [
                          ...batch.map((r) => r.event!),
                          event,
                        ]),
                      ),
                    ),
                  )
                  .length >
              512 * 1024) {
        if (batch.isEmpty) oversize.add(row..reason = 'payload_too_large');
        continue;
      }
      row.event = event;
      batch.add(row);
      reports.add(row.reportId);
      total += extra;
    }
    return (batch, oversize);
  }

  /// 테스트용: (빈 envelope 바이트, 이벤트별 바이트) — 실제로 보내는 직렬화와 같은 계산.
  @visibleForTesting
  Future<(int, List<int>)> measure(
    List<String> eventIds,
    String trigger,
  ) async {
    final store = await _openStore();
    final ctx = (await store.activeContext())!;
    final base = utf8
        .encode(jsonEncode(_envelope(ctx, trigger, const [])))
        .length;
    final sizes = <int>[];
    for (final id in eventIds) {
      final rows = await store.db.rawQuery(
        'SELECT j.*, o.attempt_count FROM source_journal j JOIN outbox o ON o.event_id=j.event_id WHERE j.event_id=?',
        [id],
      );
      final row = _Row(Map<String, Object?>.from(rows.first));
      sizes.add(
        utf8
            .encode(
              jsonEncode(_event(row, rows.first['payload_json'] as String)),
            )
            .length,
      );
    }
    return (base, sizes);
  }

  // ── 결과 적용 ──────────────────────────────────────────────────────────────

  Future<void> _deadLetter(
    CommunityStore store,
    List<_Row> rows,
    String code,
  ) => store.transaction((tx) async {
    for (final row in rows) {
      await tx.rawUpdate(
        "UPDATE outbox SET state='dead_letter', last_error_code=?, lease_owner=NULL, lease_until=NULL"
        ' WHERE event_id=?',
        [code, row.eventId],
      );
    }
  });

  /// 실제 HTTP 요청 직전: 이 요청의 이벤트만 attempt_count+1(UC-1 §1-3).
  static const _scopeFields = [
    'connection_id',
    'dataset_key',
    'writer_epoch',
    'contributor_fingerprint',
    'consent_grant_id',
  ];

  bool _sameGeneration(Map<String, Object?> ctx) =>
      (gate is! CommunityGenerationFence ||
          (gate as CommunityGenerationFence).generation ==
              ctx['_gateGeneration']) &&
      (gate is! CommunityScopeFence ||
          (gate as CommunityScopeFence).contributorFingerprint ==
              ctx['contributor_fingerprint']);

  Future<bool> _sameScope(
    CommunityStore store,
    Map<String, Object?> ctx,
  ) async {
    if (await appMode() != AppMode.standalone || await _demoMode()) {
      return false;
    }
    if (!await gate.requireFresh()) return false;
    final (context: current, :pending) = await readSendContext(store.db);
    return !pending &&
        _sameGeneration(ctx) &&
        current != null &&
        _scopeFields.every((key) => current[key] == ctx[key]);
  }

  Future<bool> _markInFlight(
    CommunityStore store,
    List<_Row> rows,
    String owner,
    Map<String, Object?> ctx,
  ) async {
    final until = isoUtc(_now().add(uploadLeaseDuration));
    try {
      await store.transaction((tx) async {
        final (context: current, :pending) = await readSendContext(tx);
        final leases = await tx.query(
          'leases',
          where: 'name=? AND owner=? AND until>?',
          whereArgs: ['upload', owner, isoUtc(DateTime.now())],
        );
        if (pending ||
            !_sameGeneration(ctx) ||
            current == null ||
            leases.isEmpty ||
            !_scopeFields.every((key) => current[key] == ctx[key])) {
          throw StateError('scope_changed');
        }
        for (final row in rows) {
          final n = await tx.rawUpdate(
            "UPDATE outbox SET state='in_flight', attempt_count=attempt_count+1, lease_owner=?, lease_until=? WHERE event_id=? AND (state IN ('pending','retry_wait','auth_required') OR (state='in_flight' AND lease_owner=?)) AND event_id IN (SELECT event_id FROM source_journal WHERE source_revision=? AND acked_at IS NULL)",
            [owner, until, row.eventId, owner, row.data['source_revision']],
          );
          if (n != 1) throw StateError('outbox_claim_changed');
        }
      });
      for (final row in rows) {
        row.attempts = row.attempts + 1;
      }
      return true;
    } on StateError {
      return false;
    }
  }

  /// [owner] 를 주면 그 실행이 잡고 있는 in_flight 행만 바꾼다(lease 를 잃은 뒤 새 실행이 회수한 행을 덮지 않게).
  Future<void> _retryRows(
    Transaction tx,
    List<_Row> rows,
    String code,
    int? hint,
    String? requestId, {
    String? owner,
  }) async {
    final onlyMine = owner == null
        ? ''
        : " AND state='in_flight' AND lease_owner=?";
    for (final row in rows) {
      await tx.rawUpdate(
        "UPDATE outbox SET state='retry_wait', next_retry_at=?, last_error_code=?, last_request_id=COALESCE(?, last_request_id),"
        ' lease_owner=NULL, lease_until=NULL WHERE event_id=?$onlyMine',
        [
          _backoffAt(row.attempts == 0 ? 1 : row.attempts, hint),
          code,
          requestId,
          row.eventId,
          ?owner,
        ],
      );
    }
  }

  /// 확인된 이벤트: journal ack 기록 + outbox 삭제를 한 트랜잭션. 누락 ACK 는 백오프(같은 실행에서 다시 보내지 않음).
  Future<void> _applyAck(
    CommunityStore store,
    List<_Row> batch,
    policy.Interpretation interp,
    Map<String, int> counts,
    Map<String, Object?> expected,
  ) async {
    final now = isoUtc(_now());
    final byId = {for (final row in batch) row.eventId: row};
    await store.transaction((tx) async {
      final current = await tx.query(
        'context',
        where: "id=1 AND state='active'",
      );
      if (current.isEmpty ||
          !_scopeFields.every((k) => current.first[k] == expected[k]) ||
          !_sameGeneration(expected)) {
        return;
      }
      for (final entry in interp.events.entries) {
        final eventId = entry.key;
        final ev = entry.value;
        if (ev.outcome == 'done') {
          await tx.rawDelete('DELETE FROM outbox WHERE event_id=?', [eventId]);
          await tx.rawUpdate(
            'UPDATE source_journal SET ack_status=?, receipt_id=?, acked_at=?, projection_status=? WHERE event_id=?',
            [ev.status, ev.receiptId, now, ev.projectionStatus, eventId],
          );
          if (byId[eventId]?.data['_raw_event'] != null &&
              (ev.status == 'stored' ||
                  ev.status == 'no_change' ||
                  (ev.status == 'duplicate' &&
                      ['stored', 'no_change'].contains(ev.originalStatus)))) {
            await store.setMeta('raw_receipt:$eventId', 'stored', tx);
          }
          // The server holds the stored raw now; keep only its content keys (change detection) in the
          // journal so community.db does not grow by the full body of every acknowledged event.
          final rawText = byId[eventId]?.data['_raw_event'];
          if (rawText is String) {
            final compact = compactRawEvent(rawText);
            if (compact != null) {
              await tx.rawUpdate(
                'UPDATE source_journal SET raw_event_json=? WHERE event_id=?',
                [compact, eventId],
              );
            }
          }
          final key = ev.status == 'quarantined' ? 'quarantined' : 'acked';
          counts[key] = counts[key]! + 1;
        } else if (ev.outcome == 'dead') {
          await tx.rawUpdate(
            "UPDATE outbox SET state='dead_letter', last_error_code=?, last_request_id=?,"
            ' lease_owner=NULL, lease_until=NULL WHERE event_id=?',
            [ev.errorCode ?? 'event_conflict', interp.requestId, eventId],
          );
          counts['dead'] = counts['dead']! + 1;
        } else {
          // rejected → blocked(보존)
          final code = ev.errorCode ?? 'rejected';
          await tx.rawUpdate(
            "UPDATE outbox SET state='blocked', last_error_code=?, last_request_id=?,"
            ' lease_owner=NULL, lease_until=NULL WHERE event_id=?',
            [code, interp.requestId, eventId],
          );
          await tx.rawUpdate(
            'UPDATE source_journal SET blocked_reason=? WHERE event_id=?',
            ['blocked:$code', eventId],
          );
          counts['blocked'] = counts['blocked']! + 1;
        }
        byId.remove(eventId);
      }
      final missing = [
        for (final id in interp.missing)
          if (byId[id] != null) byId[id]!,
      ];
      await _retryRows(tx, missing, 'ack_missing', null, interp.requestId);
      counts['retry'] = counts['retry']! + missing.length;
    });
  }

  /// 요청을 보냈거나 조치가 필요한 실행만 기록하고 오래된 기록을 정리한다(미전송 사본은 건드리지 않음).
  Future<void> _recordRun(
    CommunityStore store,
    String trigger,
    String started,
    UploadRunResult result,
  ) async {
    if (result.requestIds.isEmpty &&
        (result.counts['sent'] ?? 0) == 0 &&
        !_recordedWithoutRequests.contains(result.result)) {
      return;
    }
    final cutoff = isoUtc(_now().subtract(runsKeepAge));
    final fingerprint = (await store
        .activeContext())?['contributor_fingerprint'];
    await store.transaction((tx) async {
      await tx.insert('upload_runs', {
        'run_id': result.runId,
        'trigger': trigger,
        'contributor_fingerprint': fingerprint,
        'started_at': started,
        'finished_at': isoUtc(_now()),
        // Keep the on-disk run vocabulary and preserve the disposition in
        // error_code or counts_json.
        'result': switch (result.result) {
          'ownership_blocked' => 'blocked_gate',
          'server_superseded' || 'ownership_unconfirmed' => 'no_change',
          _ => result.result,
        },
        'counts_json': jsonEncode(result.counts),
        'request_ids': jsonEncode(result.requestIds),
        'error_code': result.errorCode,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.rawDelete(
        'DELETE FROM upload_runs WHERE started_at < ? OR run_id NOT IN'
        ' (SELECT run_id FROM upload_runs ORDER BY started_at DESC LIMIT ?)',
        [cutoff, runsKeepRows],
      );
    });
  }
}

Future<void> _onDeleted(CommunityStore store, DateTime deletedAt) async {
  final at = isoUtc(deletedAt);
  await store.transaction((tx) async {
    await tx.rawUpdate(
      "UPDATE outbox SET state='blocked', last_error_code='deleted_by_user' "
      "WHERE state IN ('pending','in_flight','retry_wait','auth_required')",
    );
    await tx.rawUpdate(
      "UPDATE source_journal SET blocked_reason='deleted_by_user' "
      'WHERE captured_at < ? AND blocked_reason IS NULL',
      [at],
    );
    await tx.rawDelete('DELETE FROM server_completed');
  });
}

/// projection_status → 패널 문구.
String projectionMessage(String? projection) {
  switch (projection) {
    case 'published':
      return '지도에 나왔어요';
    case 'removed':
      return '지도에서 빠짐(정정됨)';
    case 'parse_pending':
    case 'held':
      return '서버에 저장됨 · 지도에 나오기를 기다리는 중';
    case 'not_public':
      return '서버에 저장됨 · 날짜가 없거나 덜 채워져 지도에는 안 나와요';
    case 'not_applicable':
      return '변경 없음';
    default:
      return '보내기 대기';
  }
}
