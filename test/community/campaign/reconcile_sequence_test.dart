// M1d 연산 수열 조합 시험 (M1c fix2 방식, seed 재현).
//
// 모델이 구현을 그대로 옮기지 않도록 독립 오라클을 쓴다:
//  O-K K phase 단조 전이 이력 / O-S scope 카운터·정지 / O-D 영속 행에서 직접 계산한
//  due / O-W 옛 attempt 불변 투영 / 요청 로그(manifest_version·재전송 바이트) /
//  terminal 증거(현재 attempt의 exact certificate).
// 실패 시 seed와 op 열을 출력해 그대로 재생할 수 있다.
import '../../support/algorithm_sql_runner.dart';
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/reconcile_decide.dart';
import 'package:safetyreport/community/campaign/reconcile_due.dart';
import 'package:safetyreport/community/campaign/reconcile_finalize.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_test_support.dart';

const seedBase = 0x4d314431; // 'M1D1'

enum Op { stepOk, stepPending, stepEmptyTail, stepCertBad, stepShapeBad, stepDevAbsent, stepFail, stepIngestPaused, roll, late, openRollLate, pause, clock, reopen, loseReturnDue }

final _cov = <String, int>{};

void main() {
  tearDownAll(() {
    // 조합 시험이 공허하지 않은지: 핵심 경로가 실제로 여러 seed에서 실행됐는지 확인.
    // ignore: avoid_print
    print('COVERAGE $_cov');
    expect(_cov['terminal'] ?? 0, greaterThanOrEqualTo(3));
    expect(_cov['late_rows'] ?? 0, greaterThanOrEqualTo(3));
    expect(_cov['rolled'] ?? 0, greaterThanOrEqualTo(5));
    expect(_cov['anomaly'] ?? 0, greaterThanOrEqualTo(3));
    expect(_cov['emptytail'] ?? 0, greaterThanOrEqualTo(2));
    expect(_cov['settled_k'] ?? 0, greaterThanOrEqualTo(10));
  });
  for (var s = 0; s < 80; s++) {
    final seed = seedBase + s;
    test('seed $seed', () async {
      final rnd = Random(seed);
      final h = await Harness.create();
      final log = <String>[];
      try {
        await _run(h, rnd, log);
      } catch (e) {
        // ignore: avoid_print
        print('FAILED seed=$seed ops=$log');
        rethrow;
      } finally {
        await h.dispose();
      }
    });
  }
}

Future<void> _run(Harness h, Random rnd, List<String> log) async {
  var items = [item(1), item(2)];
  var fix = await h.start(items: items);
  var attemptVersion = 0;
  final run = keyOf().stableId;
  RecStore rec() => RecStore(h.db);
  final phaseHistory = <String, List<KPhase>>{}; // O-K
  final sentBytes = <String, Map<String, Object?>>{}; // rid → 첫 전송 바이트
  final abandoned = <String>{};
  final oldProj = <int, Map<String, String>>{}; // O-W
  var pausedFlag = false;
  var kind = Op.stepOk;

  h.transport.handler = (b) async {
    final rid = b['request_id'] as String;
    if (sentBytes.containsKey(rid)) {
      expect(b, sentBytes[rid], reason: 'ResendExact: 같은 바이트');
    }
    sentBytes[rid] ??= Map.of(b);
    expect(abandoned.contains(rid), isFalse, reason: 'abandoned rid 재전송 금지');
    // 요청 본문의 manifest_version == 그 시점 현재 attempt fix
    expect(b['manifest_version'], fix.manifestVersion);
    switch (kind) {
      case Op.stepFail:
        throw Exception('net');
      case Op.stepIngestPaused:
        throw const V3Failure('ingest_paused', retryable: true);
      case Op.stepPending:
        return h.accountPending(fix, missing: [rnd.nextInt(5) + 1], next: h.key64(rnd.nextInt(5) + 10), unresolved: 3);
      case Op.stepEmptyTail:
        return h.accountPending(fix, missing: [], next: null, unresolved: 3);
      case Op.stepCertBad:
        return h.accountComplete(fix, certOverride: h.cert(fix, 'account', target: 5, manifestVersion: 'bad'));
      case Op.stepShapeBad:
        return {'protocol': 3};
      case Op.stepDevAbsent:
        return h.accountComplete(fix);
      default:
        return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    }
  };

  Future<Map<int, Map<String, String>>> projections() async {
    final cur = (await h.store.loadRun(keyOf()))!.attemptSeq;
    return {for (var a = 1; a < cur; a++) a: await rec().projection(run, a)};
  }

  Future<void> checkInvariants() async {
    final runRec = (await h.store.loadRun(keyOf()))!;
    final a = runRec.attemptSeq;
    // O-K: 모든 K의 phase 이력은 허용 전이로만 구성
    for (var at = 1; at <= a; at++) {
      for (final key in await rec().keys(run, at, 'req:')) {
        final rid = key.substring(4);
        final k = (await rec().readRequest(run, at, rid))!;
        final hist = phaseHistory.putIfAbsent(rid, () => [k.phase]);
        if (hist.last != k.phase) {
          expect(kPhaseTransitionAllowed(hist.last, k.phase), isTrue,
              reason: 'K $rid ${hist.last}→${k.phase}');
          hist.add(k.phase);
        }
        if (k.phase == KPhase.abandoned) abandoned.add(rid);
        expect(k.attemptSeq, at);
      }
    }
    // O-S: 카운터·정지
    for (var at = 1; at <= a; at++) {
      for (final sc in ['scope:account', 'scope:device']) {
        final s = ScopeState.fromJson(await rec().get(run, at, sc));
        expect(s.failCount, lessThanOrEqualTo(3), reason: '$sc a$at');
        expect(s.stopped, s.failCount >= 3 || s.stopped && s.stopReason != null);
        if (s.stopped) expect(s.failCount, greaterThanOrEqualTo(3));
      }
      // Absent 계수는 account 완료 뒤에만
      final dev = DevState.fromJson(await rec().get(run, at, 'dev'));
      if (dev.absentCount > 0) {
        expect(ScopeState.fromJson(await rec().get(run, at, 'scope:account')).done, isTrue);
      }
    }
    // terminal 증거: 현재 attempt의 exact certificate
    if (runRec.state == CampaignStates.complete) {
      final acc = await rec().get(run, a, 'cert:account');
      expect(acc, isNotNull, reason: 'terminal은 현재 attempt account cert');
      expect(acc!['manifest_version'], runRec.checkpoint['manifest_version']);
      final dev = await rec().get(run, a, 'cert:device');
      final d = DevState.fromJson(await rec().get(run, a, 'dev'));
      expect(dev != null || d.exempted, isTrue);
    }
    // O-W: 옛 attempt 투영은 late 키 추가 외에 불변
    final now = await projections();
    for (final e in oldProj.entries) {
      final cur = now[e.key];
      if (cur == null) continue;
      for (final k in e.value.entries) {
        expect(cur[k.key], k.value, reason: 'a${e.key} ${k.key} 변조');
      }
      for (final extra in cur.keys.where((k) => !e.value.containsKey(k))) {
        expect(extra.startsWith('late:') || extra.startsWith('req:') || extra.startsWith('ev:'), isTrue,
            reason: 'a${e.key} 예기치 않은 새 키 $extra');
      }
    }
    oldProj
      ..clear()
      ..addAll(now);
    // O-D: 영속 행에서 독립 계산한 due == nextReconcileDue
    final expected = await _independentDue(h, run, pausedFlag);
    final actual = await nextReconcileDue(h.store, keyOf(), now: h.clock, uploadPause: pausedFlag);
    expect(actual.runtimeType, expected.runtimeType, reason: 'due $expected vs $actual');
    if (expected is RunnableAt) {
      expect((actual as RunnableAt).at, expected.at);
    }
  }

  // 가중치: 핵심 경로(pending/emptyTail/late/roll)를 자주 뽑는다.
  final ops = <Op>[
    ...Op.values,
    ...List.filled(3, Op.stepPending),
    ...List.filled(3, Op.stepEmptyTail),
    ...List.filled(3, Op.late),
    ...List.filled(3, Op.openRollLate),
    ...List.filled(2, Op.roll),
    ...List.filled(2, Op.clock),
    ...List.filled(2, Op.stepOk),
  ];
  final n = 8 + rnd.nextInt(9);
  for (var i = 0; i < n; i++) {
    final op = ops[rnd.nextInt(ops.length)];
    log.add(op.name);
    final calls = h.transport.calls;
    switch (op) {
      case Op.roll:
        final cur = (await h.store.loadRun(keyOf()))!;
        if (cur.state == CampaignStates.complete) break;
        await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: cur.attemptSeq, now: h.clock);
        items = [item(rnd.nextInt(3) + 1), item(rnd.nextInt(3) + 4)]..sort((a, b) => a.sourceReportKey.compareTo(b.sourceReportKey));
        attemptVersion++;
        // 반쯤은 manifest 동결 전 roll
        if (rnd.nextInt(5) != 0) {
          fix = await h.freezeAndCommit(items,
              version: '77777777-7777-4777-8777-77777777${attemptVersion.toString().padLeft(4, '0')}');
        }
      case Op.openRollLate:
        {
          // 열린 K를 남기고(ingest_paused) roll한 뒤 그 K의 늦은 응답을 보낸다.
          final cur0 = (await h.store.loadRun(keyOf()))!;
          if (cur0.state == CampaignStates.complete || pausedFlag) break;
          kind = Op.stepIngestPaused;
          await h.step();
          final cur = (await h.store.loadRun(keyOf()))!;
          final rid = await rec().currentRequestId(run, cur.attemptSeq);
          if (rid == null) break;
          await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: cur.attemptSeq, now: h.clock);
          fix = await h.freezeAndCommit(items,
              version: '77777777-7777-4777-8777-77777777${(++attemptVersion).toString().padLeft(4, '0')}');
          final settler = ReconcileSettler(
              writeRunner: algorithmSqlRunner((h.store).db),
              store: h.store, key: keyOf(), leaseToken: owner,
              guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => h.clock);
          final res = await settler.settle(ResponseCtx(attempt: cur.attemptSeq, requestId: rid),
              h.accountComplete(fix, device: h.deviceComplete(fix, items)));
          expect(res.kind, SettleKind.stale);
          // 같은 응답 재도착은 NoOp
          final proj = await rec().projection(run, cur.attemptSeq);
          final again = await settler.settle(ResponseCtx(attempt: cur.attemptSeq, requestId: rid),
              h.accountComplete(fix));
          expect(again.kind, SettleKind.ignored);
          expect(await rec().projection(run, cur.attemptSeq), proj);
        }
      case Op.late:
        final rids = sentBytes.keys.toList();
        if (rids.isEmpty) break;
        final rid = rids[rnd.nextInt(rids.length)];
        int? ka;
        final cur = (await h.store.loadRun(keyOf()))!.attemptSeq;
        for (var at = 1; at <= cur; at++) {
          if (await rec().readRequest(run, at, rid) != null) ka = at;
        }
        if (ka == null) break;
        final settler = ReconcileSettler(
            writeRunner: algorithmSqlRunner((h.store).db),
            store: h.store, key: keyOf(), leaseToken: owner,
            guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => h.clock);
        await settler.settle(ResponseCtx(attempt: ka, requestId: rid), h.accountComplete(fix, device: h.deviceComplete(fix, items)));
        // 같은 rid의 재응답은 NoOp이어야 한다(상태 불변).
        final proj = await rec().projection(run, ka);
        await settler.settle(ResponseCtx(attempt: ka, requestId: rid), h.accountComplete(fix));
        expect(await rec().projection(run, ka), proj);
      case Op.pause:
        pausedFlag = !pausedFlag;
        if (pausedFlag) {
          final r = await h.step(pause: true);
          expect(r, isA<StepWaitExternal>());
          expect(h.transport.calls, calls);
        }
      case Op.clock:
        h.clock = h.clock.add(Duration(minutes: 1 + rnd.nextInt(240)));
      case Op.reopen:
        await h.reopen();
      case Op.loseReturnDue:
        h.clock = h.clock.add(Duration(minutes: rnd.nextInt(30)));
        await h.reopen();
      default:
        kind = op;
        if (!pausedFlag) {
          final before = (await h.store.loadRun(keyOf()))!.state;
          final r = await h.step();
          if (before == CampaignStates.complete) {
            expect(r, isA<StepIdle>());
            expect(h.transport.calls, calls, reason: 'terminal 뒤 HTTP 0');
          }
          if (r is StepWait) {
            // O-D: Step의 Wait도 같은 하한 — 이 시각 전에 다시 호출해도 HTTP 0
            final c2 = h.transport.calls;
            final again = await h.step();
            if (again is StepWait) expect(h.transport.calls, c2);
          }
        }
    }
    await checkInvariants();
  }
  // 커버리지 집계
  final fin = (await h.store.loadRun(keyOf()))!;
  if (fin.state == CampaignStates.complete) _cov['terminal'] = (_cov['terminal'] ?? 0) + 1;
  if (fin.attemptSeq > 1) _cov['rolled'] = (_cov['rolled'] ?? 0) + 1;
  for (var at = 1; at <= fin.attemptSeq; at++) {
    if ((await rec().keys(run, at, 'late:')).isNotEmpty) _cov['late_rows'] = (_cov['late_rows'] ?? 0) + 1;
    if ((await rec().keys(run, at, 'ev:')).isNotEmpty) _cov['anomaly'] = (_cov['anomaly'] ?? 0) + 1;
    final cur = await rec().get(run, at, 'cursor');
    if (((cur?['churn_total'] as num?)?.toInt() ?? 0) > 0) _cov['emptytail'] = (_cov['emptytail'] ?? 0) + 1;
    for (final key in await rec().keys(run, at, 'req:')) {
      final k = await rec().readRequest(run, at, key.substring(4));
      if (k!.phase == KPhase.settled) _cov['settled_k'] = (_cov['settled_k'] ?? 0) + 1;
    }
  }
}

/// 영속 행만 보고 독립적으로 계산한 due (구현 함수를 쓰지 않는다).
Future<Due> _independentDue(Harness h, String run, bool paused) async {
  final r = (await h.store.loadRun(keyOf()))!;
  Future<Map<String, Object?>?> get(int a, String k) async {
    final rows = await h.db.query('campaign_reconcile_rec',
        where: 'run_key=? AND attempt_seq=? AND rec_key=?', whereArgs: [run, a, k]);
    if (rows.isEmpty) return null;
    return (jsonDecode(rows.single['value_json'] as String) as Map).cast<String, Object?>();
  }

  if (r.state == CampaignStates.complete || r.state == CampaignStates.superseded) return const NoDue();
  if (paused) return const WaitExternalDue('upload_resume');
  if (await get(0, 'corrupt') != null) return const BlockedDue('corrupt');
  final a = r.attemptSeq;
  final open = await h.db.query('campaign_attempts',
      where: 'run_key=? AND state=?', whereArgs: [run, 'open']);
  final committed = open.length == 1 &&
      (open.single['attempt_seq'] as num).toInt() == a &&
      r.checkpoint['commit_acked'] == true &&
      r.checkpoint['manifest_sha256'] != null;
  if (!committed) return const NoDue();
  final acc = await get(a, 'scope:account');
  final dv = await get(a, 'scope:device');
  final dev = await get(a, 'dev');
  final accRun = !(acc?['done'] == true) && !(acc?['stopped'] == true);
  final devRun = !(dv?['done'] == true) && !(dv?['stopped'] == true) && dev?['exempt'] == null;
  if (!accRun && !devRun) return const BlockedDue('reconcile_stopped');
  int? ms(Map<String, Object?>? m) => (m?['until_ms'] as num?)?.toInt();
  final now = h.clock.millisecondsSinceEpoch;
  final backoff = ms(await get(0, 'backoff'));
  final any = ms(await get(a, 'wait:any'));
  final wacc = ms(await get(a, 'wait:account'));
  int floor(bool deviceOnly) {
    var t = now;
    for (final v in [backoff, any, if (!deviceOnly) wacc]) {
      if (v != null && v > t) t = v;
    }
    return t;
  }

  final cur = await get(0, 'req_cur') ?? await get(a, 'req_cur');
  final rid = (await get(a, 'req_cur'))?['rid'] as String?;
  if (rid != null) {
    final k = await get(a, 'req:$rid');
    if (k != null && (k['phase'] == 'prepared' || k['phase'] == 'sent')) {
      return RunnableAt(DateTime.fromMillisecondsSinceEpoch(floor(k['device_only'] == true), isUtc: true));
    }
  }
  final trav = await get(a, 'cursor');
  if (accRun && trav != null && trav['open'] == true && trav['next_cursor'] != null) {
    return RunnableAt(DateTime.fromMillisecondsSinceEpoch(floor(false), isUtc: true));
  }
  final deviceOnly = !accRun;
  var t = floor(deviceOnly);
  final poll = ms({'until_ms': (await get(a, 'poll'))?['next_ms']});
  if (poll != null && poll > t) t = poll;
  assert(cur == null || true);
  return RunnableAt(DateTime.fromMillisecondsSinceEpoch(t, isUtc: true));
}
