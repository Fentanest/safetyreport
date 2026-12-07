import 'server_completed.dart' show applyPendingDeletionIn;
import 'original_observation_scope.dart';

// 커뮤니티 capture (contracts/community-ingest/observation.md 4절, local-store.md).
//
// 인터페이스 계약 interfaces.md 모바일 절의 Dart 동등 이름:
//   buildAdapterInput / buildPayload / canonicalJson / capture / markPersonalSave.
// buildPayload 는 observation_rules.dart, canonicalJson 은 canonical_json.dart.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../../services/law_values.dart';
import '../community_store.dart';
import '../v3/capture_retry_policy.dart' show supplementRecaptureTrigger;
import 'canonical_json.dart';
import 'raw_ingest.dart';
import 'raw_capture_source.dart';
import 'observation_rules.dart';
import 'upload_scope.dart';
export 'upload_scope.dart';

export 'canonical_json.dart' show canonicalJson;
export 'observation_rules.dart' show buildPayload;

/// 공유 payload 버전을 올리지 않고 파서만 구분한다.
// 2026-10-17 상세 원본 기반 DB 최적화 대상(명세 3-1, 서버 pc-parser-13 과 같은 시점).
const String mobileParserVersion = 'mobile-parser-13';

/// 공식 상세 응답에서 읽은 좌표. null이면 좌표 없는 관측으로 보낸다.
class GeocodeHit {
  const GeocodeHit({required this.status, this.lat, this.lng});

  final String status;
  final Object? lat;
  final Object? lng;

  Map<String, Object?> toAdapterGeo() => {
    'status': status,
    'lat': lat,
    'lng': lng,
  };
}

/// Report → 어댑터 입력 (observation.md 2절 모바일 열).
///
/// progressStatus = 상세의 C_NOW 라벨(`report.result`). detail_status 기록용이며
/// payload 에는 들어가지 않는다. geo 는 공식 상세 응답의 좌표만 쓴다.
/// override 좌표·주소는 절대 넣지 않는다.
Map<String, Object?> buildAdapterInput(
// Report 타입에 직접 의존하지 않고(테스트에서 가짜를 쓰기 위해) 필드만 받는다.
{
  required String status,
  String? reportNumber,
  required String fineInfo,
  required String date,
  required String responseDate,
  required String agency,
  // observation-v3(2026-09-28): 선택 답변의 C_MANAGE_ORG 원문(TEXT). 없으면 null(payload null).
  String? agencyCode,
  required String manager,
  required String carNumber,
  required String location,
  required String penaltyPoints,
  required String entryValue,
  // observation-v5(2026-10-11): 안전신문고 분류 코드. category 는 코드가 있으면 코드로 정한다.
  String? ssnpcCd,
  String? ssnpcType,
  // observation-v2(2026-09-28): 파서가 처리내용에서 뽑은 법 이름·조항(처리내용 원문은 보내지 않는다).
  String violationLaw = '',
  int? rating,
  GeocodeHit? geo,
  required String progressStatus,
  // observation-v5(fine_estimate 추가)(2026-10-12): fine_estimate 판정용 보조 입력. payload 에는 직접 안 들어가고
  // observation_rules.buildPayload 가 local_statistics.dart·fine_estimate.dart 와 같은 입력을
  // 만드는 재료다(판정 로직은 여기서 다시 구현하지 않는다).
  String? category,
  String reportName = '',
  String occurrenceTime = '',
  String? photoFirstCapture,
  String? photoLastCapture,
}) {
  return <String, Object?>{
    'processing_status': status,
    'report_number': reportNumber,
    'penalty_amount': fineInfo,
    'report_date': date,
    'response_date': responseDate,
    'processing_agency': agency,
    'agency_code': agencyCode,
    'person_in_charge': manager,
    'car_number': carNumber,
    'violation_location': location,
    'entry_value': entryValue,
    'ssnpc_cd': ssnpcCd,
    'ssnpc_type': ssnpcType,
    'penalty_points': penaltyPoints,
    // PC build_adapter_input 과 같은 단계에서 대표 법규(첫 줄)만 고른다. buildPayload 는 정리·60자 자르기만(계약 벡터).
    'violation_law': primaryLaw(violationLaw),
    'rating': rating,
    'geocode': geo?.toAdapterGeo(),
    'progress_status': progressStatus,
    'category': category,
    'report_name': reportName,
    'occurrence_time': occurrenceTime,
    'photo_first_capture': photoFirstCapture,
    'photo_last_capture': photoLastCapture,
  };
}

/// An observation's personal commit witness, not sharing/network authority.
typedef PersonalCaptureCommitWitness = ({
  String localDatasetId,
  String eventId,
});
String personalCaptureCommitKey(String sourceId) =>
    'community_capture_commit_v1:$sourceId';

class CaptureResult {
  const CaptureResult({
    required this.eventId,
    required this.eventType,
    required this.eligible,
    required this.payloadSha256,
    required this.sourceRevision,
    this.localDatasetId,
  });

  /// 새 이벤트가 없으면 null.
  final String? eventId;

  /// completed_observation | null(새 이벤트 없음). 2026-09-28: status_correction 발급 중단.
  final String? eventType;
  final bool eligible;
  final String payloadSha256;

  /// 새 이벤트가 없으면 null.
  final int? sourceRevision;
  final String? localDatasetId;
}

class CaptureStoreUnavailable extends StateError {
  CaptureStoreUnavailable(super.message);
}

/// event 결정 (observation.md 4절, 2026-09-28 개정 · 2026-12-07 전 상태 백업).
///
/// [prevSha]/[prevEligible] = 같은 로컬 데이터셋의 가장 최근 journal 행
/// (없으면 null). [prevEligible] 은 인터페이스 형태 유지용으로 받는다.
/// prev 와 sha 가 같으면 null, 아니면 'completed_observation'.
///
/// [backupAllStatuses] 는 사용자 결정 D528·D542(이슈 156)에 따른 앱 캡처 경로용이다.
/// 지도 공개 적격(eligible)은 `source_journal.eligible` 로컬 메타일 뿐 전송·백업 대상
/// 여부가 아니므로, 캡처는 이 값을 true 로 넘겨 취하·처리 중·이송·보완요청·기타
/// 비완료 관측도 새 백업 이벤트로 만든다. 기본값 false 는 PC·지도와 공유하는
/// `contracts/community-ingest/vectors/observations.json` 의 `event_decisions`
/// (구 v1 DTO 계약)와 동작을 그대로 둔다.
String? decideEvent({
  required bool eligible,
  required String? prevSha,
  required bool? prevEligible,
  required String payloadSha,
  bool backupAllStatuses = false,
}) {
  if (!backupAllStatuses && !eligible) return null;
  if (prevSha != null && prevSha == payloadSha) return null;
  return 'completed_observation';
}

/// `safetyreport|<sourceReportId>` sha256 앞 24hex (서버 source_report_key 규칙).
String sourceReportKeyPrefix(String sourceReportId) => sha256
    .convert(utf8.encode('safetyreport|$sourceReportId'))
    .toString()
    .substring(0, 24);

/// capture 한 트랜잭션 (local-store.md 그대로):
/// detail_status UPSERT + (이벤트면) journal·outbox(context active 일 때)·
/// meta.next_revision + report_latest UPSERT(rebuild 면 staging) 를 commit 한 뒤
/// 호출자가 개인 DB 저장을 진행한다.
///
/// 이벤트가 없고 prev 도 없으면 report_latest/staging 은 쓰지 않는다
/// (detail_status 만 — 이것도 capture 성공).
Future<CaptureResult> capture(
  Map<String, Object?> adapterInput, {
  required String sourceReportId,
  required String trigger,
  String? rebuildRunId,
  Map<String, Object?>? rawDetailSnapshot,
  CommunityStore? store,
  required UploadScope scope,
  DateTime? now,
  bool force = false,
  Future<void> Function(DatabaseExecutor)? beforeWrite,
}) async {
  final s = store ?? await CommunityStore.open();
  final resend = trigger == 'fine_estimate_resend';
  // 재파싱도 되살리면 안 된다: 사용자가 지운 공유 관측은 새 completed_observation 을
  // 만들지 않는다(서버 community_capture 의 보충 경로와 같은 검사, 발급 트랜잭션 안).
  // 재파싱은 일반 payload 를 그대로 쓰므로 삭제 검사만 공유하고, 아래 resend 의
  // 옛 관측 재해석은 재전송에만 둔다.
  final guardDeleted =
      trigger == 'reparse' || trigger == supplementRecaptureTrigger;
  if (trigger == supplementRecaptureTrigger && beforeWrite == null) {
    throw StateError('supplement_recapture_requires_before_write');
  }
  var payload = resend ? <String, Object?>{} : buildPayload(adapterInput);
  // REVIEW3 낮음-1: 상한 초과 원문 기관코드는 조용히 null 로 버리지 않고 명시적
  // 거절한다. 원문은 로컬 신고 DB에 그대로 있고, journal/outbox 에 사유를
  // 기록한다(서버 edge·PC와 동일 사유 문자열).
  var codeBlocked = isAgencyCodeTooLong(adapterInput['agency_code']);
  var eligible = payloadEligible(payload);
  var canonical = canonicalJson(payload);
  var sha = sha256.convert(utf8.encode(canonical)).toString();
  final reportNumber = adapterInput['report_number']?.toString().trim();
  var storedReportNumber = reportNumber == null || reportNumber.isEmpty
      ? null
      : reportNumber;
  final progressStatus = adapterInput['progress_status']?.toString() ?? '';
  final at = isoUtc(now ?? DateTime.now());

  final statusBefore = scope.status;
  // The captured status is checked again in the write transaction. A change
  // parks this attempt; raw events must never silently downgrade to v1.
  final rawBefore = scope.isLocalDraft || rawV2Ready(statusBefore);
  // Raw preparation failure leaves raw_required evidence; it is not a v1 fallback.
  if (!scope.isLocalDraft &&
      rawDetailSnapshot == null &&
      rawBefore &&
      !{'realtime', 'rebuild', 'sync'}.contains(trigger)) {
    try {
      rawDetailSnapshot = await rawForAdapter(sourceReportId, adapterInput);
    } catch (_) {
      rawDetailSnapshot = null;
    }
  }
  return s.transaction((tx) async {
    await beforeWrite?.call(tx);
    await scope.validate(s, tx);
    await applyPendingDeletionIn(tx);
    final localDatasetId = await s.meta('local_dataset_id', tx) ?? '';
    if (guardDeleted || resend) {
      final original = await tx.rawQuery(
        'SELECT * FROM source_journal WHERE local_dataset_id=? AND source_report_id=? ORDER BY source_revision DESC LIMIT 1',
        [localDatasetId, sourceReportId],
      );
      Map<String, Object?>? originalRow = original.isEmpty
          ? null
          : original.single;
      // A legacy `unconfigured` revision can sit above the active namespace
      // row. It is preserved as evidence but must never drive a capture: read
      // the active namespace row when the top row belongs to the same grant.
      // A row with a different grant, or any other namespace, keeps the strict
      // rejection below (never re-label an old grant).
      if (originalRow != null &&
          originalRow['project_namespace'] == 'unconfigured' &&
          originalRow['blocked_reason'] == null &&
          sameGrantObservationScope(
            observation: originalRow,
            localDatasetId: localDatasetId,
            context: scope.context,
          )) {
        final active = await tx.rawQuery(
          'SELECT * FROM source_journal WHERE local_dataset_id=? AND source_report_id=? AND project_namespace=? ORDER BY source_revision DESC LIMIT 1',
          [localDatasetId, sourceReportId, scope.projectNamespace],
        );
        if (active.isNotEmpty) originalRow = active.single;
      }
      // 같은 grant·owner·dataset·이름공간의 관측만 재해석한다(재라벨 금지, D206·D212·D215).
      // 개인 저장이 확인된(saved) 관측만 발급한다 — 미확인 pending/failed는 보내지 않고
      // 호출자가 보류한다(D212·D214·D234). 재파싱은 차단된 관측 전체를 막고, 재전송의
      // 삭제 차단은 아래 resend 검사가 맡는다(그 밖의 차단 사유는 새 관측에서 다시 정한다).
      if (originalRow == null ||
          !sameGrantObservationScope(
            observation: originalRow,
            localDatasetId: localDatasetId,
            context: scope.context,
            projectNamespace: scope.projectNamespace,
          ) ||
          originalRow['personal_save_state'] != 'saved' ||
          (guardDeleted && originalRow['blocked_reason'] != null)) {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: false,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
    }

    // Resend is a reinterpretation of an old observation, not a new collection.
    // Recheck under the publishing transaction: deletion may follow candidate selection.
    // 재파싱도 되살리면 안 된다: 사용자가 지운 공유 관측은 새 completed_observation 을
    // 만들지 않는다(보충 경로와 같은 검사, 발급 트랜잭션 안). 재파싱은 일반 payload 를
    // 그대로 쓰므로 삭제 검사만 하고 옛 관측 재해석은 하지 않는다.
    if (guardDeleted) {
      final deleted = await tx.rawQuery(
        "SELECT 1 FROM report_latest l JOIN source_journal j ON j.event_id=l.event_id "
        "WHERE l.local_dataset_id=? AND l.source_report_id=? AND j.blocked_reason='deleted_by_user'",
        [localDatasetId, sourceReportId],
      );
      if (deleted.isNotEmpty) {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: false,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
      final latest = await tx.rawQuery(
        'SELECT blocked_reason FROM source_journal '
        'WHERE local_dataset_id=? AND source_report_id=? '
        'ORDER BY source_revision DESC LIMIT 1',
        [localDatasetId, sourceReportId],
      );
      // The active namespace row can sit below a legacy `unconfigured`
      // revision; a user deletion in either place must stay deleted.
      final activeLatest = await tx.rawQuery(
        'SELECT blocked_reason FROM source_journal '
        'WHERE local_dataset_id=? AND source_report_id=? AND project_namespace=? '
        'ORDER BY source_revision DESC LIMIT 1',
        [localDatasetId, sourceReportId, scope.projectNamespace],
      );
      if ((latest.isNotEmpty &&
              latest.first['blocked_reason'] == 'deleted_by_user') ||
          (activeLatest.isNotEmpty &&
              activeLatest.first['blocked_reason'] == 'deleted_by_user')) {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: false,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
    }
    if (resend) {
      final deleted = await tx.rawQuery(
        "SELECT 1 FROM report_latest l JOIN source_journal j ON j.event_id=l.event_id "
        "WHERE l.local_dataset_id=? AND l.source_report_id=? AND j.blocked_reason='deleted_by_user'",
        [localDatasetId, sourceReportId],
      );
      if (deleted.isNotEmpty) {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: eligible,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
      // 계정별 중복 판정용 prev나 report_latest 포인터가 아닌 신고의 최신 관측.
      // 개인 저장 실패·중단 및 재공유 이력과 무관하게 같은 발급 트랜잭션에서 읽는다.
      final rows = await tx.rawQuery(
        'SELECT payload_json, report_number, blocked_reason FROM source_journal '
        'WHERE local_dataset_id=? AND source_report_id=? '
        'ORDER BY source_revision DESC LIMIT 1',
        [localDatasetId, sourceReportId],
      );
      if (rows.isEmpty || rows.first['blocked_reason'] == 'deleted_by_user') {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: false,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
      final latest = rows.first;
      final original = (jsonDecode(latest['payload_json'] as String) as Map)
          .cast<String, Object?>();
      payload = refreshFineEstimate(original, adapterInput);
      canonical = canonicalJson(payload);
      sha = sha256.convert(utf8.encode(canonical)).toString();
      eligible = payloadEligible(payload);
      if (canonical == canonicalJson(original) && !rawBefore) {
        return CaptureResult(
          eventId: null,
          eventType: null,
          eligible: eligible,
          payloadSha256: sha,
          sourceRevision: null,
        );
      }
      storedReportNumber = latest['report_number'] as String?;
      codeBlocked = latest['blocked_reason'] == 'blocked:$agencyCodeTooLong';
    }
    final contextRows = scope.isLocalDraft
        ? [scope.context]
        : await tx.rawQuery('SELECT * FROM context WHERE id=1');
    Map<String, Object?>? contextRow = contextRows.isEmpty
        ? null
        : contextRows.first;
    var hasObservationScope =
        scope.isLocalDraft ||
        (contextRow != null && contextRow['state'] == 'active');
    String? offlineBlocked;
    if (!hasObservationScope) {
      final raw = await s.meta('offline_capture', tx);
      final offline = raw == null ? null : jsonDecode(raw) as Map;
      if (offline != null && offline['local_dataset_id'] == localDatasetId) {
        final saved = offline['context'];
        contextRow = saved is Map
            ? saved.cast<String, Object?>()
            : {
                'dataset_key': offline['dataset_key'],
                'contributor_fingerprint': offline['account'],
              };
        offlineBlocked = offline['blocked_reason'] as String?;
        hasObservationScope =
            true; // Capture scope only, NOT an upload authorization.
      }
    }
    final contextDatasetKey = hasObservationScope
        ? contextRow!['dataset_key']?.toString()
        : null;

    // prev: rebuild 중이면 이번 run 의 staging 을 먼저 본다.
    Map<String, Object?>? prev;
    if (rebuildRunId != null) {
      final staging = await tx.rawQuery(
        'SELECT event_id, payload_sha256, eligible FROM report_latest_staging '
        'WHERE run_id=? AND source_report_id=?',
        [rebuildRunId, sourceReportId],
      );
      if (staging.isNotEmpty) {
        final journals = await tx.rawQuery(
          'SELECT payload_sha256, eligible, report_number, blocked_reason, personal_save_state FROM source_journal WHERE event_id=?',
          [staging.first['event_id']],
        );
        if (journals.isNotEmpty) prev = journals.first;
      }
    }
    prev ??= await _latestJournal(
      tx,
      localDatasetId,
      sourceReportId,
      datasetKey: hasObservationScope
          ? contextRow!['dataset_key']?.toString()
          : null,
      fingerprint: hasObservationScope
          ? contextRow!['contributor_fingerprint']?.toString()
          : null,
    );

    // 2026-09-28: server_completed 로 prev 를 합성하지 않는다(비적격 관측은 정정을 발급하지 않음).
    // server_completed 표·manifest 신선도 검사는 그대로 유지한다.
    var eventType = decideEvent(
      eligible: eligible,
      prevSha:
          storedReportNumber != null &&
              prev != null &&
              prev['report_number'] != storedReportNumber
          ? null
          : prev?['payload_sha256']?.toString(),
      prevEligible: prev == null ? null : (prev['eligible'] as int? ?? 0) == 1,
      payloadSha: sha,
      // D528·D542: 비완료 상태도 서버 백업 대상이므로 eligible 은 로컬 메타일 뿐
      // 이벤트 발급/전송을 막지 않는다.
      backupAllStatuses: true,
    );

    Map<String, Object?>? rawEvent;
    final storedStatus = scope.isLocalDraft
        ? null
        : await s.meta('ingest_status', tx);
    final rawStatus = storedStatus == null
        ? <String, Object?>{}
        : (jsonDecode(storedStatus) as Map).cast<String, Object?>();
    final consent = rawStatus['consent'];
    final ready =
        rawV2Ready(rawStatus) &&
        hasObservationScope &&
        consent is Map &&
        consent['grant_id'] == contextRow?['consent_grant_id'];
    final rawMode = scope.isLocalDraft || (contextRow != null && ready);
    if (rawDetailSnapshot != null && rawMode) {
      if (contextRow == null) throw const UploadScopeChanged();
      final raw = rawDetailSnapshot['raw'];
      if (raw is! Map || raw['body'] is! String) {
        throw const FormatException('raw_body_required');
      }
      final bytes = utf8.encode(raw['body'] as String);
      if (sha256.convert(bytes).toString() != raw['sha256'] ||
          bytes.length != raw['size']) {
        throw const FormatException('raw_digest_mismatch');
      }
      rawEvent = rawWithObservation(rawDetailSnapshot, payload);
      final previous = await tx.rawQuery(
        'SELECT raw_event_json FROM source_journal WHERE local_dataset_id=? AND source_report_id=? AND dataset_key IS ? AND contributor_fingerprint IS ? AND project_namespace=? AND consent_grant_id IS ? AND connection_id IS ? AND writer_epoch IS ? ORDER BY source_revision DESC LIMIT 1',
        [
          localDatasetId,
          sourceReportId,
          contextDatasetKey,
          contextRow['contributor_fingerprint'],
          scope.projectNamespace,
          contextRow['consent_grant_id'],
          contextRow['connection_id'],
          contextRow['writer_epoch'],
        ],
      );
      final prior =
          previous.isNotEmpty && previous.first['raw_event_json'] != null
          ? jsonDecode(previous.first['raw_event_json'] as String) as Map
          : <String, Object?>{};
      // A compact prior row stores hashes only. Re-issue a full $.supplement
      // revision on recapture so the wire hash can be proven again, even when
      // the content key is unchanged (same-epoch compact deadlock).
      if (trigger == supplementRecaptureTrigger && prior['compact'] == true) {
        eventType = 'completed_observation';
      } else if (jsonEncode(rawContentKey(prior)) !=
          jsonEncode(rawContentKey(rawEvent))) {
        eventType = 'completed_observation';
      }
    }

    if (rawEvent != null &&
        prev != null &&
        {'realtime', 'rebuild', 'sync'}.contains(trigger) &&
        ['pending', 'failed'].contains(prev['personal_save_state'])) {
      // A new successful fetch must not disappear behind an older uncommitted
      // equal-content attempt. It gets its own nonce and exact save witness.
      // D528: 이 복구는 완료 신고 전용이 아니다 — 비완료 백업도 같은 경로로 보낸다.
      eventType = 'completed_observation';
    }
    final rawMissing = rawMode && rawEvent == null;
    if (scope.isLocalDraft && rawMissing) eventType = 'completed_observation';
    if (force || (rawMissing && prev?['blocked_reason'] != 'raw_required')) {
      // D528: eligible 여부와 무관하게 사용자가 요청한 재수집(force)·원문 누락
      // 복구는 새 이벤트를 만든다.
      eventType = 'completed_observation';
    }
    // Capability loss parks raw work. Never downgrade an existing raw event to v1.
    if (!rawMode && prev?['raw_event_json'] != null) {
      throw const UploadScopeChanged();
    }

    // REVIEW4 낮음: 길이 초과 원문 코드는 payload가 직전과 같아도 명시적
    // 거절 이벤트를 만든다(PC와 1:1). 이미 같은 sha·같은 blocked 사유로
    // 기록됐으면 quiet 유지. D528: 비완료 백업도 차단 전환을 기록한다.
    if (eventType == null) {
      final prevBlocked =
          prev?['blocked_reason']?.toString() == 'blocked:$agencyCodeTooLong';
      // REVIEW5: 차단된 장문 코드를 null로 고치면 payload 해시가 같더라도
      // 전송 가능한 새 완료 관측을 발급한다(PC와 1:1).
      if (codeBlocked != prevBlocked) {
        eventType = 'completed_observation';
      }
    }

    // 재전송·보충 재캡처는 새로운 상세 관측이 아니므로 진행 상태·관측 시각을
    // 덮지 않는다(shouldRefetchListItem 보호).
    if (!resend && trigger != supplementRecaptureTrigger) {
      await tx.insert('detail_status', {
        'local_dataset_id': localDatasetId,
        'source_report_id': sourceReportId,
        'c_now_label': progressStatus,
        'observed_at': at,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    if (eventType == null) {
      if (rebuildRunId != null && prev != null) {
        // 무변경 포인터 carry-forward (cutover 병합용).
        final prevEvent = await _latestEventId(
          tx,
          localDatasetId,
          sourceReportId,
          stagingRunId: rebuildRunId,
        );
        if (prevEvent != null) {
          await tx.insert('report_latest_staging', {
            'run_id': rebuildRunId,
            'source_report_id': sourceReportId,
            'event_id': prevEvent,
            'payload_sha256': prev['payload_sha256'],
            'eligible': prev['eligible'],
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      return CaptureResult(
        eventId: null,
        eventType: null,
        eligible: eligible,
        payloadSha256: sha,
        sourceRevision: null,
      );
    }

    final revision = await s.nextRevision(tx);
    final eventId = newUuidV4();
    final ns = scope.projectNamespace;
    await tx.insert('source_journal', {
      'event_id': eventId,
      'project_namespace': ns,
      'local_dataset_id': localDatasetId,
      'dataset_key': contextDatasetKey,
      'source_report_id': sourceReportId,
      'report_number': storedReportNumber,
      'source_revision': revision,
      'event_type': eventType,
      'captured_at': at,
      'capture_trigger': trigger,
      'rebuild_run_id': rebuildRunId,
      'schema_version': 1,
      'parser_version': mobileParserVersion,
      'raw_event_json': rawEvent == null ? null : jsonEncode(rawEvent),
      'payload_json': canonical,
      'payload_sha256': sha,
      'eligible': eligible ? 1 : 0,
      'contributor_fingerprint': hasObservationScope
          ? contextRow!['contributor_fingerprint']
          : null,
      'connection_id': hasObservationScope
          ? contextRow!['connection_id']
          : null,
      'writer_epoch': hasObservationScope ? contextRow!['writer_epoch'] : null,
      'consent_grant_id': hasObservationScope
          ? contextRow!['consent_grant_id']
          : null,
      // The recapture path does not write the personal DB: the exact personal
      // bytes were already there and are re-verified in `beforeWrite`. Write
      // `saved` atomically with the revision so an interrupted run cannot
      // leave a `pending` row that `recoverPending` (exactSave) never fixes.
      'personal_save_state': trigger == supplementRecaptureTrigger
          ? 'saved'
          : 'pending',
      'blocked_reason': rawMissing
          ? 'raw_required'
          : codeBlocked
          ? 'blocked:$agencyCodeTooLong'
          : (hasObservationScope ? offlineBlocked : 'no_active_context'),
    });
    if (!scope.isLocalDraft && hasObservationScope && offlineBlocked == null) {
      if (codeBlocked || rawMissing) {
        await tx.insert('outbox', {
          'event_id': eventId,
          'state': 'blocked',
          'attempt_count': 0,
          'enqueued_trigger': trigger,
          'enqueued_at': at,
          'last_error_code': rawMissing ? 'raw_required' : agencyCodeTooLong,
        });
      } else {
        await tx.insert('outbox', {
          'event_id': eventId,
          'state': 'pending',
          'attempt_count': 0,
          'enqueued_trigger': trigger,
          'enqueued_at': at,
        });
      }
    }
    if (rebuildRunId != null) {
      await tx.insert('report_latest_staging', {
        'run_id': rebuildRunId,
        'source_report_id': sourceReportId,
        'event_id': eventId,
        'payload_sha256': sha,
        'eligible': eligible ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } else {
      final generation =
          int.tryParse(await s.meta('source_generation', tx) ?? '0') ?? 0;
      await tx.insert('report_latest', {
        'local_dataset_id': localDatasetId,
        'source_report_id': sourceReportId,
        'event_id': eventId,
        'payload_sha256': sha,
        'eligible': eligible ? 1 : 0,
        'source_generation': generation,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    return CaptureResult(
      eventId: eventId,
      eventType: eventType,
      eligible: eligible,
      payloadSha256: sha,
      sourceRevision: revision,
      localDatasetId: localDatasetId,
    );
  });
}

/// 2026-09-28 계정 규칙: prev 는 현 계정(dataset_key·fingerprint)의 최신 journal 행이다.
/// 파일 단위 report_latest 포인터를 그대로 쓰면 계정 전환 뒤 B의 제출이 건너뛰어진다(PC와 같음).
Future<Map<String, Object?>?> _latestJournal(
  DatabaseExecutor tx,
  String localDatasetId,
  String sourceReportId, {
  String? datasetKey,
  String? fingerprint,
}) async {
  final journals = await tx.rawQuery(
    'SELECT payload_sha256, eligible, report_number, blocked_reason, ack_status, personal_save_state, '
    '(CASE WHEN raw_event_json IS NULL THEN NULL ELSE 1 END) AS raw_event_json FROM source_journal '
    'WHERE local_dataset_id=? AND source_report_id=? AND dataset_key IS ? '
    'AND contributor_fingerprint IS ? ORDER BY source_revision DESC LIMIT 1',
    [localDatasetId, sourceReportId, datasetKey, fingerprint],
  );
  return journals.isEmpty ? null : journals.first;
}

Future<String?> _latestEventId(
  DatabaseExecutor tx,
  String localDatasetId,
  String sourceReportId, {
  String? stagingRunId,
}) async {
  if (stagingRunId != null) {
    final rows = await tx.rawQuery(
      'SELECT event_id FROM report_latest_staging WHERE run_id=? AND source_report_id=?',
      [stagingRunId, sourceReportId],
    );
    if (rows.isNotEmpty) return rows.first['event_id']?.toString();
  }
  final rows = await tx.rawQuery(
    'SELECT event_id FROM report_latest WHERE local_dataset_id=? AND source_report_id=?',
    [localDatasetId, sourceReportId],
  );
  return rows.isEmpty ? null : rows.first['event_id']?.toString();
}

/// 개인 저장 결과를 최신 journal 행에 반영한다.
Future<void> markPersonalSave(
  String? eventId,
  bool ok, {
  CommunityStore? store,
}) async {
  if (eventId == null) return;
  final s = store ?? await CommunityStore.open();
  await s.db.rawUpdate(
    "UPDATE source_journal SET personal_save_state=? WHERE event_id=?",
    [ok ? 'saved' : 'failed', eventId],
  );
}

/// Retired status-only recovery. A status label/time cannot prove the personal
/// raw commit. NormalCaptureBridge performs the exact original-grant recovery.
Future<int> reconcilePendingSaves(
  Future<String?> Function(String sourceReportId) lookupStatusRaw, {
  CommunityStore? store,
  DateTime? now,
}) async {
  throw UnsupportedError('pending_save_requires_exact_raw_provenance');
}
