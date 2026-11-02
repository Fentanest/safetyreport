// 소유자 결과 정규화·합성·의도 digest·재시도 하한 (원문 §6.1, §6.3).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import 'control_types.dart';

/// RunnableAt(t≤now)→Ready, RunnableAt(t>now)→At(t), 그 밖→NoWake.
/// 여섯 유닛의 실행 가능한 것만 합성: Ready가 하나라도 있으면 Ready, 아니면 At 최소, 없으면 None.
PlanGoal aggregateOwnerDue(
  List<OwnerDue> owners,
  int sampleNowMs, {
  String constraintsDigest = 'c0',
}) {
  var ready = false;
  int? minAt;
  for (final o in owners) {
    if (o.kind != 'runnable' || o.atMs == null) continue;
    if (o.atMs! <= sampleNowMs) {
      ready = true;
    } else if (minAt == null || o.atMs! < minAt) {
      minAt = o.atMs;
    }
  }
  if (ready) return PlanGoal(IntentSemantic.ready, sampleNowMs, constraintsDigest);
  if (minAt != null) return PlanGoal(IntentSemantic.at, minAt, constraintsDigest);
  return PlanGoal.none(constraintsDigest);
}

/// canonical `{db_uuid, semantic, abs_due_ms, task, constraints, protocol_version}`.
String intentDigest({
  required String dbUuid,
  required IntentSemantic semantic,
  required int? absDueMs,
  required String constraints,
  String task = 'community-campaign-wake',
  int protocolVersion = 1,
}) {
  final canonical = jsonEncode({
    'abs_due_ms': absDueMs,
    'constraints': constraints,
    'db_uuid': dbUuid,
    'protocol_version': protocolVersion,
    'semantic': semantic.name,
    'task': task,
  });
  return sha256.convert(utf8.encode(canonical)).toString();
}

/// `now+min(base·2^(k-1), cap)` — 실패/무진전 사건 때 한 번만 쓴다.
int backoffAt(int nowMs, int k, ControlConfig c) {
  var d = c.retryBaseMs;
  for (var i = 1; i < k && d < c.retryCapMs; i++) {
    d *= 2;
  }
  if (d > c.retryCapMs) d = c.retryCapMs;
  return nowMs + d;
}
