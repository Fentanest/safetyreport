// M2 crash matrix 나머지 행 (C1·C3·C4·C6·C7·C9·C10·C11·C12·C14·C18·C23·C24).
// 이미 있는 행(C2·C5·C8·C13·C15~C17·C19~C22·lost-owner)은 catchup_crash_test.dart.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/consent_catchup.dart';

import 'catchup_harness.dart';

class Boom implements Exception {}

Future<void> arm(Harness h, String table, {String? when, String? tag}) =>
    h.store.db.execute(
        "CREATE TRIGGER inj_${tag ?? table} BEFORE INSERT ON $table ${when == null ? '' : 'WHEN $when'} "
        "BEGIN SELECT RAISE(ABORT, 'injected'); END");

Future<void> disarm(Harness h, String table, {String? tag}) =>
    h.store.db.execute('DROP TRIGGER IF EXISTS inj_${tag ?? table}');

Future<void> job(Harness h, String grant, int sec) => h.store.setMeta(
    ConsentCatchup.jobKey(ctxOf(grant: grant)),
    jsonEncode({
      'phase': 'pending',
      'scheduled_at': DateTime.utc(2026, 11, 1, 0, 0, sec).toIso8601String(),
    }));

Future<String> signature(Harness h, {String grant = 'g1'}) async {
  final rows = await h.rows(
      'SELECT source_report_id s, consent_grant_id g, capture_trigger t FROM source_journal ORDER BY s, g, t');
  final runs = await h.rows('SELECT state, attempt_seq FROM campaign_runs ORDER BY run_key');
  final pass = await h.passOf(grant: grant);
  return jsonEncode([rows, runs, pass?['phase'], await h.count('campaign_attempts')]);
}

Future<void> settle(Harness h, {CatchupTuning tuning = const CatchupTuning()}) async {
  for (var i = 0; i < 8; i++) {
    await h.run(tuning: tuning);
  }
}

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  test('C1 schedule insert 실패: Job 없음, 다음 schedule이 1개 만든다, 반복은 no-op', () async {
    await arm(h, 'meta', when: "NEW.key LIKE 'consent_catchup:%'");
    await expectLater(h.schedule(), throwsA(anything));
    expect(await h.jobBytes(ctxOf()), '');
    await disarm(h, 'meta');
    await h.schedule();
    final bytes = await h.jobBytes(ctxOf());
    expect(bytes, isNotEmpty);
    await h.schedule(lineage: true);
    expect(await h.jobBytes(ctxOf()), bytes, reason: '이미 있으면 다시 쓰지 않는다');
  });

  test('C3 배치 사이 중단 + cursor 유실: 표식·현재 binding 필터로 중복 행 0', () async {
    await h.schedule();
    for (var i = 0; i < 6; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    const small = CatchupTuning(batchSize: 2, maxBatches: 1);
    await h.run(tuning: small);
    final b = CatchupBinding(
        ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1',
        connection: 'c1', epoch: 7, grant: 'g1');
    final key = 'ccpass:${b.base}#1';
    final p = (jsonDecode((await h.store.meta(key))!) as Map).cast<String, Object?>();
    await h.store.setMeta(key, jsonEncode({...p, 'cursor': ''})); // cursor 유실
    await h.reopen();
    await settle(h, tuning: small);
    final mine = await h.rows("SELECT source_report_id FROM source_journal WHERE consent_grant_id='g1'");
    expect(mine.map((e) => e['source_report_id']).toSet().length, 6);
    expect(mine.length, 6, reason: '중복 행 0');
  });

  test('C4 rebind 끝(done 기록 전) 실패: 추가 행 0으로 이어서 handed', () async {
    await h.schedule();
    for (var i = 0; i < 3; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    await arm(h, 'meta', when: "NEW.key LIKE 'ccpass:%' AND NEW.value LIKE '%\"rebound\"%'");
    final r = await h.run();
    expect(r.reason, 'storage');
    final made = await h.count('source_journal');
    expect((await h.passOf())!['phase'], 'rebinding');
    await disarm(h, 'meta', tag: 'meta');
    await h.reopen();
    await h.run();
    expect(await h.count('source_journal'), made, reason: '빈 배치 한 번 더, 추가 행 0');
    expect((await h.passOf())!['phase'], 'handed');
  });

  test('C6 L-a commit 뒤 반환 전 중단: 신호 재기록·run 중복 0', () async {
    await h.schedule();
    final eng = h.engine(hook: (s) async {
      if (s == 'X3') throw Boom();
    });
    await expectLater(h.run(eng: eng), throwsA(isA<Boom>()));
    await h.reopen();
    final before = await h.rows('SELECT * FROM campaign_attempts');
    final r = await h.run();
    expect(r.trace, isNot(contains('X4')));
    expect(await h.rows('SELECT * FROM campaign_attempts'), before);
    expect(await h.count('campaign_runs'), 1);
  });

  test('C7 lane 실행 중 종료: handed에서 M2는 아무것도 다시 하지 않는다', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.run();
    final proj = await h.immutableProjection();
    final ver = (await h.passOf())!['ver'];
    await h.reopen();
    final r = await h.run();
    expect(r.outcome, CatchupOutcome.yielded);
    expect(await h.immutableProjection(), proj);
    expect((await h.passOf())!['ver'], ver);
  });

  test('C9 rebind 도중 grant 교체: 옛 Pass의 남은 배치는 쓰기 0, 새 grant만 진행', () async {
    await job(h, 'g1', 1);
    for (var i = 0; i < 4; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    var swapped = false;
    final eng = h.engine(
        tuning: const CatchupTuning(batchSize: 1, maxBatches: 3),
        hook: (s) async {
          if (s == 'X2' && !swapped) {
            swapped = true;
            await job(h, 'g2', 2);
            await h.store.setContext(ctxOf(grant: 'g2'));
          }
        });
    await h.run(eng: eng);
    // 가정: grant 교체로 옛 ticket의 scope를 잃으면 lease 해제(ticket 검증)는 생략되고 만료가 정리한다
    // (auth-fence §5.1). 그래서 새 grant의 진행은 lease TTL이 지난 뒤부터다.
    h.now = h.now.add(h.engine().tuning.leaseTtl + const Duration(seconds: 1));
    final g1Rows = (await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'")).length;
    expect(g1Rows, lessThanOrEqualTo(1));
    await settle(h);
    expect((await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g1'")).length, g1Rows,
        reason: '교체 뒤 g1 행 추가 0');
    expect((await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g2'")).length, 4);
    expect((await h.passOf(grant: 'g2'))!['phase'], 'handed');
  });

  test('C10 로그아웃/계정 전환: 다른 계정의 Job·run·journal 불변', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.run();
    final proj = await h.immutableProjection();
    final sig = await signature(h);
    h.sessionOwner = 'owner-2';
    var r = await h.run();
    expect(r.outcome, CatchupOutcome.wait);
    h.sessionOwner = null;
    r = await h.run();
    expect(r.reason, 'owner_unknown');
    await h.store.db.delete('context');
    r = await h.run();
    expect(r.outcome, CatchupOutcome.ignore);
    expect(await h.immutableProjection(), proj);
    await h.store.setContext(ctxOf());
    h.sessionOwner = owner;
    expect(await signature(h), sig);
  });

  test('C11 legacy 모양 Job 첫 v3 실행: 되살림·수정 0, raw_backfill 표시 불변', () async {
    final legacy = jsonEncode({'phase': 'completed', 'completed_at': '2026-11-01T00:00:00.000Z', 'handoff': 'raw_backfill'});
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf()), legacy);
    await h.store.setMeta('raw_backfill', 'marker');
    await h.run();
    expect(await h.jobBytes(ctxOf()), legacy);
    expect(await h.store.meta('raw_backfill'), 'marker');
  });

  group('C12 각 쓰기 실패(n번째) 뒤 복구는 정상 실행과 같은 상태로 수렴', () {
    Future<Harness> scenario() async {
      final x = await Harness.create();
      await x.schedule();
      for (var i = 0; i < 3; i++) {
        await x.journal('r-$i', i + 1, grant: 'g0');
        x.putRaw('r-$i');
      }
      return x;
    }

    test('기준(정상 실행) 상태', () async {
      final ref = await scenario();
      await settle(ref, tuning: const CatchupTuning(batchSize: 2));
      expect((await ref.passOf())!['phase'], 'handed');
      await ref.dispose();
    });

    for (final table in [
      'meta',
      'source_journal',
      'campaign_runs',
      'campaign_attempts',
      'leases',
    ]) {
      test('$table n=1..6 (주입 도달을 실제로 확인)', () async {
        const tune = CatchupTuning(batchSize: 2);
        final ref = await scenario();
        await settle(ref, tuning: tune);
        final want = await signature(ref);
        await ref.dispose();
        var reached = 0;
        for (var n = 1; n <= 6; n++) {
          final x = await scenario();
          await x.store.db.execute('CREATE TABLE ctr(n INTEGER)');
          await x.store.db.execute('INSERT INTO ctr VALUES(0)');
          // key 컬럼은 meta에만 있다: 조건은 meta에만 붙인다.
          final when = table == 'meta'
              ? "WHEN NEW.key LIKE 'cc%' OR NEW.key LIKE 'consent_catchup%' "
              : '';
          await x.store.db.execute(
              'CREATE TRIGGER inj_n BEFORE INSERT ON $table $when'
              'BEGIN UPDATE ctr SET n=n+1; '
              "SELECT CASE WHEN (SELECT n FROM ctr)>=$n THEN RAISE(ABORT,'injected_n$n') END; END");
          final before = await Witness.take(x);
          var injected = false;
          for (var i = 0; i < 3; i++) {
            final r = await x.run(tuning: tune);
            if (r.reason == 'storage') {
              // 주입된 오류만 인정한다 (SQL 오류·컬럼 없음은 실패)
              expect(x.sqlFaults.join(' '), contains('injected_n$n'), reason: '$table n=$n ${r.detail}');
              expect(r.detail, isNot(contains('no such column')));
              injected = true;
            }
          }
          if (injected) reached++;
          final mid = await Witness.take(x);
          expect(before.violations(mid), isEmpty, reason: '$table n=$n');
          await x.store.db.execute('DROP TRIGGER inj_n');
          await x.reopen();
          await settle(x, tuning: tune);
          expect(await signature(x), want, reason: '$table n=$n 복구 뒤 수렴');
          expect(await x.count('outbox'), 0);
          await x.dispose();
        }
        expect(reached, greaterThan(0), reason: '$table: n번째 쓰기 주입이 한 번도 도달하지 않음');
      }, timeout: const Timeout(Duration(minutes: 6)));
    }

    test('정상 첫 insert는 n번째 주입 전까지 성공한다 (검수자 반례)', () async {
      final x = await scenario();
      await x.store.db.execute('CREATE TABLE ctr(n INTEGER)');
      await x.store.db.execute('INSERT INTO ctr VALUES(0)');
      await x.store.db.execute(
          'CREATE TRIGGER inj_n BEFORE INSERT ON source_journal BEGIN '
          "UPDATE ctr SET n=n+1; SELECT CASE WHEN (SELECT n FROM ctr)>=6 THEN RAISE(ABORT,'injected') END; END");
      await x.journal('r-extra', 99); // 첫 insert는 성공해야 한다
      expect((await x.rows('SELECT n FROM ctr')).single['n'], 1);
      await x.dispose();
    });
  });

  test('C14 재동의가 rebind 중 두 번 더(g1→g2→g3): 옛 binding으로 board 안 만들고 옛 Job은 supersede', () async {
    await job(h, 'g1', 1);
    for (var i = 0; i < 4; i++) {
      await h.journal('r-$i', i + 1, grant: 'g0');
    }
    var step = 0;
    final eng = h.engine(
        tuning: const CatchupTuning(batchSize: 1, maxBatches: 2),
        hook: (s) async {
          if (s != 'X2') return;
          step++;
          if (step == 1) {
            await job(h, 'g2', 2);
            await h.store.setContext(ctxOf(grant: 'g2'));
          }
        });
    await h.run(eng: eng);
    // 가정: grant 교체로 옛 ticket의 scope를 잃으면 lease 해제(ticket 검증)는 생략되고 만료가 정리한다
    // (auth-fence §5.1). 그래서 새 grant의 진행은 lease TTL이 지난 뒤부터다.
    h.now = h.now.add(h.engine().tuning.leaseTtl + const Duration(seconds: 1));
    final eng2 = h.engine(
        tuning: const CatchupTuning(batchSize: 1, maxBatches: 2),
        hook: (s) async {
          if (s == 'X2') {
            await job(h, 'g3', 3);
            await h.store.setContext(ctxOf(grant: 'g3'));
          }
        });
    await h.run(eng: eng2);
    // 가정: grant 교체로 옛 ticket의 scope를 잃으면 lease 해제(ticket 검증)는 생략되고 만료가 정리한다
    // (auth-fence §5.1). 그래서 새 grant의 진행은 lease TTL이 지난 뒤부터다.
    h.now = h.now.add(h.engine().tuning.leaseTtl + const Duration(seconds: 1));
    await settle(h);
    expect((await h.passOf(grant: 'g3'))!['phase'], 'handed');
    for (final g in ['g1', 'g2']) {
      final n = (await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id=?", [g])).length;
      expect(n, lessThanOrEqualTo(2), reason: '$g: 교체 전 배치만');
    }
    expect((await h.rows("SELECT 1 FROM source_journal WHERE consent_grant_id='g3'")).length, 4);
    await h.store.setContext(ctxOf(grant: 'g1'));
    final r = await h.run();
    expect([r.outcome, r.reason], [CatchupOutcome.superseded, 'newer_grant']);
  });

  test('C18 동결 tx(items+index) 실패: 전부 미반영(미동결), M2는 그 attempt를 계속 준비·재동결 가능', () async {
    await h.schedule();
    await h.journal('r-1', 1);
    h.putRaw('r-1');
    await h.run();
    await arm(h, 'campaign_attempt_source');
    await expectLater(h.freezeBoard(), throwsA(anything));
    final run = (await h.campaign.loadRun(runKey()))!;
    expect(run.checkpoint, isEmpty);
    expect(await h.campaign.loadFrozenPages(runKey(), 1), isEmpty);
    await disarm(h, 'campaign_attempt_source');
    final r = await h.run();
    expect(r.outcome, CatchupOutcome.yielded);
    await h.freezeBoard();
    expect((await h.campaign.loadFrozenPages(runKey(), 1)).expand((e) => e), hasLength(1));
  });

  test('C23 L-b tx 실패: Pass 미연결 유지, 신호 중복 0 → 재실행 시 연결', () async {
    await h.schedule();
    await h.campaign.observeSignal(runKey(), now: h.now, binding: {
      'connection_id': 'c1', 'consent_grant_id': 'g1', 'writer_epoch': 7, 'contributor_fingerprint': 'fp1',
    });
    final before = await h.rows('SELECT * FROM campaign_attempts');
    await arm(h, 'meta', when: "NEW.key LIKE 'ccpass:%' AND NEW.value LIKE '%\"handed\"%'");
    final r = await h.run();
    expect(r.reason, 'storage');
    expect((await h.passOf())!['phase'], 'rebound');
    expect(await h.rows('SELECT * FROM campaign_attempts'), before);
    await disarm(h, 'meta');
    await h.reopen();
    await h.run();
    expect((await h.passOf())!['attempt_seq'], 1);
    expect(await h.rows('SELECT * FROM campaign_attempts'), before);
  });

  test('C24 새 attempt 생성 뒤 ReRev 일부 배치 후 중단: 이어서 완료, 중복 행·조기 동결 0', () async {
    await h.schedule();
    for (var i = 0; i < 3; i++) {
      await h.journal('r-$i', i + 1);
      h.putRaw('r-$i');
    }
    await h.run();
    await h.freezeBoard(commit: true);
    await h.store.setContext(ctxOf(grant: 'g2'));
    await h.store.setMeta(ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
        jsonEncode({'phase': 'pending', 'scheduled_at': '2099-01-01T00:00:00.000Z'}));
    await h.run(); // L-c rollover, 새 attempt 미동결
    expect((await h.campaign.openAttempt(runKey()))!.seq, 2);
    for (var i = 0; i < 3; i++) {
      await h.floor('r-$i', 100 + i);
    }
    final before = await h.count('source_journal');
    await h.run(tuning: const CatchupTuning(batchSize: 1, maxBatches: 1));
    final partial = await h.count('source_journal') - before;
    expect(partial, lessThan(3), reason: '일부 배치만');
    await h.reopen();
    await settle(h);
    expect(await h.count('source_journal') - before, 3, reason: 'source당 정확히 1행');
    expect((await h.campaign.loadRun(runKey()))!.checkpoint, isEmpty, reason: '동결 안 됨');
    final revs = await h.rows(
        "SELECT source_report_id s, MAX(source_revision) r FROM source_journal WHERE consent_grant_id='g2' GROUP BY s");
    for (final row in revs) {
      final idx = int.parse((row['s'] as String).substring(2));
      expect(row['r'] as int, greaterThan(100 + idx));
    }
  });
}
