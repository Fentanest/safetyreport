// M2 결정표 시험: G0~G15, X1~X3 (진입 trace를 먼저 단언하고 효과를 본다).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/consent_catchup.dart';

import 'catchup_harness.dart';

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  test('G1: ctx 없음/필수 필드 결측은 ignore', () async {
    await h.store.db.delete('context');
    final r = await h.run();
    expect(r.outcome, CatchupOutcome.ignore);
    expect(r.trace, ['G1']);
  });

  test('G2: Job 없음은 ignore이고 Job을 만들지 않는다', () async {
    final r = await h.run();
    expect(r.outcome, CatchupOutcome.ignore);
    expect(r.trace, ['G1', 'G2']);
    expect(await h.jobBytes(ctxOf()), '');
  });

  test('G0: 손상/미지원 Job은 별도 reason으로 quarantine, 값 보존', () async {
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf()), '{not json');
    var r = await h.run();
    expect(r.outcome, CatchupOutcome.quarantine);
    expect(r.reason, 'corrupt');
    expect(await h.jobBytes(ctxOf()), '{not json');
    await h.store.setMeta(
        ConsentCatchup.jobKey(ctxOf()), jsonEncode({'v': 9, 'phase': 'pending'}));
    r = await h.run();
    expect(r.reason, 'unsupported_version');
  });

  test('G0: 손상/미지원 Pass도 별도 reason, 덮어쓰지 않는다', () async {
    await h.schedule();
    await h.run(useDirective: false); // X 이전에 wait(campaign) — Pass 없음
    await h.run(); // Pass 생성까지
    final pass = (await h.passOf())!;
    final b = CatchupBinding(
        ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1',
        connection: 'c1', epoch: 7, grant: 'g1');
    final key = 'ccpass:${b.base}#1';
    await h.store.setMeta(key, '{broken');
    var r = await h.run();
    expect(r.outcome, CatchupOutcome.quarantine);
    expect(r.reason, 'corrupt');
    expect(await h.store.meta(key), '{broken');
    await h.store.setMeta(key, jsonEncode({...pass, 'v': 7}));
    r = await h.run();
    expect(r.reason, 'unsupported_version');
  });

  test('G3: protocol undetermined=wait, v2=legacy, 둘 다 쓰기 0', () async {
    await h.schedule();
    final before = await h.immutableProjection();
    var r = await h.run(protocol: CatchupProtocol.undetermined);
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'protocol']);
    r = await h.run(protocol: CatchupProtocol.v2);
    expect(r.outcome, CatchupOutcome.legacy);
    expect(await h.immutableProjection(), before);
    expect(await h.passOf(), isNull);
  });

  test('G4: owner를 못 읽으면 wait(owner_unknown)', () async {
    await h.schedule();
    h.sessionOwner = null;
    final r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'owner_unknown']);
  });

  test('G8/G9/G10: verify 실패·directive 없음/거부·scope 불일치는 wait, Pass 0', () async {
    await h.schedule();
    h.verifyOk = false;
    var r = await h.run();
    expect(r.reason, 'gate');
    h.verifyOk = true;
    r = await h.run(useDirective: false);
    expect(r.reason, 'campaign');
    r = await h.run(d: directive(local: 'other-local'));
    expect(r.reason, 'scope');
    expect(r.trace.last, 'G10');
    expect(await h.passOf(), isNull);
    expect(await h.count('outbox'), 0);
  });

  test('X1~X3: 정상 초기 상태 — Job만 존재 → Pass 1개, rebind 1회, run 접수 1회', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0'); // 옛 grant 행
    h.putRaw('r-1');
    final r = await h.run();
    expect(r.trace, containsAllInOrder(['G15', 'X1', 'X2', 'X3']));
    expect(r.outcome, CatchupOutcome.yielded);
    final pass = (await h.passOf())!;
    expect(pass['phase'], 'handed');
    expect(pass['attempt_seq'], 1);
    final run = (await h.campaign.loadRun(runKey()))!;
    expect(run.attemptSeq, 1);
    // rebind: 현재 binding 행이 추가됐고 outbox·report_latest 는 0
    final rows = await h.rows(
        "SELECT consent_grant_id, capture_trigger FROM source_journal WHERE source_report_id='r-1' ORDER BY source_revision");
    expect(rows.map((e) => e['consent_grant_id']), ['g0', 'g1']);
    expect(await h.count('outbox'), 0);
    expect(await h.count('report_latest'), 0);
  });

  test('legacy Job 바이트는 모든 단계 뒤 그대로 (legacy pending/completed 모두 Reserved)', () async {
    for (final legacy in [
      {'phase': 'pending', 'scheduled_at': '2026-11-01T00:00:00.000Z'},
      {'phase': 'completed', 'completed_at': '2026-11-01T00:00:00.000Z', 'handoff': 'raw_backfill'},
    ]) {
      final dir = await Harness.create();
      final text = jsonEncode(legacy);
      await dir.store.setMeta(ConsentCatchup.jobKey(ctxOf()), text);
      await dir.journal('r-1', 1, grant: 'g0');
      dir.putRaw('r-1');
      final r = await dir.run();
      expect(r.trace, containsAllInOrder(['X1', 'X2', 'X3']), reason: '$legacy');
      expect(await dir.jobBytes(ctxOf()), text);
      expect((await dir.passOf())!['phase'], 'handed');
      await dir.dispose();
    }
  });

  test('G6: handed Pass + 완료 run은 directive·verify 없이 로컬 사실만으로 done', () async {
    await h.schedule();
    await h.run();
    final key = runKey();
    expect(
        await h.campaign.acquireLease(key, 'x', const Duration(hours: 1), now: h.now),
        isTrue);
    expect(
        await h.campaign.markCompleteCertified(key,
            certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now),
        isTrue);
    final calls = h.verifyCalls;
    final r = await h.run(useDirective: false);
    expect(r.outcome, CatchupOutcome.done);
    expect(r.reason, 'campaign_certified');
    expect(h.verifyCalls, calls, reason: 'verify 호출 0');
    expect((await h.passOf())!['phase'], 'done');
    final again = await h.run();
    expect(again.outcome, CatchupOutcome.skip);
  });

  test('G14: 완료 run + lineage_changed는 Hold(Pass done 아님)', () async {
    await h.schedule(lineage: true);
    await h.campaign.observeSignal(runKey(), now: h.now, binding: {'connection_id': 'c1'});
    await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
    await h.campaign.markCompleteCertified(runKey(),
        certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
    final r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.hold, 'lineage_complete_conflict']);
    expect(await h.passOf(), isNull);
  });

  test('G14: 완료 run + lineage 아님은 rebind·signal 0', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.campaign.observeSignal(runKey(), now: h.now, binding: {'connection_id': 'c1'});
    await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
    await h.campaign.markCompleteCertified(runKey(),
        certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
    final before = await h.immutableProjection();
    final r = await h.run();
    expect(r.trace, isNot(contains('X2')));
    expect(r.trace, isNot(contains('X3')));
    expect(await h.immutableProjection(), before);
  });

  test('G12/G13: superseded run 처리', () async {
    await h.schedule();
    await h.campaign.observeSignal(runKey(), now: h.now);
    await h.campaign.observeSignal(runKey(generation: 2), now: h.now);
    var r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'stale_directive']);
    expect((await h.campaign.loadRun(runKey(generation: 2)))!.state, 'scheduled');
    // 단독 superseded (높은 세대 없음)
    await h.store.db.delete('campaign_runs', where: 'generation=2');
    r = await h.run();
    expect(r.reason, 'run_superseded_orphan');
    expect(await h.passOf(), isNull);
  });

  test('G5: 더 새 grant Job이 있으면 옛 Job은 overlay로 superseded, Job 바이트 불변', () async {
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g1')),
        jsonEncode({'phase': 'pending', 'scheduled_at': '2026-11-01T00:00:00.000Z'}));
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
        jsonEncode({'phase': 'pending', 'scheduled_at': '2026-11-02T00:00:00.000Z'}));
    final before = await h.jobBytes(ctxOf(grant: 'g1'));
    final r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.superseded, 'newer_grant']);
    expect(await h.jobBytes(ctxOf(grant: 'g1')), before);
    final again = await h.run();
    expect(again.outcome, CatchupOutcome.skip);
    // 새 grant 의 context 에서는 g2 가 진행된다
    await h.store.setContext(ctxOf(grant: 'g2'));
    final ok = await h.run();
    expect(ok.trace, contains('X1'));
  });

  test('G5: 순서를 비교할 근거가 없으면(시각 없음/동률) 쓰기 전에 wait(grant_order_unknown)', () async {
    // 시각 없는 legacy completed
    await h.schedule();
    await h.store.setMeta(
        ConsentCatchup.jobKey(ctxOf(grant: 'g2')), jsonEncode({'phase': 'completed'}));
    final before = await h.immutableProjection();
    var r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'grant_order_unknown']);
    expect(await h.passOf(), isNull);
    expect(await h.count('campaign_runs'), 0);
    expect(await h.immutableProjection(), before);
    // completed_at이 있으면 비교 가능: 더 오래된 legacy completed는 진행을 막지 않는다
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
        jsonEncode({'phase': 'completed', 'completed_at': '2020-01-01T00:00:00.000Z'}));
    r = await h.run();
    expect(r.trace, contains('X1'));
    // 시각 동률
    final h2 = await Harness.create();
    for (final g in ['g1', 'g2']) {
      await h2.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: g)),
          jsonEncode({'phase': 'pending', 'scheduled_at': '2026-11-01T00:00:00.000Z'}));
    }
    r = await h2.run();
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'grant_order_unknown']);
    await h2.dispose();
  });

  test('v3 branch는 outbox·report_latest·meta raw_backfill 을 건드리지 않는다 (K1)', () async {
    await h.schedule(lineage: true);
    await h.store.setMeta('raw_backfill', 'keep');
    await h.store.setMeta('ingest_status', jsonEncode({'ready': true}));
    await h.journal('r-1', 1, grant: 'g0');
    await h.run();
    expect(await h.store.meta('raw_backfill'), 'keep');
    expect(await h.count('outbox'), 0);
    expect(await h.count('report_latest'), 0);
  });

  test('같은 입력 재호출은 Pass·journal·attempt를 늘리지 않는다 (L-d)', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.run();
    final proj = await h.immutableProjection();
    final pass = await h.passOf();
    final r = await h.run();
    expect(r.trace, isNot(contains('X1')));
    expect(r.trace, isNot(contains('X2')));
    expect(await h.immutableProjection(), proj);
    expect((await h.passOf())!['ver'], pass!['ver']);
    expect((await h.campaign.listAttempts(runKey())).length, 1);
  });

  test('저장 크기: Pass ≤ 4KiB, Job 값 불변', () async {
    await h.schedule();
    await h.run();
    final text = await h.store.meta(
        'ccpass:${(await h.passOf())!['binding'] == null ? '' : CatchupBinding(ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1', connection: 'c1', epoch: 7, grant: 'g1').base}#1');
    expect(utf8.encode(text!).length, lessThan(4096));
  });
}
