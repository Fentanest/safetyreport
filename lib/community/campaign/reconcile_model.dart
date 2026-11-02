// M1d reconcile 값 객체와 결과 타입 (설계 v4 + addendum v2).
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

enum ReconcileScope { account, device }

/// 요청 행(K)의 닫힌 phase 집합 (addendum v2 V2-1.2).
enum KPhase {
  prepared,
  sent,
  settled,
  settledStale,
  abandoned;

  String get wire => name;
  static KPhase parse(String v) =>
      KPhase.values.firstWhere((p) => p.name == v);
  bool get isOpen => this == prepared || this == sent;
}

/// 허용 phase 전이 (addendum v2 V2-1.2). 그 밖은 금지.
bool kPhaseTransitionAllowed(KPhase from, KPhase to) {
  switch (from) {
    case KPhase.prepared:
      return to == KPhase.sent ||
          to == KPhase.settled ||
          to == KPhase.settledStale ||
          to == KPhase.abandoned;
    case KPhase.sent:
      return to == KPhase.settled ||
          to == KPhase.settledStale ||
          to == KPhase.abandoned;
    case KPhase.settled:
    case KPhase.settledStale:
    case KPhase.abandoned:
      return false;
  }
}

/// 응답 컨텍스트 attempt k와 현재 attempt의 관계.
enum AttemptRel { eq, lt, gt }

/// attempt k 이름공간에서 rid의 K 행 상태.
enum KState { open, settled, stale, abandoned, foreign }

enum AtRow {
  at1,
  at2,
  at3,
  at4,
  at5,
  at6,
  at7,
  at8,
  at9,
  at10,
  at11,
}

enum AtAction {
  lateIgnore,
  stopCorrupt,
  proceed,
  noOp,
  staleSettle,
  staleHistory,
}

class AtDecision {
  const AtDecision(this.row, this.action, [this.reason]);
  final AtRow row;
  final AtAction action;
  final String? reason;
}

/// scope 결정 (v4 A'.2/A'.3/A'').
sealed class ScopeDecision {
  const ScopeDecision();
}

class ScComplete extends ScopeDecision {
  const ScComplete();
}

class ScPending extends ScopeDecision {
  const ScPending();
}

class ScEmptyTail extends ScopeDecision {
  const ScEmptyTail();
}

class ScSupersede extends ScopeDecision {
  const ScSupersede();
}

class ScWaitManifest extends ScopeDecision {
  const ScWaitManifest();
}

class ScAbsent extends ScopeDecision {
  const ScAbsent();
}

class ScAnomaly extends ScopeDecision {
  const ScAnomaly(this.kind);
  final String kind; // cert|contradiction|empty_missing|shape|cursor|device_block_dropped
}

/// 이 scope는 이번 응답에서 판정하지 않는다(done/stopped/면제 scope).
class ScIgnored extends ScopeDecision {
  const ScIgnored();
}

/// 응답 공통 검증 결과 (v4 A.2).
sealed class CommonVerdict {
  const CommonVerdict();
}

class CommonOk extends CommonVerdict {
  const CommonOk();
}

class CommonMismatch extends CommonVerdict {
  const CommonMismatch(this.reason);
  final String reason;
}

class CommonShape extends CommonVerdict {
  const CommonShape(this.reason);
  final String reason;
}

/// cursor 규칙 위반(account 순회 사슬에만 해당).
class CommonCursor extends CommonVerdict {
  const CommonCursor(this.reason);
  final String reason;
}

/// M1f 분류와 같은 이름의 due 값 (addendum v2 V2-7).
sealed class Due {
  const Due();
}

class RunnableAt extends Due {
  const RunnableAt(this.at);
  final DateTime at;
}

class WaitExternalDue extends Due {
  const WaitExternalDue(this.event);
  final String event;
}

class BlockedDue extends Due {
  const BlockedDue(this.reason);
  final String reason;
}

class NoDue extends Due {
  const NoDue();
}

/// `reconcileStep` 반환 (addendum v2 V2-7.2).
sealed class StepResult {
  const StepResult();
}

class StepIdle extends StepResult {
  const StepIdle();
}

class StepNotReady extends StepResult {
  const StepNotReady(this.reason);
  final String reason;
}

class StepStaleAttempt extends StepResult {
  const StepStaleAttempt();
}

class StepProgress extends StepResult {
  const StepProgress(this.next, {this.stopped = const {}});
  final Due next;
  final Set<ReconcileScope> stopped;
}

class StepSettled extends StepResult {
  const StepSettled({required this.done, required this.terminal});
  final Set<ReconcileScope> done;
  final bool terminal;
}

class StepWait extends StepResult {
  const StepWait(this.until, this.reason);
  final DateTime until;
  final String reason;
}

class StepWaitExternal extends StepResult {
  const StepWaitExternal(this.reason);
  final String reason;
}

class StepStopScopes extends StepResult {
  const StepStopScopes(this.reason);
  final String reason;
}

class StepLostScope extends StepResult {
  const StepLostScope();
}

class StepLostOwner extends StepResult {
  const StepLostOwner();
}

class StepFenced extends StepResult {
  const StepFenced();
}

class StepStorageWait extends StepResult {
  const StepStorageWait(this.until);
  final DateTime until;
}

/// 모든 쓰기 tx의 UnitFence (M1f 최신판). M1f의 UnitFence가 구현한다.
abstract interface class ReconcileUnitGuard {
  Future<bool> valid(DatabaseExecutor tx);
}

class AlwaysValidGuard implements ReconcileUnitGuard {
  const AlwaysValidGuard();
  @override
  Future<bool> valid(DatabaseExecutor tx) async => true;
}
