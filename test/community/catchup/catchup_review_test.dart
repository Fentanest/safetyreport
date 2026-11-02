// M2 재검수(reviews/mobile-m2-d546e84b.md) 반례 회귀: P2-A~E. 같은 유형 전수 포함.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/catchup/catchup_v3.dart';
import 'package:safetyreport/community/consent_catchup.dart';

import 'catchup_harness.dart';

CatchupBinding bindingOf({String grant = 'g1'}) => CatchupBinding(
  ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1',
  connection: 'c1', epoch: 7, grant: grant,
);

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  group('P2-A ReRev는 삭제·불가 사유를 지워 후보로 되살리지 않는다', () {
    test('현재 binding 행이 deleted_by_user + floor 상승: 새 행 0, board=exclusion_requested', () async {
      await h.schedule();
      await h.journal('r-1', 1, blocked: 'deleted_by_user');
      h.putRaw('r-1');
      await h.floor('r-1', 50);
      final before = await h.count('source_journal');
      await h.run();
      await h.run();
      expect(await h.count('source_journal'), before);
      final board = await h.engine().board.live(bindingOf());
      expect(board.single.state, 'exclusion_requested');
      expect(board.single.exclusionReason, 'user_deleted');
    });

    test('다른 binding의 최신 행이 삭제된 경우(전체 최신 행 기준)도 부활 0', () async {
      await h.schedule();
      await h.journal('r-1', 1); // 현재 binding, 정상
      await h.journal('r-1', 2, grant: 'g0', blocked: 'deleted_by_user'); // 이후 삭제 기록
      h.putRaw('r-1');
      await h.floor('r-1', 50);
      final before = await h.count('source_journal');
      await h.run();
      expect(await h.count('source_journal'), before, reason: 'rebind·ReRev 모두 복제 0');
      expect((await h.engine().board.live(bindingOf())).single.state, 'exclusion_requested');
    });

    test('rawReplace(D3 경로)·ineligible·미저장 행도 같다', () async {
      await h.schedule();
      await h.journal('r-1', 1, eligible: 0);
      await h.journal('r-2', 2, save: 'pending');
      await h.floor('r-1', 60);
      await h.floor('r-2', 60);
      final before = await h.count('source_journal');
      await h.run();
      expect(await h.count('source_journal'), before);
    });
  });

  group('P2-B ReRev는 다른 fingerprint 행을 복제하지 않는다', () {
    test('혼합 fp: 대상 fp의 행만 늘고 호출을 반복해도 증가·무한 반복 0', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      await h.journal('r-1', 2, fp: 'fp-other');
      await h.floor('r-1', 50);
      await h.run();
      final c1 = await h.count('source_journal');
      await h.run();
      await h.run();
      expect(await h.count('source_journal'), c1, reason: '수렴');
      expect(await h.rows("SELECT 1 FROM source_journal WHERE contributor_fingerprint='fp-other'"),
          hasLength(1));
      final mine = await h.rows(
          "SELECT source_revision FROM source_journal WHERE contributor_fingerprint='fp1' ORDER BY source_revision DESC LIMIT 1");
      expect(mine.single['source_revision'], greaterThan(50), reason: 'fp1 자신은 stale에서 회복');
    });
  });

  group('P2-C owner·로그인 세대는 변경 tx 직전에 다시 확인한다', () {
    test('verify 대기 중 owner 전환: 모든 쓰기 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final r = await h.engine().run(
        protocol: CatchupProtocol.v3,
        directive: directive(),
        verify: () async {
          h.sessionOwner = 'owner-2';
          return true;
        },
      );
      expect(r.outcome, CatchupOutcome.wait);
      expect(await h.count('source_journal'), 1);
      expect(await h.passOf(), isNull);
      expect(await h.count('campaign_runs'), 0);
    });

    test('rebind 배치 사이 owner 전환: 그 뒤 쓰기 0', () async {
      await h.schedule();
      for (var i = 0; i < 6; i++) {
        await h.journal('r-$i', i + 1, grant: 'g0');
      }
      final eng = h.engine(
          tuning: const CatchupTuning(batchSize: 2, maxBatches: 5),
          hook: (s) async => h.sessionOwner = 'owner-2');
      await h.run(eng: eng);
      expect(await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"),
          hasLength(2), reason: '첫 배치 이후 추가 0');
    });

    test('같은 owner 문자열이어도 로그인 세대가 바뀌면 거절', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      var epoch = 'e1';
      final eng = CatchupEngine(
        store: h.store,
        sessionOwner: () async => owner,
        sessionEpoch: () async => epoch,
        clock: () => h.now,
        loadRaw: h.loadRaw,
        afterBatchForTest: (s) async => epoch = 'e2',
      );
      final r = await h.run(eng: eng);
      expect(r.outcome, CatchupOutcome.wait);
      expect(await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"),
          hasLength(lessThanOrEqualTo(1)));
    });

    test('G6/G14 lease 없는 done 기록도 owner 확인', () async {
      await h.schedule();
      await h.run();
      await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
      await h.campaign.markCompleteCertified(runKey(),
          certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
      var calls = 0;
      final eng = CatchupEngine(
        store: h.store,
        sessionOwner: () async => ++calls == 1 ? owner : 'owner-2',
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      final r = await h.run(eng: eng);
      expect(r.outcome, isNot(CatchupOutcome.done));
      expect((await h.passOf())!['phase'], 'handed');
    });
  });

  group('P2-D grant 순서 미상은 쓰기 전에 wait', () {
    test('시각 없는 다른 grant 예약: Pass·run·journal 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.store.setMeta(
          ConsentCatchup.jobKey(ctxOf(grant: 'g2')), '{"phase":"completed"}');
      final proj = await h.immutableProjection();
      final r = await h.run();
      expect(r.reason, 'grant_order_unknown');
      expect(await h.passOf(), isNull);
      expect(await h.count('campaign_runs'), 0);
      expect(await h.immutableProjection(), proj);
    });
  });

  group('P2-E handed Pass의 run 행 소실은 G11 resignal로 복구', () {
    test('run 행만 소실(attempt 보존, 동결 있음): 같은 key 복구, 이력 불변, 새 판으로 이어짐', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(commit: true);
      final frozen = await h.campaign.loadFrozenPages(runKey(), 1);
      final attempts0 = await h.rows('SELECT * FROM campaign_attempts');
      await h.store.db.delete('campaign_runs');
      await h.reopen();
      final r = await h.run();
      expect(r.trace, contains('X3'));
      final run = (await h.campaign.loadRun(runKey()))!;
      expect(run.state, 'scheduled');
      expect(await h.campaign.loadFrozenPages(runKey(), 1), frozen, reason: '동결 이력 보존');
      final attempts = await h.campaign.listAttempts(runKey());
      expect(attempts.length, 2);
      expect(attempts[0].closedReason, 'run_lost');
      expect(attempts[1].open, isTrue);
      expect(run.attemptSeq, 2);
      expect(attempts0.length, 1);
      expect((await h.passOf())!['attempt_seq'], 2);
      // 반복 호출은 추가 변화 0
      final again = await h.rows('SELECT * FROM campaign_attempts');
      await h.run();
      expect(await h.rows('SELECT * FROM campaign_attempts'), again);
    });

    test('run·attempt 모두 소실: 새로 attempt 1', () async {
      await h.schedule();
      await h.run();
      await h.store.db.delete('campaign_runs');
      await h.store.db.delete('campaign_attempts');
      await h.run();
      expect((await h.campaign.loadRun(runKey()))!.attemptSeq, 1);
      expect((await h.campaign.listAttempts(runKey())).single.open, isTrue);
    });

    test('동결 없는 open attempt만 남은 경우는 그 attempt를 그대로 쓴다', () async {
      await h.schedule();
      await h.run();
      await h.store.db.delete('campaign_runs');
      await h.run();
      expect((await h.campaign.listAttempts(runKey())).length, 1);
      expect((await h.campaign.loadRun(runKey()))!.attemptSeq, 1);
    });

    test('더 높은 세대 run이 있으면 복구하지 않는다 (stale)', () async {
      await h.schedule();
      await h.run();
      await h.run(d: directive(generation: 2));
      await h.store.db.delete('campaign_runs', where: 'generation=1');
      final r = await h.run();
      expect(r.outcome, CatchupOutcome.wait);
      expect(await h.campaign.loadRun(runKey()), isNull);
    });
  });

  group('R2 재검수: tx 안 owner 근거·복구 분류', () {
    test('R2-P2-A tx 첫 문장의 owner 재읽기: 사전 확인 직후 전환도 변경 0 (X1)', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      var calls = 0;
      final eng = CatchupEngine(
        store: h.store,
        // G4 읽기와 _ownerOk 사전 확인(2회)까지 owner-1, tx 안 첫 읽기부터 owner-2
        sessionOwner: () async => ++calls <= 2 ? owner : 'owner-2',
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      final r = await h.run(eng: eng);
      expect(r.outcome, CatchupOutcome.wait);
      expect(await h.passOf(), isNull);
      expect(await h.count('source_journal'), 1);
    });

    test('R2-P2-A G5 supersede도 tx 안 owner·근거 재확인: 전환되면 overlay·Pass 변경 0', () async {
      await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g1')),
          '{"phase":"pending","scheduled_at":"2026-11-01T00:00:00.000Z"}');
      await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
          '{"phase":"pending","scheduled_at":"2026-11-02T00:00:00.000Z"}');
      var calls = 0;
      final eng = CatchupEngine(
        store: h.store,
        sessionOwner: () async => ++calls <= 1 ? owner : 'owner-2',
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      final r = await h.run(eng: eng);
      expect(r.reason, 'stale_owner');
      expect(await h.store.meta(CatchupEngine.overlayKey(ConsentCatchup.jobKey(ctxOf(grant: 'g1')))), isNull);
    });

    test('R2-P2-A G6 done 기록: 근거(완료 run)와 owner를 tx 안에서 확인', () async {
      await h.schedule();
      await h.run();
      // 완료 근거가 사라지면(run 행 삭제) done을 쓰지 않는다
      await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
      await h.campaign.markCompleteCertified(runKey(),
          certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
      var calls = 0;
      final eng = CatchupEngine(
        store: h.store,
        sessionOwner: () async => ++calls <= 2 ? owner : 'owner-2',
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      final r = await h.run(eng: eng, useDirective: false);
      expect(r.outcome, isNot(CatchupOutcome.done));
      expect((await h.passOf())!['phase'], 'handed');
    });

    test('R2-P2-B 복구된 미동결 attempt의 binding이 현재와 다르면 새 seq로 넘긴다 (이전 binding 불변)', () async {
      await h.schedule();
      await h.run(); // g1 / a1 미동결
      await h.store.db.delete('campaign_runs');
      await h.store.setContext(ctxOf(grant: 'g2'));
      await h.schedule(ctx: ctxOf(grant: 'g2'));
      await h.run();
      final attempts = await h.campaign.listAttempts(runKey());
      expect(attempts.map((a) => a.binding['consent_grant_id']), ['g1', 'g2']);
      expect(attempts[0].open, isFalse);
      expect(attempts[1].open, isTrue);
      expect((await h.passOf(grant: 'g2'))!['attempt_seq'], 2);
    });

    test('R2-P2-C run·attempt 행만 소실되고 frozen 이력이 남으면 그 seq를 재사용하지 않는다', () async {
      await h.schedule();
      await h.journal('r-1', 1);
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(commit: true);
      final frozen = await h.campaign.loadFrozenPages(runKey(), 1);
      await h.store.db.delete('campaign_runs');
      await h.store.db.delete('campaign_attempts');
      h.putRaw('r-1', '{"result": {"changed": true}}');
      await h.run();
      final run = (await h.campaign.loadRun(runKey()))!;
      expect(run.attemptSeq, 2, reason: 'a1 namespace는 frozen 이력이 점유');
      expect(await h.campaign.loadFrozenPages(runKey(), 1), frozen, reason: '이력 불변');
      // 새 판 B를 a2에 동결할 수 있다
      await h.freezeBoard(commit: true, version: 'mv-b');
      expect((await h.campaign.loadFrozenPages(runKey(), 2)).expand((e) => e), isNotEmpty);
    });
  });

  group('R3-P2-C 색인/items 중 한쪽만 남아도 그 seq는 동결 이력으로 점유', () {
    for (final lose in ['campaign_attempt_items', 'campaign_attempt_source']) {
      test('$lose 소실 + open attempt 보존: 같은 seq 재사용 0, 새 판 동결 가능, 남은 이력 불변', () async {
        await h.schedule();
        await h.journal('r-1', 1);
        h.putRaw('r-1');
        await h.run();
        await h.freezeBoard(commit: true);
        final remainTable = lose == 'campaign_attempt_items'
            ? 'campaign_attempt_source'
            : 'campaign_attempt_items';
        await h.store.db.delete('campaign_runs');
        await h.store.db.delete(lose);
        final remain = await h.rows('SELECT * FROM $remainTable');
        expect(remain, isNotEmpty);
        h.putRaw('r-1', '{"result": {"changed": true}}');
        await h.run();
        final run = (await h.campaign.loadRun(runKey()))!;
        expect(run.attemptSeq, 2, reason: 'a1은 남은 동결 이력이 점유');
        expect(await h.rows('SELECT * FROM $remainTable WHERE attempt_seq=1'), remain,
            reason: '남은 이력 지우지 않음');
        await h.freezeBoard(commit: true, version: 'mv-b'); // PK 충돌 없이 a2 동결
        expect((await h.campaign.listAttempts(runKey())).first.open, isFalse);
      });
    }
  });
}
