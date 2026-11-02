// M1d 순수 판정 함수 (설계 v4 §A'/§A''/§C'', addendum v2 V2-1·V2-2·V2-5).
//
// 저장·HTTP를 모른다. 입력은 이미 파싱된 응답 map과 로컬 고정값이고, 출력은
// 결정 값이다. 결정표 열거 시험은 이 함수를 직접 부른다.
library;

import 'reconcile_constants.dart';
import 'reconcile_model.dart';

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

// ---------------------------------------------------------------------------
// AT 결정표 (addendum v2 V2-1.3): (T, R, Kx) 30조합 → 11행
// ---------------------------------------------------------------------------

AtDecision classifyAttempt({
  required bool terminal,
  required AttemptRel rel,
  required KState kx,
}) {
  if (terminal) return const AtDecision(AtRow.at1, AtAction.lateIgnore);
  switch (rel) {
    case AttemptRel.gt:
      return const AtDecision(
          AtRow.at2, AtAction.stopCorrupt, 'attempt_regress');
    case AttemptRel.eq:
      switch (kx) {
        case KState.open:
          return const AtDecision(AtRow.at3, AtAction.proceed);
        case KState.settled:
          return const AtDecision(AtRow.at4, AtAction.noOp);
        case KState.foreign:
          return const AtDecision(AtRow.at5, AtAction.lateIgnore);
        case KState.abandoned:
          return const AtDecision(AtRow.at6, AtAction.lateIgnore);
        case KState.stale:
          return const AtDecision(AtRow.at7, AtAction.stopCorrupt, 'k_state');
      }
    case AttemptRel.lt:
      switch (kx) {
        case KState.open:
          return const AtDecision(AtRow.at8, AtAction.staleSettle);
        case KState.abandoned:
          return const AtDecision(AtRow.at9, AtAction.staleHistory);
        case KState.foreign:
          return const AtDecision(AtRow.at10, AtAction.staleHistory);
        case KState.settled:
        case KState.stale:
          return const AtDecision(AtRow.at11, AtAction.noOp);
      }
  }
}

AttemptRel attemptRel(int k, int current) =>
    k == current ? AttemptRel.eq : (k < current ? AttemptRel.lt : AttemptRel.gt);

KState kStateOf(KPhase? phase, {required bool rowExists}) {
  if (!rowExists || phase == null) return KState.foreign;
  switch (phase) {
    case KPhase.prepared:
    case KPhase.sent:
      return KState.open;
    case KPhase.settled:
      return KState.settled;
    case KPhase.settledStale:
      return KState.stale;
    case KPhase.abandoned:
      return KState.abandoned;
  }
}

// ---------------------------------------------------------------------------
// 응답 접근 보조
// ---------------------------------------------------------------------------

bool _isCount(Object? v) => v is int && v >= 0 && v <= 9007199254740991;

Map<String, Object?>? _map(Object? v) =>
    v is Map ? v.cast<String, Object?>() : null;

List<String> missingKeys(Map<String, Object?> r) {
  final m = r['missing'];
  if (m is! List) return const [];
  return [
    for (final e in m)
      if (e is Map && e['source_report_key'] is String)
        e['source_report_key'] as String,
  ];
}

// ---------------------------------------------------------------------------
// 단계 1 — 공통 검증 (echo → shape) 과 cursor 사슬 규칙
// ---------------------------------------------------------------------------

class CommonCtx {
  const CommonCtx({
    required this.generation,
    required this.manifestVersion,
    required this.runId,
  });
  final int generation;
  final String manifestVersion;
  final String runId;
}

const _topRequired = [
  'protocol',
  'campaign_generation',
  'manifest_version',
  'run_id',
  'state',
  'scope',
  'target_count',
  'covered_count',
  'approved_exclusion_count',
  'unresolved_count',
  'next_cursor',
  'missing',
  'certificate',
];
const _states = [
  'manifest_incomplete',
  'pending',
  'superseded_waiting',
  'complete'
];
const _reasons = [
  'raw_missing',
  'unresolved',
  'parse_pending',
  'parse_failed',
  'needs_source_device',
  'superseded',
];

bool countsConsistent(Map<String, Object?> m) {
  final t = m['target_count'],
      c = m['covered_count'],
      a = m['approved_exclusion_count'],
      u = m['unresolved_count'];
  if (!_isCount(t) || !_isCount(c) || !_isCount(a) || !_isCount(u)) return false;
  return (t as int) == (c as int) + (a as int) + (u as int);
}

/// echo → shape. 통과하면 [CommonOk]. certificate/device 내부의 모양 오류는
/// scope별 판정(Anomaly(cert) 등)이므로 여기서 보지 않는다.
CommonVerdict validateCommon(Map<String, Object?> r, CommonCtx ctx) {
  for (final f in _topRequired) {
    if (!r.containsKey(f)) return CommonShape('missing:$f');
  }
  if (r['protocol'] != 3) return const CommonShape('protocol');
  if (r['campaign_generation'] is! int) return const CommonShape('generation');
  // (1) echo 결합
  if (r['campaign_generation'] != ctx.generation ||
      r['manifest_version'] != ctx.manifestVersion ||
      r['run_id'] != ctx.runId) {
    return const CommonMismatch('echo');
  }
  // (2) shape
  if (!_states.contains(r['state'])) return const CommonShape('state');
  if (r['scope'] is! String) return const CommonShape('scope');
  if (!countsConsistent(r)) return const CommonShape('counts');
  final nc = r['next_cursor'];
  if (nc != null && (nc is! String || nc.isEmpty || nc.length > 200)) {
    return const CommonShape('next_cursor');
  }
  final missing = r['missing'];
  if (missing is! List || missing.length > reconcileMissingPageSize) {
    return const CommonShape('missing');
  }
  for (final e in missing) {
    if (e is! Map) return const CommonShape('missing_entry');
    final key = e['source_report_key'];
    if (key is! String || !_hex64.hasMatch(key)) {
      return const CommonShape('missing_key');
    }
    for (final f in ['raw_sha256', 'supplement_sha256']) {
      final v = e[f];
      if (v != null && (v is! String || !_hex64.hasMatch(v))) {
        return const CommonShape('missing_hash');
      }
    }
    final rev = e['content_revision'];
    if (rev != null && (!_isCount(rev) || (rev as int) < 1)) {
      return const CommonShape('missing_revision');
    }
    if (!_reasons.contains(e['reason'])) {
      return const CommonShape('missing_reason');
    }
  }
  final cert = r['certificate'];
  if (cert != null && cert is! Map) return const CommonShape('certificate');
  final device = r['device'];
  if (device != null) {
    if (device is! Map) return const CommonShape('device');
    for (final f in [
      'target_count',
      'covered_count',
      'approved_exclusion_count',
      'unresolved_count',
      'certificate',
      'state'
    ]) {
      if (!device.containsKey(f)) return const CommonShape('device_field');
    }
    if (!countsConsistent(device.cast<String, Object?>())) {
      return const CommonShape('device_counts');
    }
    if (device['state'] != 'pending' && device['state'] != 'complete') {
      return const CommonShape('device_state');
    }
    final dc = device['certificate'];
    if (dc != null && dc is! Map) return const CommonShape('device_cert');
  }
  return const CommonOk();
}

/// 순회 사슬 상태 (한 `trav_id` 안).
class TravState {
  const TravState({
    required this.travId,
    required this.consumedCursors,
    required this.pageNo,
    required this.u0,
    required this.expectedPages,
    this.firstTarget,
    this.firstUnresolved,
  });
  final String travId;
  final Set<String> consumedCursors;

  /// 이 순회에서 이미 정착된 페이지 수 (이번 응답 전).
  final int pageNo;
  final int u0;
  final int expectedPages;
  final int? firstTarget;
  final int? firstUnresolved;
}

int expectedPagesFor(int u0) =>
    u0 <= 0 ? 1 : ((u0 + reconcileMissingPageSize - 1) ~/ reconcileMissingPageSize);

/// account 페이지 사슬의 cursor 규칙 (v3 §C'.4, v4 §C''). 위반 사유 또는 null.
/// 같은 request_id 재생은 호출 전에 걸러져 여기 오지 않는다.
String? cursorViolation(
  Map<String, Object?> r, {
  required String? requestCursor,
  required TravState trav,
}) {
  final state = r['state'];
  final nc = r['next_cursor'] as String?;
  final keys = missingKeys(r);
  if (nc != null && !_hex64.hasMatch(nc)) return 'cursor_shape';
  String? prev = requestCursor;
  for (final k in keys) {
    if (prev != null && k.compareTo(prev) <= 0) return 'missing_order';
    prev = k;
  }
  if (nc != null) {
    if (requestCursor != null && nc.compareTo(requestCursor) <= 0) {
      return 'cursor_regress';
    }
    if (keys.isNotEmpty && nc.compareTo(keys.last) < 0) return 'cursor_before_missing';
    if (trav.consumedCursors.contains(nc)) return 'cursor_repeat';
  }
  if (state == 'pending' && keys.isEmpty && nc != null) {
    return 'cursor_empty_with_next';
  }
  // 합집합이 안 변했는데 페이지 상한(E+2)을 넘음 (union change는 별도 규칙).
  if (state == 'pending' &&
      trav.pageNo + 1 > trav.expectedPages + 2 &&
      !unionChanged(r, trav)) {
    return 'page_budget';
  }
  return null;
}

/// 첫 응답과 target/unresolved가 다르면 합집합이 순회 도중 바뀐 것이다.
bool unionChanged(Map<String, Object?> r, TravState trav) {
  if (trav.firstTarget == null || trav.pageNo == 0) return false;
  return r['target_count'] != trav.firstTarget ||
      r['unresolved_count'] != trav.firstUnresolved;
}

// ---------------------------------------------------------------------------
// 단계 2 — scope별 독립 결정
// ---------------------------------------------------------------------------

/// account 결정표 (v4 A'.2 + A''.2). [okc]=certificate가 있고 검증을 통과.
/// [c0]=이 응답을 만든 요청의 cursor가 null(순회 첫 페이지).
ScopeDecision decideAccount(
  Map<String, Object?> r, {
  required bool okc,
  required bool c0,
}) {
  final s = r['state'];
  final u0 = r['unresolved_count'] == 0;
  final cert = r['certificate'] != null;
  final miss0 = (r['missing'] as List).isEmpty;
  final nc0 = r['next_cursor'] == null;
  switch (s) {
    case 'complete':
      if (!u0) return const ScAnomaly('contradiction');
      if (cert && okc) return const ScComplete();
      return const ScAnomaly('cert');
    case 'pending':
      if (u0 || cert) return const ScAnomaly('contradiction');
      if (!(miss0 && nc0)) return const ScPending();
      return c0 ? const ScAnomaly('empty_missing') : const ScEmptyTail();
    case 'superseded_waiting':
      return cert ? const ScAnomaly('contradiction') : const ScSupersede();
    case 'manifest_incomplete':
      return cert ? const ScAnomaly('contradiction') : const ScWaitManifest();
  }
  return const ScAnomaly('shape');
}

/// device 결정표 (v4 A'.3). 블록이 없으면 Absent.
ScopeDecision decideDevice(Map<String, Object?>? device, {required bool okc}) {
  if (device == null) return const ScAbsent();
  final u0 = device['unresolved_count'] == 0;
  final cert = device['certificate'] != null;
  switch (device['state']) {
    case 'complete':
      if (!u0) return const ScAnomaly('contradiction');
      return (cert && okc) ? const ScComplete() : const ScAnomaly('cert');
    case 'pending':
      if (!u0 && !cert) return const ScPending();
      return const ScAnomaly('contradiction');
  }
  return const ScAnomaly('shape');
}

// ---------------------------------------------------------------------------
// scope 상태 (addendum v2 V2-2)
// ---------------------------------------------------------------------------

class ScopeState {
  const ScopeState({
    this.done = false,
    this.stopped = false,
    this.stopReason,
    this.failCount = 0,
    this.failRids = const [],
  });

  factory ScopeState.fromJson(Map<String, Object?>? j) => j == null
      ? const ScopeState()
      : ScopeState(
          done: j['done'] == true,
          stopped: j['stopped'] == true,
          stopReason: j['stop_reason'] as String?,
          failCount: (j['fail_count'] as num?)?.toInt() ?? 0,
          failRids: [for (final e in (j['fail_rids'] as List? ?? const [])) '$e'],
        );

  final bool done;
  final bool stopped;
  final String? stopReason;
  final int failCount;
  final List<String> failRids;

  Map<String, Object?> toJson() => {
        'done': done,
        'stopped': stopped,
        'stop_reason': stopReason,
        'fail_count': failCount,
        'fail_rids': failRids,
      };

  ScopeState copy({
    bool? done,
    bool? stopped,
    String? stopReason,
    int? failCount,
    List<String>? failRids,
  }) =>
      ScopeState(
        done: done ?? this.done,
        stopped: stopped ?? this.stopped,
        stopReason: stopReason ?? this.stopReason,
        failCount: failCount ?? this.failCount,
        failRids: failRids ?? this.failRids,
      );
}

/// Anomaly 카운터 (v3 §C'.5): 서로 다른 request_id당 +1, 같은 rid 재생 +0.
/// 3에 닿으면 그 scope만 stopped. [forceStop]은 cert_content_changed 격리.
({ScopeState state, bool counted}) applyAnomaly(
  ScopeState s,
  String rid,
  String kind, {
  bool forceStop = false,
}) {
  if (s.stopped && !forceStop) return (state: s, counted: false);
  if (s.failRids.contains(rid) && !forceStop) return (state: s, counted: false);
  final rids = s.failRids.contains(rid) ? s.failRids : [...s.failRids, rid];
  final count = forceStop ? reconcileAnomalyLimit : s.failCount + 1;
  final stop = count >= reconcileAnomalyLimit;
  return (
    state: s.copy(
      failCount: count,
      failRids: rids,
      stopped: stop,
      stopReason: stop ? kind : s.stopReason,
    ),
    counted: true,
  );
}

// ---------------------------------------------------------------------------
// device 추적 (v3 B'.1 + addendum v2 V2-5)
// ---------------------------------------------------------------------------

class DevState {
  const DevState({
    this.state = 'never_seen',
    this.absentRids = const [],
    this.absentPre = 0,
    this.exempt,
  });
  factory DevState.fromJson(Map<String, Object?>? j) => j == null
      ? const DevState()
      : DevState(
          state: j['state'] as String? ?? 'never_seen',
          absentRids: [for (final e in (j['absent_rids'] as List? ?? const [])) '$e'],
          absentPre: (j['absent_pre'] as num?)?.toInt() ?? 0,
          exempt: (j['exempt'] as Map?)?.cast<String, Object?>(),
        );
  final String state; // never_seen|pending_seen|anomaly_seen|done
  final List<String> absentRids;
  final int absentPre;
  final Map<String, Object?>? exempt;
  int get absentCount => absentRids.length;
  bool get exempted => exempt != null;

  Map<String, Object?> toJson() => {
        'state': state,
        'absent_rids': absentRids,
        'absent_pre': absentPre,
        'exempt': exempt,
      };
  DevState copy({
    String? state,
    List<String>? absentRids,
    int? absentPre,
    Map<String, Object?>? exempt,
  }) =>
      DevState(
        state: state ?? this.state,
        absentRids: absentRids ?? this.absentRids,
        absentPre: absentPre ?? this.absentPre,
        exempt: exempt ?? this.exempt,
      );
}

/// device 블록이 없는 응답(Absent) 처리.
/// - `pending_seen`/`anomaly_seen` 이후의 Absent는 Anomaly(device_block_dropped).
/// - `never_seen`: `done:account`가 **이 정착 tx 시작 시점에** 이미 참일 때만 센다.
///   그 전의 Absent는 진단용 `absentPre`만 올린다 (addendum v2 V2-5).
({DevState dev, bool droppedAnomaly}) applyAbsent(
  DevState dev,
  String rid, {
  required bool accountDoneAtStart,
}) {
  if (dev.state == 'pending_seen' || dev.state == 'anomaly_seen') {
    return (dev: dev, droppedAnomaly: true);
  }
  if (dev.state == 'done') return (dev: dev, droppedAnomaly: false);
  if (!accountDoneAtStart) {
    return (dev: dev.copy(absentPre: dev.absentPre + 1), droppedAnomaly: false);
  }
  if (dev.absentRids.contains(rid)) return (dev: dev, droppedAnomaly: false);
  return (
    dev: dev.copy(absentRids: [...dev.absentRids, rid]),
    droppedAnomaly: false,
  );
}

/// 면제 성립 조건 (v4 B'.2 + addendum v2 V2-5).
bool exemptionReady(DevState dev, {required bool accountDone}) =>
    accountDone &&
    dev.state == 'never_seen' &&
    dev.absentCount >= reconcileAbsentExemptCount &&
    !dev.exempted;

/// terminal 조건: `done:account ∧ (done:device ∨ 면제)`.
bool terminalReached({
  required bool accountDone,
  required bool deviceDone,
  required bool deviceExempted,
}) =>
    accountDone && (deviceDone || deviceExempted);

// ---------------------------------------------------------------------------
// runnable scope / 요청 모양 (addendum v2 V2-2.1)
// ---------------------------------------------------------------------------

Set<ReconcileScope> runnableScopes({
  required ScopeState account,
  required ScopeState device,
  required DevState dev,
}) =>
    {
      if (!account.done && !account.stopped) ReconcileScope.account,
      if (!device.done && !device.stopped && !dev.exempted)
        ReconcileScope.device,
    };

enum RequestShape { none, accountChain, deviceOnly }

RequestShape requestShapeFor(Set<ReconcileScope> r) {
  if (r.contains(ReconcileScope.account)) return RequestShape.accountChain;
  if (r.contains(ReconcileScope.device)) return RequestShape.deviceOnly;
  return RequestShape.none;
}

// ---------------------------------------------------------------------------
// 시간 규칙
// ---------------------------------------------------------------------------

Duration pollDelay(int k) {
  final ms = reconcilePollBase.inMilliseconds * (1 << (k > 20 ? 20 : k));
  final d = Duration(milliseconds: ms);
  return d > reconcilePollMax ? reconcilePollMax : d;
}

Duration churnBackoff(int restarts) {
  final over = restarts - reconcileRestartLimit;
  final n = over < 0 ? 0 : (over > 10 ? 10 : over);
  final d = Duration(
      milliseconds: reconcileChurnBackoffBase.inMilliseconds * (1 << n));
  return d > reconcileChurnBackoffMax ? reconcileChurnBackoffMax : d;
}

Map<String, Object?>? deviceBlock(Map<String, Object?> r) => _map(r['device']);
