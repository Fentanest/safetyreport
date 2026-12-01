import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../community_store.dart' show isoUtc;
import '../v3/normal_backlog.dart' show NormalUploadBacklogCancelled;
import '../v3/normal_observation.dart' show normalContributor;
import '../v3/persistence.dart' show v3StateScope;

/// The validated ACK and its confirmation time commit together, even if the
/// upload slice later fails or has yet to write its run summary.
Future<String?> readV3LastStorageConfirmation(
  DatabaseExecutor db, {
  required String? owner,
  required String local,
  required Map<String, Object?> context,
  bool Function()? isCancelled,
}) async {
  void checkCancelled() => NormalUploadBacklogCancelled.check(isCancelled);
  checkCancelled();
  if (owner == null ||
      normalContributor(owner) != context['contributor_fingerprint'] ||
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
      )).isEmpty) {
    return null;
  }
  checkCancelled();
  final rows = await db.rawQuery(
    r'''SELECT MAX(json_extract(record, '$.finalized_at_ms')) AS confirmed
    FROM (
      SELECT CASE WHEN json_valid(value) THEN value ELSE '{}' END AS record
      FROM v3_client_state
      WHERE scope=? AND key >= 'tracking:' AND key < 'tracking;'
    )
    WHERE json_extract(record, '$.purpose')='upload'
      AND json_extract(record, '$.account_id')=?
      AND json_extract(record, '$.dataset_key')=?
      AND json_extract(record, '$.binding.consent_grant_id')=?
      AND json_extract(record, '$.binding.connection_id')=?
      AND json_extract(record, '$.binding.writer_epoch')=?
      AND json_extract(record, '$.ack.results[0].durable')=1
      AND json_extract(record, '$.ack.results[0].status')
        IN ('stored','duplicate','attestation_promoted')
      AND json_type(record, '$.finalized_at_ms')='integer'
    ''',
    [
      v3StateScope(owner: owner, dataset: context['dataset_key'], local: local),
      owner,
      context['dataset_key'],
      context['consent_grant_id'],
      context['connection_id'],
      context['writer_epoch'],
    ],
  );
  checkCancelled();
  final ms = rows.single['confirmed'] as int?;
  return ms == null
      ? null
      : isoUtc(DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true));
}

/// v3 활성 문맥의 패널 수치: v3 저장소 한 곳에서 계산하고 legacy와 더하지 않는다.
///
/// flavor 분기와 떨어진 순수 함수다. 호출자가 v3 활성 여부를 판단한다
/// (지문 문맥 일치 + 저장된 v3 outcome 존재). 이 함수는 주어진 v3 데이터만
/// 숫자로 옮기고, 비활성이면 null을 돌려줘 기존 legacy 표시를 그대로 둔다.
/// 최근 확인 시각·저장 건수·다음 재시도는 같은 v3 outcome JSON에서 가져온다.
class V3ActivePanelNumbers {
  const V3ActivePanelNumbers({
    required this.stored,
    required this.published,
    required this.blocked,
    required this.retryWait,
    this.nextRetryAt,
    this.ackedAt,
    this.timeUnknown = false,
  });
  final int stored;
  final int published;
  final int blocked;
  final int retryWait;
  final String? nextRetryAt;
  final String? ackedAt;

  /// 옛 형식(outcome에 acked_at 없음)인데 저장 건수가 있으면 확인 시각을
  /// 모른다고 표시한다. "기록 없음"과 "저장 N건"을 동시에 내지 않기 위해서다.
  final bool timeUnknown;
}

/// 저장된 v3 outcome JSON을 활성 문맥에 대해 해석한다.
///
/// `savedJson`은 upload 완료 때 저장한 `v3_status:<fingerprint>` 값이다.
/// 문맥 4키(dataset_key·connection_id·consent_grant_id·writer_epoch) 중
/// 하나라도 다르면 null이다.
V3ActivePanelNumbers? parseV3ActiveNumbers({
  required String? savedJson,
  required Map<String, Object?> activeCtx,
}) {
  if (savedJson == null) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(savedJson);
  } catch (_) {
    return null;
  }
  if (decoded is! Map) return null;
  final saved = decoded.cast<String, Object?>();
  final previous = saved['context'];
  if (previous is! Map) return null;
  for (final k in [
    'dataset_key',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
  ]) {
    if (previous[k] != activeCtx[k]) return null;
  }
  final counts = saved['counts'];
  if (counts is! Map) return null;
  int toInt(Object? v) => (v as num?)?.toInt() ?? 0;
  final ackedAt = saved['acked_at'];
  final stored = toInt(counts['acked']);
  final nextRetryAt = saved['next_retry_at'];
  return V3ActivePanelNumbers(
    stored: stored,
    published: toInt(counts['published']),
    blocked: toInt(counts['blocked']),
    retryWait: toInt(counts['waiting']),
    nextRetryAt:
        nextRetryAt is String && nextRetryAt.isNotEmpty ? nextRetryAt : null,
    ackedAt: ackedAt is String && ackedAt.isNotEmpty ? ackedAt : null,
    timeUnknown: stored > 0 && (ackedAt is! String || ackedAt.isEmpty),
  );
}
