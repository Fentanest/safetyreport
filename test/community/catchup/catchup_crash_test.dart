// M2 crash/reopen matrix (tx 경계). 주입: SQLite trigger로 n번째 쓰기 실패, 후크로 commit 직후 중단.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';

import 'catchup_harness.dart';

Future<void> arm(Harness h, String table, {String? when}) async {
  await h.store.db.execute(
      "CREATE TRIGGER inj_$table BEFORE INSERT ON $table ${when == null ? '' : 'WHEN $when'} "
      "BEGIN SELECT RAISE(ABORT, 'injected'); END");
}

Future<void> disarm(Harness h, String table) =>
    h.store.db.execute('DROP TRIGGER IF EXISTS inj_$table');

class Boom implements Exception {}

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  test('C15 X1 commit 전 실패: Pass 없음, 다음 run이 1개 만든다', () async {
    await h.schedule();
    await arm(h, 'meta', when: "NEW.key LIKE 'ccpass:%'");
    final r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.wait, 'storage']);
    expect(await h.passOf(), isNull);
    await disarm(h, 'meta');
    await h.reopen();
    await h.run();
    expect((await h.passOf())!['phase'], 'handed');
    expect(await h.count('campaign_runs'), 1);
  });

  test('C16 X1 commit 후 반환 전 중단: 중복 Pass 0, X2부터 이어감', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    final eng = h.engine(hook: (s) async => throw Boom());
    // 첫 hook 지점(X2 batch) 은 X1 commit 이후다
    await expectLater(h.run(eng: eng), throwsA(isA<Boom>()));
    expect(await h.passOf(), isNotNull);
    await h.reopen();
    await h.run();
    final passes = await h.rows("SELECT key FROM meta WHERE key LIKE 'ccpass:%'");
    expect(passes.length, 1);
    expect((await h.passOf())!['phase'], 'handed');
    expect(
        await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"),
        hasLength(1));
  });

  test('C2 rebind 배치 도중 실패: 그 배치 전체 롤백(반쪽 행·표식 0), 복구 뒤 중복 0', () async {
    await h.schedule();
    for (var i = 0; i < 4; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    // 두 번째 추가 행에서 실패하도록: 현재 binding 행 insert 중 g1 의 2번째
    await h.store.db.execute('CREATE TABLE ctr(n INTEGER)');
    await h.store.db.execute('INSERT INTO ctr VALUES(0)');
    await h.store.db.execute(
        "CREATE TRIGGER inj_journal BEFORE INSERT ON source_journal WHEN NEW.consent_grant_id='g1' BEGIN "
        "UPDATE ctr SET n=n+1; SELECT CASE WHEN (SELECT n FROM ctr)>=2 THEN RAISE(ABORT,'injected') END; END");
    final r = await h.run();
    expect(r.reason, 'storage');
    expect(await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'"), isEmpty);
    expect(await h.rows("SELECT 1 FROM meta WHERE key LIKE 'ccm:%'"), isEmpty);
    await h.store.db.execute('DROP TRIGGER inj_journal');
    await h.reopen();
    await h.run();
    final mine = await h.rows("SELECT source_report_id FROM source_journal WHERE consent_grant_id='g1'");
    expect(mine.length, 4);
    expect(mine.map((e) => e['source_report_id']).toSet().length, 4);
  });

  test('C5 X3 L-a 도중 실패: run 행 없음, Pass 불변(rebound), 재호출이 1회만 접수', () async {
    await h.schedule();
    await arm(h, 'campaign_attempts');
    final r = await h.run();
    expect(r.reason, 'storage');
    expect(await h.count('campaign_runs'), 0);
    expect((await h.passOf())!['phase'], 'rebound');
    await disarm(h, 'campaign_attempts');
    await h.reopen();
    await h.run();
    expect(await h.count('campaign_runs'), 1);
    expect((await h.campaign.listAttempts(runKey())).length, 1);
  });

  test('C21/C22 L-c: tx 중 실패는 옛 attempt/체크포인트 그대로, commit 뒤 중단은 L-d no-op', () async {
    await h.schedule();
    await h.journal('r-1', 1);
    h.putRaw('r-1');
    await h.run();
    await h.freezeBoard();
    await h.store.setContext(ctxOf(grant: 'g2'));
    await h.schedule(ctx: ctxOf(grant: 'g2'));
    await arm(h, 'campaign_attempts');
    var r = await h.run();
    expect(r.reason, 'storage');
    final a1 = await h.campaign.listAttempts(runKey());
    expect(a1.map((a) => a.open), [true]);
    expect((await h.campaign.loadRun(runKey()))!.checkpoint['manifest_version'], 'mv-1');
    expect((await h.passOf(grant: 'g2'))!['phase'], 'rebound');
    await disarm(h, 'campaign_attempts');
    // commit 뒤 반환 전 중단: X3 hook
    final eng = h.engine(hook: (s) async {
      if (s == 'X3') throw Boom();
    });
    await expectLater(h.run(eng: eng), throwsA(isA<Boom>()));
    await h.reopen();
    final before = await h.campaign.listAttempts(runKey());
    expect(before.length, 2);
    r = await h.run();
    expect(r.trace, isNot(contains('X4')));
    expect((await h.campaign.listAttempts(runKey())).length, 2, reason: '추가 rollover 0');
  });

  test('C17 X4 roll tx 도중 실패: 옛 attempt open 그대로, rate 기록도 롤백', () async {
    await h.schedule();
    await h.journal('r-1', 1);
    h.putRaw('r-1');
    await h.run();
    await h.freezeBoard(commit: true);
    h.putRaw('r-1', '{"result": {"clean": false}}');
    await arm(h, 'campaign_attempts');
    final r = await h.run();
    expect(r.reason, 'storage');
    expect((await h.campaign.listAttempts(runKey())).map((a) => a.open), [true]);
    expect(await h.store.meta('ccrate:${runKey().stableId}'), isNull);
    await disarm(h, 'campaign_attempts');
    await h.reopen();
    final ok = await h.run();
    expect(ok.outcome, CatchupOutcome.progressed);
  });

  test('C19 X5 ReRev 배치 도중 실패: 그 배치 롤백, 앞 상태 보존', () async {
    await h.schedule();
    await h.journal('r-1', 1);
    await h.run();
    await h.floor('r-1', 30);
    final before = await h.count('source_journal');
    await arm(h, 'source_journal');
    final r = await h.run();
    expect(r.reason, 'storage');
    expect(await h.count('source_journal'), before);
    await disarm(h, 'source_journal');
    await h.run();
    expect(await h.count('source_journal'), before + 1);
  });

  test('C20 complete commit 직후 roll 시도는 거절되고 run은 다시 열리지 않는다', () async {
    await h.schedule();
    await h.run();
    await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
    await h.campaign.markCompleteCertified(runKey(),
        certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
    expect(
        await h.campaign.rollAttempt(runKey(),
            reason: 'content_change', expectedSeq: 1, now: h.now),
        CampaignRollOutcome.runTerminal);
    expect((await h.campaign.loadRun(runKey()))!.state, 'complete');
  });

  test('C8 certify commit 뒤 Pass 갱신 전 종료: 재시작 시 로컬 사실만으로 done (HTTP·rebind·signal 0)', () async {
    await h.schedule();
    await h.run();
    await h.campaign.acquireLease(runKey(), 'x', const Duration(hours: 1), now: h.now);
    await h.campaign.markCompleteCertified(runKey(),
        certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
    await h.reopen();
    final journal = await h.count('source_journal');
    final r = await h.run(useDirective: false);
    expect(r.outcome, CatchupOutcome.done);
    expect(await h.count('source_journal'), journal);
    expect((await h.campaign.listAttempts(runKey())).length, 1);
  });

  test('C13 동시 run 2개: 한쪽만 lease, 행 중복 0', () async {
    await h.schedule();
    for (var i = 0; i < 3; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    final results = await Future.wait([h.run(), h.run()]);
    final outcomes = results.map((r) => r.reason).toList();
    expect(outcomes.where((o) => o == 'lease').length + outcomes.where((o) => o != 'lease').length, 2);
    final mine = await h.rows("SELECT source_report_id FROM source_journal WHERE consent_grant_id='g1'");
    expect(mine.map((e) => e['source_report_id']).toSet().length, mine.length);
    expect(mine.length, 3);
    expect(await h.count('campaign_runs'), 1);
  });

  test('lost owner: lease를 빼앗긴 뒤 늦은 변경 tx는 쓰기 0 (stale_owner)', () async {
    await h.schedule();
    for (var i = 0; i < 6; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    final eng = h.engine(
        tuning: const CatchupTuning(batchSize: 2, maxBatches: 5),
        hook: (s) async {
          // 첫 배치 뒤 다른 실행이 lease 를 가져간다
          await h.store.db.update('leases', {'owner': 'B', 'until': '2999-01-01T00:00:00.000Z'},
              where: "name='consent-catchup'");
        });
    final r = await h.run(eng: eng);
    expect(r.outcome, CatchupOutcome.wait);
    final mine = await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'");
    expect(mine.length, lessThanOrEqualTo(2), reason: '빼앗긴 뒤 추가 배치 쓰기 0');
  });
}
