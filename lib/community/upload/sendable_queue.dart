/// Shared definition of "a row this installation can still send" (이슈 176).
///
/// The legacy uploader, `ClientNotice` and the maintenance queue judgement all
/// read the same SQL pieces here instead of keeping private copies. Extraction
/// is intentionally byte-identical: see
/// `test/community/upload/sendable_queue_test.dart`.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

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

String _inPlaceholders(Iterable<Object?> values) =>
    values.isEmpty ? '' : '(${values.map((_) => '?').join(',')})';

/// Sticky-v3 sealed scopes (P2-A): (account fingerprint, dataset) pairs,
/// plus legacy dataset-wide seals whose activation value predates the
/// recorded fingerprint. A legacy row is sealed when its OWN original scope
/// matches — the seal is never re-derived from the current session, so an
/// owner switch cannot unseal the previous owner's outbox.
Future<SealedScopes> readSealedScopes(DatabaseExecutor db) async {
  try {
    final rows = await db.rawQuery(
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
String sealedScopeCondition(
  SealedScopes sealed,
  List<Object?> args, {
  required String datasetCol,
  required String fpCol,
}) {
  final parts = <String>[];
  if (sealed.legacyDatasets.isNotEmpty) {
    parts.add('$datasetCol IN ${_inPlaceholders(sealed.legacyDatasets)}');
    args.addAll(sealed.legacyDatasets);
  }
  sealed.fpDatasets.forEach((fp, datasets) {
    if (datasets.isEmpty) return;
    parts.add(
      '($fpCol IS ?'
      ' AND $datasetCol IN ${_inPlaceholders(datasets)})',
    );
    args.add(fp);
    args.addAll(datasets);
  });
  if (parts.isEmpty) return '';
  return '($datasetCol IS NOT NULL AND (${parts.join(' OR ')}))';
}

/// journal 조인 SELECT용 봉인 제외 조각(별칭 [alias]). 비어 있으면 ''라서
/// 봉인 없음 때 SQL이 바이트 단위로 같다. 인자는 [args]에 덧붙인다.
/// NULL fingerprint/dataset 행은 귀속을 알 수 없어 제외하지 않는다.
String sealedJournalExclusion(
  SealedScopes sealed,
  List<Object?> args,
  String alias,
) {
  final cond = sealedScopeCondition(
    sealed,
    args,
    datasetCol: '$alias.dataset_key',
    fpCol: '$alias.contributor_fingerprint',
  );
  if (cond.isEmpty) return '';
  return ' AND NOT ($cond)';
}

/// outbox 단독 UPDATE용 봉인 제외 조각. 인자는 [args]에 덧붙인다.
String sealedOutboxExclusion(SealedScopes sealed, List<Object?> args) {
  final cond = sealedScopeCondition(
    sealed,
    args,
    datasetCol: 'dataset_key',
    fpCol: 'contributor_fingerprint',
  );
  if (cond.isEmpty) return '';
  return ' AND event_id NOT IN (SELECT event_id FROM source_journal'
      ' WHERE $cond)';
}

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

/// L2: 426 `client_upgrade_required` 로 막아 둔 행을 표식이 풀릴 때 되살리는
/// 조건. `ClientNotice._releaseRows` 와 재확인 대기열 판정이 함께 쓴다. 이
/// 조건에 걸리는 행은 표식이 풀리면 legacy 업로더가 고를 수 있게 되므로,
/// 재확인 판정에서도 「지금 고를 수 있는 행」으로 본다.
const String clientUpgradeJournalBlockedReason =
    'blocked:client_upgrade_required';
const String clientUpgradeOutboxErrorCode = 'client_upgrade_required';
const Set<String> clientUpgradeRevivableOutboxStates = {
  'blocked',
  'retry_wait',
};
final String clientUpgradeRevivableOutboxStatesIn =
    '(${clientUpgradeRevivableOutboxStates.map((s) => "'$s'").join(',')})';

/// L3: outbox 행이 없고 아직 ACK 받지 않은 journal 을 다시 enqueue 하는
/// 조건(`_enqueueUnacked`). `sealedExclusion` 은 `sealedJournalExclusion` 의
/// 결과(봉인 없음이면 '')를 그대로 넣는다.
String legacyReenqueueableQuery(String sealedExclusion) =>
    '''
SELECT j.event_id AS event_id FROM source_journal j
LEFT JOIN outbox o ON o.event_id = j.event_id
WHERE o.event_id IS NULL AND j.ack_status IS NULL AND j.blocked_reason IS NULL
AND j.project_namespace = ? AND j.contributor_fingerprint = ?
AND j.connection_id = ? AND j.consent_grant_id = ?$sealedExclusion
AND NOT EXISTS (
  SELECT 1 FROM source_journal replacement
  WHERE replacement.local_dataset_id=j.local_dataset_id
    AND replacement.source_report_id=j.source_report_id
    AND replacement.event_type='reshare' AND replacement.source_revision>j.source_revision
    AND replacement.project_namespace=j.project_namespace AND replacement.dataset_key IS j.dataset_key
    AND replacement.contributor_fingerprint IS j.contributor_fingerprint
    AND replacement.consent_grant_id IS j.consent_grant_id
)
''';

/// UC-1 영수증(UUID) 형식의 SQLite GLOB — upload_policy 의 UUID 규칙과 같다(PC `RECEIPT_GLOB`).
final String receiptGlob = [
  8,
  4,
  4,
  4,
  12,
].map((n) => '[0-9a-f]' * n).join('-');

/// `_enqueueUnacked`가 durable 확인 없이 완료로 적힌 행을 다시 확인받기 위해
/// `ack_status`를 NULL로 되돌리는 상태 목록. P1 L3도 같은 집합을 본다.
const Set<String> legacyReceiptRepairAckStates = {
  'accepted',
  'duplicate',
  'no_change',
  'stale_ignored',
  'quarantined',
};

String legacyReceiptRepairAckStatesIn(Set<String> states) =>
    '(${states.map((s) => "'$s'").join(',')})';

final String legacyReceiptRepairAckStatesSql = legacyReceiptRepairAckStatesIn(
  legacyReceiptRepairAckStates,
);

/// 이슈 178: `rotateDataset('full_resync')` 로 **물러난 local** 의 행이 지금 local
/// 의 같은 신고 사본에 의해 대체(superseded)됐는지 판정하는 조건.
///
/// [alias] 행이 물러난 local(`local_dataset_id IS NOT ?` = [currentLocal])일 때,
/// 같은 `(source_report_id, project_namespace, dataset_key,
/// contributor_fingerprint, connection_id, consent_grant_id)` 범위에서 비차단
/// (`blocked_reason IS NULL OR blocked_reason = ''`) 행 `sup` 이 다음이면
/// [alias] 는 이미 대체된 옛 사본이므로 legacy 전송·집계·복구 대상에서 뺀다:
/// - `sup.local_dataset_id = currentLocal` (지금 local 의 같은 신고), 또는
/// - `sup.local_dataset_id IS NOT alias.local_dataset_id AND
///    sup.source_revision > alias.source_revision` (다른 local 이 더 새 revision).
///
/// 지금 local 에 같은 신고가 **없는** 물러난 local 행(예: 옛 local 에만 남은
/// 미전송 신고)은 대체가 아니므로 계속 보낼 수 있다 — 자료 유실 금지
/// (P2-B option (a)). [currentLocal] 이 비어 있으면 아무것도 제외하지 않는다('').
/// 인자는 [args]에 덧붙인다.
String legacyRetiredLocalSupersededCondition(
  String alias,
  List<Object?> args,
  String currentLocal,
) {
  if (currentLocal.isEmpty) return '';
  args.add(currentLocal);
  args.add(currentLocal);
  return '($alias.local_dataset_id IS NOT ? AND EXISTS ('
      'SELECT 1 FROM source_journal sup WHERE '
      'sup.source_report_id IS $alias.source_report_id'
      ' AND sup.project_namespace IS $alias.project_namespace'
      ' AND sup.dataset_key IS $alias.dataset_key'
      ' AND sup.contributor_fingerprint IS $alias.contributor_fingerprint'
      ' AND sup.connection_id IS $alias.connection_id'
      ' AND sup.consent_grant_id IS $alias.consent_grant_id'
      " AND (sup.blocked_reason IS NULL OR sup.blocked_reason='')"
      ' AND (sup.local_dataset_id IS ?'
      ' OR (sup.local_dataset_id IS NOT $alias.local_dataset_id'
      ' AND sup.source_revision > $alias.source_revision))))';
}

/// [legacyRetiredLocalSupersededCondition] 의 제외 조각(` AND NOT (...)`).
String legacyRetiredLocalSupersededExclusion(
  String alias,
  List<Object?> args,
  String currentLocal,
) {
  final condition =
      legacyRetiredLocalSupersededCondition(alias, args, currentLocal);
  return condition.isEmpty ? '' : ' AND NOT $condition';
}

/// P1용 L3: outbox가 없고, 아직 ACK가 없거나 영수증 형식이 틀려
/// `_enqueueUnacked`가 다시 넣을 수 있는 journal. 426 해제로
/// `client_upgrade_required`가 풀린 행도 포함한다.
String legacyReenqueueableP1Query(String sealedExclusion) =>
    '''
SELECT j.event_id AS event_id FROM source_journal j
LEFT JOIN outbox o ON o.event_id = j.event_id
WHERE o.event_id IS NULL
AND (j.ack_status IS NULL OR (j.ack_status IN $legacyReceiptRepairAckStatesSql
  AND (j.receipt_id IS NULL OR j.receipt_id NOT GLOB ?)))
AND (j.blocked_reason IS NULL OR j.blocked_reason IS ?)
AND j.project_namespace = ? AND j.contributor_fingerprint = ?
AND j.connection_id = ? AND j.consent_grant_id = ?$sealedExclusion
AND NOT EXISTS (
  SELECT 1 FROM source_journal replacement
  WHERE replacement.local_dataset_id=j.local_dataset_id
    AND replacement.source_report_id=j.source_report_id
    AND replacement.event_type='reshare' AND replacement.source_revision>j.source_revision
    AND replacement.project_namespace=j.project_namespace AND replacement.dataset_key IS j.dataset_key
    AND replacement.contributor_fingerprint IS j.contributor_fingerprint
    AND replacement.consent_grant_id IS j.consent_grant_id
)
''';
