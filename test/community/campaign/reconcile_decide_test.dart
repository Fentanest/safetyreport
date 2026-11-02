// M1d 순수 판정 시험: AT 30조합, account/device 표, cursor 규칙, device 추적.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_decide.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';

Map<String, Object?> resp({
  String state = 'pending',
  int unresolved = 2,
  Object? cert,
  List<String> missing = const [],
  String? next,
}) =>
    {
      'state': state,
      'unresolved_count': unresolved,
      'certificate': cert,
      'missing': [for (final k in missing) {'source_report_key': k}],
      'next_cursor': next,
    };

void main() {
  test('AT 표: (T,R,Kx) 30조합이 11행 중 정확히 한 행 (모델 없이 직접)', () {
    final seen = <AtRow, int>{};
    var combos = 0;
    for (final t in [true, false]) {
      for (final rel in AttemptRel.values) {
        for (final kx in KState.values) {
          final d = classifyAttempt(terminal: t, rel: rel, kx: kx);
          seen[d.row] = (seen[d.row] ?? 0) + 1;
          combos++;
        }
      }
    }
    expect(combos, 30);
    expect(seen.values.reduce((a, b) => a + b), 30);
    expect(seen.keys.toSet(), AtRow.values.toSet());
    // 행별 기대 조합 수: AT1=15 (terminal), AT2=5 (gt), AT3~7=1씩, AT8~10=1씩, AT11=2
    expect(seen[AtRow.at1], 15);
    expect(seen[AtRow.at2], 5);
    expect(seen[AtRow.at11], 2);
    for (final r in [AtRow.at3, AtRow.at4, AtRow.at5, AtRow.at6, AtRow.at7, AtRow.at8, AtRow.at9, AtRow.at10]) {
      expect(seen[r], 1, reason: '$r');
    }
  });

  test('AT 행 효과: stale 재응답은 NoOp, terminal은 항상 LateIgnore', () {
    expect(classifyAttempt(terminal: false, rel: AttemptRel.lt, kx: KState.stale).action, AtAction.noOp);
    expect(classifyAttempt(terminal: false, rel: AttemptRel.lt, kx: KState.settled).action, AtAction.noOp);
    expect(classifyAttempt(terminal: false, rel: AttemptRel.lt, kx: KState.open).action, AtAction.staleSettle);
    expect(classifyAttempt(terminal: false, rel: AttemptRel.lt, kx: KState.abandoned).action, AtAction.staleHistory);
    expect(classifyAttempt(terminal: false, rel: AttemptRel.eq, kx: KState.stale).action, AtAction.stopCorrupt);
    expect(classifyAttempt(terminal: false, rel: AttemptRel.gt, kx: KState.open).reason, 'attempt_regress');
    for (final rel in AttemptRel.values) {
      for (final kx in KState.values) {
        expect(classifyAttempt(terminal: true, rel: rel, kx: kx).action, AtAction.lateIgnore);
      }
    }
  });

  test('K phase 전이 닫힌 집합', () {
    for (final to in KPhase.values) {
      expect(kPhaseTransitionAllowed(KPhase.settled, to), isFalse);
      expect(kPhaseTransitionAllowed(KPhase.settledStale, to), isFalse);
      expect(kPhaseTransitionAllowed(KPhase.abandoned, to), isFalse);
    }
    expect(kPhaseTransitionAllowed(KPhase.prepared, KPhase.sent), isTrue);
    expect(kPhaseTransitionAllowed(KPhase.sent, KPhase.prepared), isFalse);
    expect(kPhaseTransitionAllowed(KPhase.sent, KPhase.settledStale), isTrue);
  });

  group('account 결정표 (v4 A\'.2 + A\'\'.2)', () {
    ScopeDecision acc(Map<String, Object?> r, {bool okc = false, bool c0 = true}) =>
        decideAccount(r, okc: okc, c0: c0);
    test('complete', () {
      expect(acc(resp(state: 'complete', unresolved: 0, cert: {'x': 1}), okc: true), isA<ScComplete>());
      expect(acc(resp(state: 'complete', unresolved: 0, cert: {'x': 1})), isA<ScAnomaly>());
      expect((acc(resp(state: 'complete', unresolved: 0)) as ScAnomaly).kind, 'cert');
      expect((acc(resp(state: 'complete', unresolved: 3, cert: {'x': 1}), okc: true) as ScAnomaly).kind, 'contradiction');
    });
    test('pending: Pending / empty_missing(첫 페이지) / EmptyTail(후속)', () {
      expect(acc(resp(missing: ['a' * 64], next: null)), isA<ScPending>());
      expect((acc(resp(), c0: true) as ScAnomaly).kind, 'empty_missing');
      expect(acc(resp(), c0: false), isA<ScEmptyTail>());
      expect((acc(resp(unresolved: 0)) as ScAnomaly).kind, 'contradiction');
      expect((acc(resp(cert: {'x': 1}, missing: ['a' * 64])) as ScAnomaly).kind, 'contradiction');
    });
    test('superseded_waiting / manifest_incomplete', () {
      expect(acc(resp(state: 'superseded_waiting')), isA<ScSupersede>());
      expect((acc(resp(state: 'superseded_waiting', cert: {'x': 1})) as ScAnomaly).kind, 'contradiction');
      expect(acc(resp(state: 'manifest_incomplete')), isA<ScWaitManifest>());
    });
  });

  group('device 결정표', () {
    test('블록 없음 = Absent', () => expect(decideDevice(null, okc: false), isA<ScAbsent>()));
    test('complete/pending/모순', () {
      expect(decideDevice({'state': 'complete', 'unresolved_count': 0, 'certificate': {}}, okc: true), isA<ScComplete>());
      expect((decideDevice({'state': 'complete', 'unresolved_count': 0, 'certificate': {}}, okc: false) as ScAnomaly).kind, 'cert');
      expect(decideDevice({'state': 'pending', 'unresolved_count': 1, 'certificate': null}, okc: false), isA<ScPending>());
      expect((decideDevice({'state': 'pending', 'unresolved_count': 0, 'certificate': null}, okc: false) as ScAnomaly).kind, 'contradiction');
    });
  });

  group('Anomaly 카운터', () {
    test('rid당 +1, 같은 rid 재생 +0, 3에서 그 scope만 정지', () {
      var s = const ScopeState();
      s = applyAnomaly(s, 'r1', 'cert').state;
      s = applyAnomaly(s, 'r1', 'cert').state;
      expect(s.failCount, 1);
      s = applyAnomaly(s, 'r2', 'cert').state;
      expect(s.stopped, isFalse);
      final r3 = applyAnomaly(s, 'r3', 'cert');
      expect(r3.state.stopped, isTrue);
      expect(r3.state.failCount, 3);
      // 정지 뒤 재증가 0
      final again = applyAnomaly(r3.state, 'r4', 'cert');
      expect(again.counted, isFalse);
      expect(again.state.failCount, 3);
    });
  });

  group('device Absent 계수 (addendum v2 V2-5)', () {
    test('account 완료 전·완료 응답 자신은 세지 않는다: 0,0,0,1,2,3', () {
      var d = const DevState();
      final counts = <int>[];
      for (var i = 1; i <= 6; i++) {
        final accountDone = i >= 4; // r3의 응답이 account를 완료 → r4부터 tx 시작 시 done
        d = applyAbsent(d, 'r$i', accountDoneAtStart: accountDone).dev;
        counts.add(d.absentCount);
      }
      expect(counts, [0, 0, 0, 1, 2, 3]);
      expect(d.absentPre, 3);
      expect(exemptionReady(d, accountDone: true), isTrue);
    });
    test('같은 rid 재생 +0, Pending 본 뒤 Absent = device_block_dropped, 면제 불가', () {
      var d = const DevState();
      d = applyAbsent(d, 'r1', accountDoneAtStart: true).dev;
      d = applyAbsent(d, 'r1', accountDoneAtStart: true).dev;
      expect(d.absentCount, 1);
      final seen = const DevState(state: 'pending_seen');
      final r = applyAbsent(seen, 'r9', accountDoneAtStart: true);
      expect(r.droppedAnomaly, isTrue);
      expect(exemptionReady(seen.copy(absentRids: ['a', 'b', 'c']), accountDone: true), isFalse);
    });
  });

  group('cursor 규칙', () {
    const h1 = '1111111111111111111111111111111111111111111111111111111111111111';
    const h2 = '2222222222222222222222222222222222222222222222222222222222222222';
    const h3 = '3333333333333333333333333333333333333333333333333333333333333333';
    TravState trav({Set<String> consumed = const {}, int page = 0}) => TravState(
        travId: 't', consumedCursors: consumed, pageNo: page, u0: 10, expectedPages: 1);
    test('정상 전진 / 역행 / 제자리 / 순서 / 반복', () {
      expect(cursorViolation(resp(missing: [h2], next: h2), requestCursor: h1, trav: trav()), isNull);
      expect(cursorViolation(resp(missing: [h1], next: h1), requestCursor: h1, trav: trav()), isNotNull);
      expect(cursorViolation(resp(missing: [h3, h2], next: h3), requestCursor: null, trav: trav()), 'missing_order');
      expect(cursorViolation(resp(missing: [h2], next: h2), requestCursor: h1, trav: trav(consumed: {h2})), 'cursor_repeat');
      expect(cursorViolation(resp(next: h2), requestCursor: h1, trav: trav()), 'cursor_empty_with_next');
      expect(cursorViolation(resp(missing: [h2], next: 'zz'), requestCursor: h1, trav: trav()), 'cursor_shape');
    });
    test('새 순회의 cursor=null은 반복이 아니다(consumed 비어 있음)', () {
      expect(cursorViolation(resp(missing: [h1], next: h1), requestCursor: null, trav: trav()), isNull);
    });
    test('페이지 상한 E+2: 합집합 불변이면 Anomaly, 변하면 별도(unionChanged)', () {
      final t = TravState(
          travId: 't', consumedCursors: const {}, pageNo: 3, u0: 2, expectedPages: 1,
          firstTarget: 5, firstUnresolved: 2);
      final r = {...resp(missing: [h2], next: h3), 'target_count': 5};
      expect(cursorViolation(r, requestCursor: h1, trav: t), 'page_budget');
      final changed = {...r, 'unresolved_count': 1};
      expect(unionChanged(changed, t), isTrue);
    });
  });

  group('요청 모양 / R_set', () {
    test('account 정지 + device runnable = deviceOnly; 둘 다 아니면 none', () {
      final r = runnableScopes(
        account: const ScopeState(stopped: true),
        device: const ScopeState(),
        dev: const DevState(),
      );
      expect(r, {ReconcileScope.device});
      expect(requestShapeFor(r), RequestShape.deviceOnly);
      final none = runnableScopes(
        account: const ScopeState(stopped: true),
        device: const ScopeState(stopped: true),
        dev: const DevState(),
      );
      expect(requestShapeFor(none), RequestShape.none);
      expect(requestShapeFor({ReconcileScope.account, ReconcileScope.device}), RequestShape.accountChain);
    });
    test('면제된 device는 runnable이 아니다', () {
      final r = runnableScopes(
        account: const ScopeState(),
        device: const ScopeState(),
        dev: DevState(exempt: {'at_ms': 1}),
      );
      expect(r, {ReconcileScope.account});
    });
  });

  test('시간 규칙: poll 60s·2^k 상한 1h, churn backoff 상한', () {
    expect(pollDelay(0), const Duration(seconds: 60));
    expect(pollDelay(3), const Duration(minutes: 8));
    expect(pollDelay(30), const Duration(hours: 1));
    expect(churnBackoff(3), const Duration(minutes: 5));
    expect(churnBackoff(5), const Duration(minutes: 20));
    expect(churnBackoff(99), const Duration(hours: 1));
  });
}
