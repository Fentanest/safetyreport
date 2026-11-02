// M1f 제어 원장 값 타입 (정본: .team/reports/m1f-core-astra.md).
library;

import 'dart:convert';

enum ControlHealth { cold, recovering, ready, fault }

enum BarrierState { held, stale, released }

enum PartState { reserved, running, revoking, fenced, ended }

enum PermitKind { businessWrite, communityPrepare, personalDestructive, dbReset }

enum PermitState { granted, inUse, closed }

enum IntentSemantic { ready, at, none }

enum IntentState { current, consumed, obsolete }

enum DeliveryState { pending, applying, applied, claimed, finished, retired }

/// WorkManager 관측 (같은 request UUID). 조회 실패는 absent가 아니다.
enum WorkObs {
  absent,
  enqueued,
  blocked,
  running,
  succeeded,
  failed,
  cancelled,
  queryFailed,
  corrupt,
}

/// 모든 연산의 결과: 상태 문자열 + 작은 데이터. G4 재호출은 저장된 값을 돌려준다.
class Res {
  const Res(this.status, [this.data = const {}]);
  final String status;
  final Map<String, Object?> data;

  bool get ok => const {
    'Ok',
    'Acquired',
    'Granted',
    'FirstExecutionGrant',
    'Drained',
    'DrainedFenced',
    'Applied',
    'Claimed',
  }.contains(status);

  String encode() => jsonEncode({'s': status, 'd': data});

  static Res decode(String text) {
    final m = jsonDecode(text) as Map;
    return Res(m['s'] as String, (m['d'] as Map).cast<String, Object?>());
  }

  Res withReplay() => Res(status, {...data, 'replay': true});

  @override
  String toString() => 'Res($status, $data)';
}

/// 소유자 결과의 정규화 입력 (§6.1).
class OwnerDue {
  const OwnerDue.runnableAt(this.atMs) : kind = 'runnable';
  const OwnerDue.noWake() : kind = 'none', atMs = null;
  final String kind;
  final int? atMs;
}

/// 합성된 목표.
class PlanGoal {
  const PlanGoal(this.semantic, this.absDueMs, this.constraintsDigest);
  const PlanGoal.none([String digest = 'c0'])
    : semantic = IntentSemantic.none,
      absDueMs = null,
      constraintsDigest = digest;
  final IntentSemantic semantic;
  final int? absDueMs;
  final String constraintsDigest;
}

class ControlConfig {
  const ControlConfig({
    this.barrierTtlMs = 60000,
    this.evaluationDelayMs = 30000,
    this.retryBaseMs = 30000,
    this.retryCapMs = 15 * 60000,
    this.maxPlanRetries = 3,
    this.applyBackoffMs = 30000,
    this.maxSeq = 0x7fffffffffffffff,
    this.maxRows = 100000,
  });
  final int barrierTtlMs;
  final int evaluationDelayMs;
  final int retryBaseMs;
  final int retryCapMs;
  final int maxPlanRetries;
  final int applyBackoffMs;
  final int maxSeq;
  final int maxRows;
}
