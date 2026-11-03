// M1d rec 저장소·K append-only·단조 전이·불변 투영 witness·정착 tx 원자성.
import '../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_finalize.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/campaign/reconcile_request.dart';
import 'package:safetyreport/community/campaign/reconcile_transport.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;

import 'reconcile_test_support.dart';

KRecord k(String rid, {int attempt = 1, KPhase phase = KPhase.prepared}) => KRecord(
      runKey: keyOf().stableId,
      attemptSeq: attempt,
      requestId: rid,
      sequence: 1,
      sessionId: 's',
      cursor: null,
      manifestVersion: 'mv',
      fixDigest: 'fd',
      runId: runId,
      canonicalBody: {'a': 1},
      bodyDigest: 'bd',
      createdMs: 1,
      phase: phase,
      phaseMs: 1,
    );

void main() {
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];
  setUp(() async {
    h = await Harness.create();
    fix = await h.start(items: items);
  });
  tearDown(() => h.dispose());

  test('K는 append-only: 같은 rid 재삽입 거부, 덮어쓰기 0', () async {
    final rec = RecStore(h.db);
    expect(await rec.insertRequest(k('r1'), t0), isTrue);
    expect(await rec.insertRequest(k('r1', phase: KPhase.settled), t0), isFalse);
    expect((await rec.readRequest(keyOf().stableId, 1, 'r1'))!.phase, KPhase.prepared);
  });

  test('phase 전이는 단조·닫힌 집합: settled 이후 어떤 전이도 0행', () async {
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    await rec.insertRequest(k('r1'), t0);
    expect(await rec.transition(run, 1, 'r1', KPhase.sent, t0), isTrue);
    expect(await rec.transition(run, 1, 'r1', KPhase.prepared, t0), isFalse);
    expect(await rec.transition(run, 1, 'r1', KPhase.settled, t0, digest: 'd1'), isTrue);
    for (final to in KPhase.values) {
      expect(await rec.transition(run, 1, 'r1', to, t0, digest: 'd2'), isFalse);
    }
    expect((await rec.readRequest(run, 1, 'r1'))!.phaseDigest, 'd1');
  });

  test('불변 투영 witness: 허용 전이만 있으면 투영 해시 불변, late 추가는 새 키만', () async {
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    await rec.insertRequest(k('r1'), t0);
    await rec.put(run, 1, 'cursor', {'x': 1}, t0);
    final before = await rec.projection(run, 1);
    await rec.transition(run, 1, 'r1', KPhase.sent, t0);
    await rec.transition(run, 1, 'r1', KPhase.settledStale, t0, digest: 'd');
    await rec.setCurrentRequest(run, 1, 'r2', t0); // 포인터는 투영 제외
    expect(await rec.projection(run, 1), before);
    await rec.addLate(run, 1, 'r1', {'a': 1}, t0);
    final after = await rec.projection(run, 1);
    expect(after.keys.toSet().difference(before.keys.toSet()), {'late:r1'});
    for (final e in before.entries) {
      expect(after[e.key], e.value);
    }
    // late first-wins
    expect(await rec.addLate(run, 1, 'r1', {'a': 2}, t0), isFalse);
  });

  test('abandonOpenRequests: 열린 K만 닫고 settled는 건드리지 않는다', () async {
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    await rec.insertRequest(k('open1'), t0);
    await rec.insertRequest(k('done1'), t0);
    await rec.transition(run, 1, 'done1', KPhase.settled, t0);
    await rec.insertRequest(k('old', attempt: 1, phase: KPhase.sent), t0);
    expect(await rec.abandonOpenRequests(run, 1, t0), 2);
    expect((await rec.readRequest(run, 1, 'done1'))!.phase, KPhase.settled);
    expect((await rec.readRequest(run, 1, 'open1'))!.phase, KPhase.abandoned);
  });

  test('정착 tx 원자성: 정착 중 terminal CAS 실패(roll 경합)는 전부 롤백', () async {
    // 응답 처리 도중 attempt가 roll되면 AT8로 stale 처리되어 done/cert는 0
    h.transport.handler = (b) async {
      await h.store.rollAttempt(keyOf(), reason: 'rollover', expectedSeq: 1, now: t0);
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    final r = await h.step();
    expect(r, isA<StepStaleAttempt>());
    final rec = RecStore(h.db);
    expect(await rec.get(keyOf().stableId, 1, 'cert:account'), isNull);
    expect(await rec.get(keyOf().stableId, 1, 'scope:account'), isNull);
    expect((await h.store.loadRun(keyOf()))!.state, isNot(CampaignStates.complete));
  });

  test('정착 tx 실패 주입(commit 직전 trigger): done/cert/K 전이 전부 미반영, reopen 뒤 같은 rid로 재정착', () async {
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
    await h.db.execute(
        "CREATE TRIGGER fail_done BEFORE UPDATE ON campaign_runs WHEN NEW.state='complete' BEGIN SELECT RAISE(ABORT,'boom'); END");
    final r1 = await h.step();
    expect(r1, isA<StepStorageWait>());
    final rec = RecStore(h.db);
    final run = keyOf().stableId;
    expect(await rec.get(run, 1, 'cert:account'), isNull); // cert 저장도 롤백
    expect(await rec.get(run, 1, 'scope:account'), isNull);
    final rid = h.transport.bodies.single['request_id'] as String;
    expect((await rec.readRequest(run, 1, rid))!.phase, KPhase.sent); // K는 sent 그대로
    await h.db.execute('DROP TRIGGER fail_done');
    await h.reopen();
    final r2 = await h.step();
    expect((r2 as StepSettled).terminal, isTrue);
    expect(h.transport.bodies.last['request_id'], rid); // 같은 요청 재전송
    // 정착은 정확히 1회
    expect((await RecStore(h.db).readGc()).reqGen, 1);
  });

  test('complete 뒤 늦은 응답은 LateIgnore: 어떤 행도 바꾸지 않는다', () async {
    h.transport.handler = (b) async => h.accountComplete(fix, device: h.deviceComplete(fix, items));
    await h.step();
    final rec = RecStore(h.db);
    final before = await rec.projection(keyOf().stableId, 1);
    final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store, key: keyOf(), leaseToken: owner,
        guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => t0);
    final rid = h.transport.bodies.single['request_id'] as String;
    final out = await settler.settle(ResponseCtx(attempt: 1, requestId: rid), h.accountComplete(fix));
    expect(out.kind, SettleKind.ignored);
    expect(await rec.projection(keyOf().stableId, 1), before);
  });

  test('attempt_regress/k_state는 StopCorrupt: 현재 attempt 행 불변, due는 Blocked', () async {
    final run = keyOf().stableId;
    final rec = RecStore(h.db);
    await rec.insertRequest(k('fake', attempt: 9, phase: KPhase.sent), t0);
    final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store, key: keyOf(), leaseToken: owner,
        guard: const AlwaysValidGuard(), scopeFence: (tx, wc) async => true, clock: () => t0);
    final before = await rec.projection(run, 1);
    final out = await settler.settle(ResponseCtx(attempt: 9, requestId: 'fake'), h.accountComplete(fix));
    expect(out.kind, SettleKind.corrupt);
    expect(await rec.projection(run, 1), before);
    expect(await h.step(), isA<StepStopScopes>());
  });

  test('ScopeFence 실패(live scope 변경)는 쓰기 0 — 정착 불가', () async {
    h.transport.handler = (b) async {
      h.scopeOk = false;
      return h.accountComplete(fix, device: h.deviceComplete(fix, items));
    };
    final r = await h.step();
    expect(r, isA<StepLostScope>());
    expect(await RecStore(h.db).get(keyOf().stableId, 1, 'scope:account'), isNull);
  });

  test('요청 digest/fix digest는 결정적이다', () {
    expect(reconcileFixDigest(fix), reconcileFixDigest(fix));
    expect(reconcileFixDigest(fix),
        isNot(reconcileFixDigest(CampaignManifestFix(
            manifestVersion: 'x', totalPages: 1, totalItems: 2, manifestSha256: fix.manifestSha256, pageShas: const []))));
  });

  test('transport 분류: 503 ingest_paused / 409 not_participant / 그 외', () async {
    final t = FakeTransport();
    t.handler = (b) async => throw const V3Failure('campaign_not_participant', retryable: false);
    expect((await sendClassified(t, {})).kind, TransportKind.notParticipant);
    t.handler = (b) async => throw const V3Failure('ingest_stopped', retryable: true);
    expect((await sendClassified(t, {})).kind, TransportKind.ingestPaused);
    t.handler = (b) async => throw const V3Failure('weird', retryable: true);
    expect((await sendClassified(t, {})).kind, TransportKind.transportWait);
    t.handler = (b) async => throw StateError('x');
    expect((await sendClassified(t, {})).kind, TransportKind.transportWait);
  });

  test('not_participant: 완료 아님, 자동 호출 중지(Blocked), 재요청 0', () async {
    h.transport.handler = (b) async => throw const V3Failure('campaign_not_participant', retryable: false);
    expect(await h.step(), isA<StepStopScopes>());
    final c = h.transport.calls;
    expect(await h.step(), isA<StepStopScopes>());
    expect(h.transport.calls, c);
  });
}
