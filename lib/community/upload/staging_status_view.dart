import 'dart:convert';

/// v3 활성 문맥의 패널 수치: v3 저장소 한 곳에서 계산하고 legacy와 더하지 않는다.
///
/// flavor 분기와 떨어진 순수 함수다. 호출자가 v3 활성 여부를 판단한다
/// (지문 문맥 일치 + 저장된 v3 outcome 존재). 이 함수는 주어진 v3 데이터만
/// 숫자로 옮기고, 비활성이면 null을 돌려줘 기존 legacy 표시를 그대로 둔다.
/// 최근 확인 시각과 저장 건수는 같은 v3 outcome JSON에서 가져온다.
class V3ActivePanelNumbers {
  const V3ActivePanelNumbers({
    required this.pending,
    required this.stored,
    required this.published,
    required this.blocked,
    required this.retryWait,
    this.ackedAt,
  });
  final int pending;
  final int stored;
  final int published;
  final int blocked;
  final int retryWait;
  final String? ackedAt;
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
  return V3ActivePanelNumbers(
    pending: toInt(counts['waiting']),
    stored: toInt(counts['acked']),
    published: toInt(counts['published']),
    blocked: toInt(counts['blocked']),
    retryWait: toInt(counts['waiting']),
    ackedAt: ackedAt is String && ackedAt.isNotEmpty ? ackedAt : null,
  );
}
