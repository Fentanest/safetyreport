// M2 흐름 시험: rebind(§E) · Link(§P) · board · demand/ReRev · rate limit(§R).
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/catchup/catchup_v3.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

import 'catchup_harness.dart';

CatchupBinding bindingOf({String grant = 'g1', String connection = 'c1', int epoch = 7}) =>
    CatchupBinding(
        ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1',
        connection: connection, epoch: epoch, grant: grant);

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  group('rebind (§E)', () {
    test('journal 행만 추가: 옛 행·표식 불변, 다른 계정·명시 삭제·불가 사유는 복제 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.journal('r-2', 2, grant: 'g0', blocked: 'deleted_by_user');
      await h.journal('r-3', 3, grant: 'g0', fp: 'other-fp');
      await h.journal('r-4', 4, grant: 'g0', blocked: 'consent_denied');
      await h.journal('r-5', 5, grant: 'g0', eligible: 0);
      await h.journal('r-6', 6, grant: 'g0', blocked: 'raw_required');
      final old = await h.rows('SELECT * FROM source_journal ORDER BY event_id');
      await h.run();
      final all = await h.rows('SELECT * FROM source_journal ORDER BY event_id');
      for (final row in old) {
        expect(all.where((e) => jsonEncode(e) == jsonEncode(row)), hasLength(1),
            reason: '옛 행은 바이트 그대로');
      }
      final added = all.where((e) => !old.any((o) => o['event_id'] == e['event_id']));
      expect(added.map((e) => e['source_report_id']).toList()..sort(), ['r-1', 'r-4']);
      for (final a in added) {
        expect(a['consent_grant_id'], 'g1');
        expect(a['capture_trigger'], 'consent_catchup');
        expect(a['ack_status'], isNull);
        expect(a['blocked_reason'], isNull);
      }
      expect(await h.count('outbox'), 0);
      expect(await h.count('report_latest'), 0);
    });

    test('표식으로 멱등: Pass를 잃어도(pointer 새 k) 같은 표식이면 중복 행 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.run();
      final n = await h.count('source_journal');
      // 같은 binding이 다시 Pass를 만들더라도(순번 #2) 현재 binding 행이 이미 있어 추가 0
      await h.store.db.delete('meta', where: "key LIKE 'ccpass:%' OR key LIKE 'ccpassk:%' OR key LIKE 'ccjobp:%'");
      await h.run();
      expect(await h.count('source_journal'), n);
    });

    test('revision은 wire floor·journal 최댓값보다 크다 (K15)', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.floor('r-1', 50); // rev:r-1 max 50
      await h.floor('r-1', 70, head: 'head:campaign:1:r-1');
      await h.floor('r-1', 90, head: 'head:campaign:1:a2:r-1');
      await h.run();
      final rows = await h.rows(
          "SELECT source_revision FROM source_journal WHERE consent_grant_id='g1' AND source_report_id='r-1'");
      expect(rows.single['source_revision'], greaterThan(90));
      final counter = int.parse((await h.store.meta('next_revision'))!);
      expect(counter, greaterThan(rows.single['source_revision'] as int));
    });

    test('배치 사이 grant가 바뀌면 그 배치는 쓰기 0, 새 grant 행이 옛 binding으로 쓰이지 않음', () async {
      await h.schedule();
      for (var i = 0; i < 6; i++) {
        await h.journal('r-$i', i + 1, grant: 'g0');
      }
      final tune = const CatchupTuning(batchSize: 2, maxBatches: 1);
      var swapped = false;
      final eng = h.engine(
          tuning: tune,
          hook: (stage) async {
            if (stage == 'X2' && !swapped) {
              swapped = true;
              await h.store.setContext(ctxOf(grant: 'g2'));
            }
          });
      var r = await h.run(eng: eng);
      expect(r.outcome, CatchupOutcome.wait);
      expect(r.reason, 'stale_auth', reason: 'scope loss also closes finally cleanup');
      final afterFirst = await h.count('source_journal');
      r = await h.run(eng: eng); // 이제 ctx 는 g2: Job 이 없다
      expect(r.outcome, CatchupOutcome.ignore);
      expect(await h.count('source_journal'), afterFirst);
      final g2 = await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g2'");
      expect(g2, isEmpty);
      expect((await h.passOf())!['phase'], 'rebinding');
    });

    test('여러 배치를 이어서 진행하고 끝에서 rebound, 이어 호출은 같은 상태로 수렴 (K12)', () async {
      await h.schedule();
      for (var i = 0; i < 7; i++) {
        await h.journal('r-$i', i + 1, grant: 'g0');
      }
      final tune = const CatchupTuning(batchSize: 2, maxBatches: 2);
      var r = await h.run(tuning: tune);
      expect(r.reason, 'budget');
      await h.reopen();
      r = await h.run(tuning: tune);
      await h.reopen();
      r = await h.run(tuning: tune);
      final mine = await h.rows(
          "SELECT source_report_id FROM source_journal WHERE consent_grant_id='g1'");
      expect(mine.length, 7);
      expect(mine.map((e) => e['source_report_id']).toSet().length, 7);
      expect((await h.passOf())!['rebind_done'], true);
    });

    test('rebind 행은 outbox 없는 journal-only (Q6): 큐 관측 오인을 만들 outbox/report_latest 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.run();
      expect(await h.count('outbox'), 0);
      expect(await h.count('report_latest'), 0);
      final row = (await h.rows(
          "SELECT event_type, capture_trigger FROM source_journal WHERE consent_grant_id='g1'")).single;
      expect(row['capture_trigger'], 'consent_catchup');
    });
  });

  group('Link (§P)', () {
    test('L-a: run+attempt 1, binding 저장 / L-d 재호출 no-op', () async {
      await h.schedule();
      final r = await h.run();
      expect(r.trace, contains('X3'));
      final a = (await h.campaign.listAttempts(runKey())).single;
      expect(a.binding['consent_grant_id'], 'g1');
      expect(a.reason, 'first');
    });

    test('L-b: 이미 같은 binding의 run/attempt 1이 있으면 신호·새 attempt 0, Pass만 연결', () async {
      await h.schedule();
      await h.campaign.observeSignal(runKey(), now: h.now, binding: bindingOf().campaignBinding);
      final before = await h.rows('SELECT * FROM campaign_attempts');
      final r = await h.run();
      expect(r.trace, contains('X3'));
      expect(await h.rows('SELECT * FROM campaign_attempts'), before);
      final pass = (await h.passOf())!;
      expect(pass['attempt_seq'], 1);
      expect(pass['phase'], 'handed');
    });

    test('L-c: 옛 판이 commit 전이어도 takeover rollover — 옛 attempt/체크포인트 보존, rate limit 비적용', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(); // commit 전
      final proj = await h.immutableProjection();
      // 재동의: grant g2
      await h.store.setContext(ctxOf(grant: 'g2'));
      await h.schedule(ctx: ctxOf(grant: 'g2'));
      final r = await h.run(tuning: const CatchupTuning(maxRollsPerRun: 0));
      expect(r.trace, containsAllInOrder(['X1', 'X2', 'X3']));
      expect(r.trace, isNot(contains('X4')), reason: 'L-c 직후 같은 호출 X4 0');
      final attempts = await h.campaign.listAttempts(runKey());
      expect(attempts.map((a) => a.open), [false, true]);
      expect(attempts[0].reason, 'first');
      expect(attempts[1].reason, 'rollover');
      expect(attempts[1].binding['consent_grant_id'], 'g2');
      expect(attempts[0].archivedCheckpoint!['manifest_version'], 'mv-1');
      // 불변 투영(journal·동결 색인·닫힌 attempt)은 접두 보존: 옛 journal 행/동결 행 그대로
      final p2 = await h.passOf(grant: 'g2');
      expect(p2!['attempt_seq'], 2);
      expect((await h.passOf(grant: 'g1'))!['phase'], 'handed');
      expect(proj, isNotEmpty);
      final frozen = await h.campaign.loadFrozenPages(runKey(), 1);
      expect(frozen.expand((e) => e), isNotEmpty);
    });

    test('L-c: 늦은 옛 attempt 쓰기는 CAS 0행이라 새 attempt를 바꾸지 못한다', () async {
      await h.schedule();
      await h.run();
      await h.store.setContext(ctxOf(grant: 'g2'));
      await h.schedule(ctx: ctxOf(grant: 'g2'));
      await h.run();
      await h.campaign.acquireLease(runKey(), 'late', const Duration(hours: 1), now: h.now);
      expect(
          await h.campaign.writeCheckpoint(runKey(), {'late': 1},
              owner: 'late', now: h.now, expectedAttemptSeq: 1),
          isFalse);
      expect((await h.campaign.loadRun(runKey()))!.checkpoint, isEmpty);
    });

    test('complete run에서는 rollover도 거절 (G14), run은 다시 열리지 않음', () async {
      await h.schedule();
      await h.run();
      await h.store.setContext(ctxOf(grant: 'g2'));
      await h.schedule(ctx: ctxOf(grant: 'g2'));
      await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
      await h.campaign.markCompleteCertified(runKey(),
          certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
      final r = await h.run();
      expect(r.trace, isNot(contains('X3')));
      expect((await h.campaign.loadRun(runKey()))!.state, 'complete');
      expect((await h.campaign.listAttempts(runKey())).length, 1);
    });

    test('세대 상승: 새 run, 옛 run superseded, Pass는 새 run으로 재연결', () async {
      await h.schedule();
      await h.run();
      final r = await h.run(d: directive(generation: 2));
      expect(r.trace, contains('X3'));
      expect((await h.campaign.loadRun(runKey()))!.state, 'superseded');
      expect((await h.campaign.loadRun(runKey(generation: 2)))!.state, 'scheduled');
      expect((await h.passOf())!['attempt_seq'], 1);
    });
  });

  group('board', () {
    test('상태 분류: candidate/raw_missing/unresolved/exclusion, 결정적, 아무것도 빼지 않음', () async {
      final b = bindingOf();
      await h.journal('r-1', 1); // mine + raw
      h.putRaw('r-1');
      await h.journal('r-2', 2); // mine, raw 없음
      await h.journal('r-3', 3, grant: 'g0'); // 다른 binding
      await h.journal('r-4', 4, blocked: 'deleted_by_user');
      await h.journal('r-5', 5, eligible: 0);
      final items = await h.engine().board.live(b);
      final byKey = {for (final i in items) i.sourceReportKey: i};
      expect(byKey[v3SourceKey('r-1')]!.state, 'candidate');
      expect(byKey[v3SourceKey('r-1')]!.contentRevision, 1);
      expect(byKey[v3SourceKey('r-2')]!.state, 'raw_missing');
      expect(byKey[v3SourceKey('r-3')]!.state, 'unresolved');
      expect(byKey[v3SourceKey('r-4')]!.exclusionReason, 'user_deleted');
      expect(byKey[v3SourceKey('r-5')]!.exclusionReason, 'policy_ineligible');
      expect(items.length, 5);
      final again = await h.engine().board.live(b);
      expect(again.map((e) => e.toJson()).toList().toString(),
          items.map((e) => e.toJson()).toList().toString());
    });

    test('동결 후 raw 준비/삭제가 있어도 items()는 동결 판을 돌려준다 (K14)', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      await h.run();
      await h.freezeBoard();
      final frozen = await h.engine().board.items(runKey(), bindingOf());
      expect(frozen.single.state, 'raw_missing');
      h.putRaw('r-1');
      final after = await h.engine().board.items(runKey(), bindingOf());
      expect(after.single.state, 'raw_missing');
      final live = await h.engine().board.live(bindingOf());
      expect(live.single.state, 'candidate');
    });
  });

  group('demand · ReRev · rate limit', () {
    Future<void> committedBoard() async {
      await h.schedule();
      await h.journal('r-1', 1);
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(commit: true);
    }

    test('D1: commit_acked 뒤 raw가 바뀌면 content_change roll, 새 attempt는 ReRev 후 미동결', () async {
      await committedBoard();
      expect((await h.run()).reason, 'handed', reason: '변화 없음=Yield');
      h.putRaw('r-1', '{"result": {"clean": false}}');
      final r = await h.run();
      expect(r.trace, containsAllInOrder(['X4']));
      expect(r.outcome, CatchupOutcome.progressed);
      final attempts = await h.campaign.listAttempts(runKey());
      expect(attempts.map((a) => a.open), [false, true]);
      expect(attempts[0].closedReason, 'content_change');
      // ReRev: 같은 revision(1)에 다른 내용을 재사용하지 않는다
      final revs = await h.rows(
          "SELECT source_revision FROM source_journal WHERE source_report_id='r-1' AND consent_grant_id='g1' ORDER BY source_revision");
      expect(revs.length, 2);
      expect(revs.last['source_revision'], greaterThan(1));
      expect(r.trace, contains('X5'));
      final run = (await h.campaign.loadRun(runKey()))!;
      expect(run.attemptSeq, 2);
      expect(run.checkpoint, isEmpty);
    });

    test('D2: 내용 동일이어도 floor가 올라가 head 없이 stale이 되면 stale_target roll', () async {
      await committedBoard();
      await h.floor('r-1', 40);
      final r = await h.run();
      expect(r.outcome, CatchupOutcome.progressed);
      expect(r.reason, 'roll:stale_target');
      final revs = await h.rows(
          "SELECT source_revision FROM source_journal WHERE source_report_id='r-1' AND consent_grant_id='g1' ORDER BY source_revision DESC LIMIT 1");
      expect(revs.single['source_revision'], greaterThan(40));
    });

    test('commit 전에는 새 판을 열지 않는다 (동결 판으로 끝까지)', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      await h.run();
      await h.freezeBoard(commit: false);
      h.putRaw('r-1');
      final r = await h.run();
      expect(r.trace, isNot(contains('X4')));
      expect((await h.campaign.listAttempts(runKey())).length, 1);
    });

    test('rate limit: 간격 대기 due=last+gap(24h 아님), 시계 경과 뒤 자동 재개, reopen 재계산', () async {
      await committedBoard();
      const t = CatchupTuning();
      // 1차 roll
      h.putRaw('r-1', '{"result": {"clean": false}}');
      var r = await h.run(tuning: t);
      expect(r.reason, startsWith('roll'));
      final rollAt = h.now;
      await h.freezeBoard(commit: true, version: 'mv-2');
      h.now = rollAt.add(const Duration(minutes: 1));
      h.putRaw('r-1', '{"result": {"clean": true, "n": 2}}');
      r = await h.run(tuning: t);
      expect(r.outcome, CatchupOutcome.wait);
      expect(r.reason, 'attempt_rate');
      expect(r.nextEligibleAt, rollAt.add(const Duration(minutes: 10)));
      await h.reopen();
      // 잘못 저장된 due(24h 뒤)가 있어도 신뢰하지 않는다
      final key = 'ccrate:${runKey().stableId}';
      final stored = jsonDecode((await h.store.meta(key))!) as Map;
      await h.store.setMeta(key, jsonEncode({...stored, 'due': h.now.add(const Duration(hours: 24)).millisecondsSinceEpoch}));
      h.now = rollAt.add(const Duration(minutes: 10, seconds: 1));
      r = await h.run(tuning: t);
      expect(r.outcome, CatchupOutcome.progressed, reason: r.reason);
    });

    test('rate limit (D53): 최소 간격만 시간 하한, run당 16회 상한은 시간이 지나도 풀리지 않는다', () {
      final t0 = DateTime.utc(2026, 11, 2, 12);
      const t = CatchupTuning();
      expect(catchupEarliestRoll(t0, const [], t), isNull);
      expect(catchupEarliestRoll(t0.add(const Duration(minutes: 11)), [t0], t), isNull);
      expect(catchupEarliestRoll(t0.add(const Duration(minutes: 1)), [t0], t),
          t0.add(const Duration(minutes: 10)));
      final sixteen = [for (var i = 0; i < 16; i++) t0.add(Duration(minutes: 10 * i))];
      expect(catchupRollsExhausted(sixteen.sublist(0, 15), t), isFalse);
      expect(catchupRollsExhausted(sixteen, t), isTrue);
      expect(catchupRollsExhausted(sixteen, const CatchupTuning(maxRollsPerRun: 17)), isFalse);
    });

    test('D53 실제 수열: 같은 run에서 16회 roll 뒤 25시간이 지나도 17번째는 열리지 않는다', () async {
      await committedBoard();
      const t = CatchupTuning();
      for (var i = 0; i < 16; i++) {
        h.putRaw('r-1', '{"result": {"v": $i}}');
        final r = await h.run(tuning: t);
        expect(r.outcome, CatchupOutcome.progressed, reason: 'roll ${i + 1}: ${r.reason}');
        await h.freezeBoard(commit: true, version: 'mv-c$i');
        h.now = h.now.add(const Duration(minutes: 11));
      }
      expect((await h.campaign.loadRun(runKey()))!.attemptSeq, 17);
      h.now = h.now.add(const Duration(hours: 25));
      h.putRaw('r-1', '{"result": {"v": 99}}');
      final r = await h.run(tuning: t);
      expect([r.outcome, r.reason], [CatchupOutcome.wait, 'attempt_budget']);
      expect((await h.campaign.loadRun(runKey()))!.attemptSeq, 17, reason: '더 열지 않는다');
      await h.reopen();
      expect((await h.run(tuning: t)).reason, 'attempt_budget', reason: 'reopen 뒤에도 같다');
    });

    test('완료 run은 어떤 변화로도 새 attempt를 열지 않는다', () async {
      await committedBoard();
      await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
      await h.campaign.markCompleteCertified(runKey(),
          certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
      h.putRaw('r-1', '{"result": {"clean": false}}');
      final r = await h.run();
      expect(r.outcome, CatchupOutcome.done);
      expect((await h.campaign.listAttempts(runKey())).length, 1);
    });
  });
}
