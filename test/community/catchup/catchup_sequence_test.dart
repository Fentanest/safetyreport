// M2 연산 수열 조합 시험 (seed 0x4d324341) + 오라클 대조군.
// 오라클: 이력 witness(W_imm) + 전이 오라클 + 상태 술어 K1/K7/K15/A1, 그리고 수렴(고정점).
import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/consent_catchup.dart';

import 'catchup_harness.dart';

class Boom implements Exception {}

class Sim {
  Sim(this.h, this.seed);
  final Harness h;
  final int seed;
  final trace = <String>[];
  int grantNo = 1;
  int epoch = 7;
  int gen = 1;
  int nextSrc = 0;
  int clockStep = 0;
  final floors = <String, int>{};
  final srcIds = <String>[];
  late final Map<String, Object?> baseCtx;
  final jobBytes = <String, String>{};

  Map<String, Object?> get ctx => ctxOf(grant: 'g$grantNo', epoch: epoch);

  Future<void> setup() async {
    await scheduleJob();
    await h.journal('s0', 1, grant: 'g0');
    srcIds.add('s0');
    nextSrc = 1;
    h.putRaw('s0');
  }

  Future<void> scheduleJob() async {
    final c = ctx;
    final text = jsonEncode({
      'phase': 'pending',
      'scheduled_at': DateTime.utc(2026, 11, 1, 0, 0, grantNo).toIso8601String(),
    });
    await h.store.setMeta(ConsentCatchup.jobKey(c), text);
    jobBytes[ConsentCatchup.jobKey(c)] = text;
    await h.store.setContext(c);
  }

  Future<void> apply(String op, Random rnd) async {
    trace.add(op);
    final before = await Witness.take(h);
    final maxBefore = <String, int>{};
    for (final r in await h.rows(
        'SELECT source_report_id id, MAX(source_revision) m FROM source_journal GROUP BY source_report_id')) {
      maxBefore[r['id'] as String] = r['m'] as int;
    }
    final floorsBefore = Map<String, int>.from(floors);
    final completeBefore = {
      for (final r in await h.rows("SELECT run_key FROM campaign_runs WHERE state='complete'"))
        r['run_key'] as String,
    };
    final attemptsBefore = {
      for (final r in await h.rows('SELECT run_key, COUNT(*) c FROM campaign_attempts GROUP BY run_key'))
        r['run_key'] as String: r['c'] as int,
    };
    switch (op) {
      case 'run':
        await h.run(d: directive(generation: gen));
      case 'runSmall':
        await h.run(
            d: directive(generation: gen),
            tuning: const CatchupTuning(batchSize: 1, maxBatches: 1));
      case 'reopen':
        await h.reopen();
      case 'journalAdd':
        final id = 's${nextSrc++}';
        srcIds.add(id);
        final top = (await h.rows('SELECT MAX(source_revision) m FROM source_journal')).first['m'] as int? ?? 0;
        await h.journal(id, top + 1, grant: rnd.nextBool() ? 'g0' : 'g$grantNo');
        if (rnd.nextBool()) h.putRaw(id);
      case 'rawReady':
        final id = srcIds[rnd.nextInt(srcIds.length)];
        h.putRaw(id);
      case 'rawReplace':
        final id = srcIds[rnd.nextInt(srcIds.length)];
        h.putRaw(id, '{"result": {"v": ${rnd.nextInt(1000)}}}');
      case 'floorAdvance':
        final id = srcIds[rnd.nextInt(srcIds.length)];
        final v = (floors[id] ?? 0) + 5 + rnd.nextInt(20);
        floors[id] = v;
        await h.floor(id, v);
      case 'takeover':
        grantNo++;
        await scheduleJob();
      case 'clockAdvance':
        h.now = h.now.add(Duration(minutes: rnd.nextBool() ? 1 : 11));
      case 'certify':
        final run = await h.campaign.loadRun(runKey(generation: gen));
        if (run != null &&
            (run.state == CampaignStates.scheduled || run.state == CampaignStates.active)) {
          await h.campaign.acquireLease(run.key, 'x', const Duration(hours: 1), now: h.now);
          await h.campaign.markCompleteCertified(run.key,
              certificateId: 'c', certificateVerified: true, owner: 'x', now: h.now);
        }
      case 'generationUp':
        gen++;
      case 'freezeCommit':
        final run = await h.campaign.loadRun(runKey(generation: gen));
        if (run != null &&
            (run.state == CampaignStates.scheduled || run.state == CampaignStates.active) &&
            run.checkpoint['manifest_sha256'] == null) {
          // 현재 attempt binding 으로 live board 를 동결하고 commit 까지 (sender 흉내)
          final a = await h.campaign.openAttempt(run.key);
          final bind = a!.binding;
          if ('${bind['consent_grant_id']}' == 'g$grantNo') {
            await h.freezeBoard(commit: true, version: 'mv-${run.attemptSeq}-$seed', generation: gen);
          }
        }
      case 'crash':
        final stage = ['X2', 'X3', 'X5'][rnd.nextInt(3)];
        final eng = h.engine(hook: (s) async {
          if (s == stage) throw Boom();
        });
        try {
          await h.run(d: directive(generation: gen), eng: eng);
        } on Boom {
          // commit 직후 중단
        }
        await h.reopen();
      case 'lateWrite':
        final run = await h.campaign.loadRun(runKey(generation: gen));
        if (run != null && run.attemptSeq > 1) {
          await h.campaign.acquireLease(run.key, 'late', const Duration(hours: 1), now: h.now);
          expect(
              await h.campaign.writeCheckpoint(run.key, {'late': 1},
                  owner: 'late', now: h.now, expectedAttemptSeq: run.attemptSeq - 1),
              isFalse,
              reason: 'A6 $trace');
          await h.campaign.releaseLease(run.key, 'late', now: h.now);
        }
      case 'epochChange':
        epoch++;
        await h.store.setContext(ctx);
      case 'noDirective':
        final photo = await Witness.take(h);
        await h.run(useDirective: false);
        expect((await Witness.take(h)).journal.length, photo.journal.length,
            reason: 'directive 없음은 쓰기 0 $trace');
      case 'journalDeleted':
        final id = 's${nextSrc++}';
        srcIds.add(id);
        final top = (await h.rows('SELECT MAX(source_revision) m FROM source_journal')).first['m'] as int? ?? 0;
        await h.journal(id, top + 1, grant: 'g0', blocked: 'deleted_by_user');
      case 'rawDelete':
        h.raws.remove(srcIds[rnd.nextInt(srcIds.length)]);
      case 'concurrentRun':
        await Future.wait([
          h.run(d: directive(generation: gen)),
          h.run(d: directive(generation: gen)),
        ]);
      case 'leaseSteal':
        await h.store.db.insert(
            'leases',
            {'name': 'consent-catchup', 'owner': 'other', 'until': '2999-01-01T00:00:00.000Z'},
            conflictAlgorithm: ConflictAlgorithm.replace);
        final photo = await Witness.take(h);
        final r = await h.run(d: directive(generation: gen));
        // lease 이전에 끝나는 게이트(G6 재발견 등)는 lease 없이 진행하는 설계다
        if (r.trace.contains('G15')) expect(r.reason, 'lease', reason: '$trace');
        expect((await Witness.take(h)).journal.length, photo.journal.length);
        await h.store.db.delete('leases', where: "name='consent-catchup'");
      case 'accountSwitch':
        final photo = await Witness.take(h);
        h.sessionOwner = 'owner-2';
        final r = await h.run(d: directive(generation: gen));
        h.sessionOwner = owner;
        expect(r.outcome, CatchupOutcome.wait, reason: '$trace');
        expect(photo.violations(await Witness.take(h)), isEmpty);
        expect((await Witness.take(h)).journal.length, photo.journal.length,
            reason: '다른 계정에서는 쓰기 0 $trace');
      case 'protocolFlip':
        final p = [CatchupProtocol.v2, CatchupProtocol.undetermined][rnd.nextInt(2)];
        final photo = await Witness.take(h);
        await h.run(protocol: p, d: directive(generation: gen));
        expect(photo.violations(await Witness.take(h)), isEmpty);
        expect((await Witness.take(h)).journal.length, photo.journal.length,
            reason: 'v2/undetermined 는 쓰기 0');
    }
    final after = await Witness.take(h);
    final v = before.violations(after);
    expect(v, isEmpty, reason: 'seed=$seed trace=$trace');
    // K1: v2 산출물 0 / legacy Job 바이트 불변
    expect(await h.count('outbox'), 0, reason: 'K1 $trace');
    expect(await h.count('report_latest'), 0, reason: 'K1 $trace');
    for (final e in jobBytes.entries) {
      expect(await h.store.meta(e.key), e.value, reason: 'Job bytes $trace');
    }
    // A1: open attempt 정확히 1개 (superseded 제외)
    for (final r in await h.rows("SELECT run_key, state, attempt_seq FROM campaign_runs")) {
      final open = await h.rows(
          "SELECT attempt_seq FROM campaign_attempts WHERE run_key=? AND state='open'",
          [r['run_key']]);
      if (r['state'] == 'superseded') {
        expect(open, isEmpty, reason: 'seed=$seed $trace');
      } else {
        expect(open.length, 1, reason: 'A1 seed=$seed $trace');
        expect(open.single['attempt_seq'], r['attempt_seq'], reason: 'A1 $trace');
      }
    }
    // K7: 완료 run은 다시 열리지 않고 attempt도 늘지 않는다
    for (final key in completeBefore) {
      final r = await h.rows('SELECT state FROM campaign_runs WHERE run_key=?', [key]);
      expect(r.single['state'], 'complete', reason: 'K7 $trace');
      final c = (await h.rows('SELECT COUNT(*) c FROM campaign_attempts WHERE run_key=?', [key])).single['c'];
      expect(c, attemptsBefore[key], reason: 'K7 attempts $trace');
    }
    // K15: 새 journal 행 revision > 그 시점 floor, > 그 source 의 이전 최댓값
    for (final id in after.journal.keys.where((k) => !before.journal.containsKey(k))) {
      final row = (await h.rows('SELECT source_report_id s, source_revision r, capture_trigger t FROM source_journal WHERE event_id=?', [id])).single;
      if (row['t'] != 'consent_catchup') continue;
      final src = row['s'] as String;
      expect(row['r'] as int, greaterThan(floorsBefore[src] ?? 0), reason: 'K15 $trace');
      expect(row['r'] as int, greaterThan(maxBefore[src] ?? 0), reason: 'K15 $trace');
    }
  }
}

const opsExt = [
  'run', 'run', 'runSmall', 'reopen', 'journalAdd', 'rawReady', 'rawReplace',
  'floorAdvance', 'takeover', 'clockAdvance', 'certify', 'generationUp',
  'freezeCommit', 'crash', 'lateWrite', 'protocolFlip', 'epochChange',
  'noDirective', 'journalDeleted', 'rawDelete', 'concurrentRun', 'leaseSteal',
  'accountSwitch',
];

const ops = [
  'run', 'run', 'run', 'runSmall', 'reopen', 'journalAdd', 'rawReady', 'rawReplace',
  'floorAdvance', 'takeover', 'clockAdvance', 'certify', 'generationUp', 'freezeCommit',
  'crash', 'lateWrite', 'protocolFlip',
];

Future<void> runSeq(int seed,
    {List<String>? fixed, List<String> alphabet = ops, int length = 12}) async {
  final h = await Harness.create();
  try {
    final rnd = Random(seed);
    final sim = Sim(h, seed);
    await sim.setup();
    final list = fixed ?? [for (var i = 0; i < length; i++) alphabet[rnd.nextInt(alphabet.length)]];
    for (final op in list) {
      await sim.apply(op, rnd);
    }
    // 수렴: 변화를 멈추고 run 을 반복하면 고정점에 도달한다 (영구 정지/무한 변화 없음)
    String? last;
    var stable = false;
    for (var i = 0; i < 16; i++) {
      h.now = h.now.add(const Duration(minutes: 11));
      await sim.apply('run', rnd);
      final fp = jsonEncode([
        (await Witness.take(h)).journal.length,
        await h.rows('SELECT run_key, state, attempt_seq FROM campaign_runs ORDER BY run_key'),
        (await Witness.take(h)).passes.values.map((p) => '${p['ver']}${p['phase']}').toList(),
        await h.store.meta('next_revision'),
      ]);
      // 동결·commit 을 흉내내 다음 판 요구가 있으면 계속 진행하게 한다
      await sim.apply('freezeCommit', rnd);
      if (fp == last) {
        stable = true;
        break;
      }
      last = fp;
    }
    expect(stable, isTrue, reason: 'seed=$seed trace=${sim.trace} 수렴하지 않음');
    // 수렴 뒤 rebind 가능한 모든 source 는 현재 binding 행을 가진다
    final cur = 'g${sim.grantNo}';
    final rebindable = await h.rows(
        "SELECT DISTINCT source_report_id id FROM source_journal WHERE contributor_fingerprint='fp1' "
        "AND eligible=1 AND personal_save_state='saved' AND (blocked_reason IS NULL)");
    final run = await h.campaign.loadRun(runKey(generation: sim.gen));
    final complete = run?.state == 'complete';
    final passPhase = (await h.passOf(grant: cur))?['phase'];
    if (!complete && passPhase == 'handed') {
      for (final r in rebindable) {
        final mine = await h.rows(
            "SELECT 1 FROM source_journal WHERE source_report_id=? AND consent_grant_id=?",
            [r['id'], cur]);
        expect(mine, isNotEmpty, reason: 'seed=$seed trace=${sim.trace} ${r['id']} 미이관');
      }
    }
  } finally {
    await h.dispose();
  }
}

void main() {
  const base = 0x4d324341;

  test('curated 수열', () async {
    final curated = <List<String>>[
      ['run', 'reopen', 'run'],
      ['run', 'takeover', 'run', 'reopen', 'run'],
      ['run', 'freezeCommit', 'rawReplace', 'run', 'clockAdvance', 'run'],
      ['run', 'freezeCommit', 'floorAdvance', 'run'],
      ['run', 'freezeCommit', 'certify', 'takeover', 'run'],
      ['run', 'generationUp', 'run', 'lateWrite'],
      ['crash', 'run', 'crash', 'run', 'reopen', 'run'],
      ['protocolFlip', 'run', 'protocolFlip', 'run'],
      ['journalAdd', 'rawReady', 'run', 'journalAdd', 'run'],
      ['run', 'freezeCommit', 'takeover', 'run', 'lateWrite', 'run'],
      ['runSmall', 'runSmall', 'reopen', 'runSmall', 'run'],
      ['run', 'freezeCommit', 'rawReplace', 'run', 'rawReplace', 'run', 'clockAdvance', 'run'],
    ];
    for (var i = 0; i < curated.length; i++) {
      await runSeq(base + 1000 + i, fixed: curated[i]);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('seeded 수열 (seed 0x4d324341)', () async {
    for (var i = 0; i < 30; i++) {
      await runSeq(base + i);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  group('대조군: oracle 은 위반을 실제로 잡는다', () {
    late Harness h;
    setUp(() async {
      h = await Harness.create();
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(commit: true);
      h.putRaw('r-1', '{"result": {"x": 1}}');
      await h.run(); // roll -> 닫힌 attempt 1 존재
    });
    tearDown(() async => h.dispose());

    test('journal 한 바이트 변조', () async {
      final before = await Witness.take(h);
      await h.store.db.update('source_journal', {'payload_sha256': 'f' * 64},
          where: "event_id=(SELECT event_id FROM source_journal LIMIT 1)");
      expect(before.violations(await Witness.take(h)), isNotEmpty);
    });

    test('닫힌 attempt의 archived 변경', () async {
      final before = await Witness.take(h);
      await h.store.db.update('campaign_attempts', {'archived_checkpoint_json': '{}'},
          where: "state='closed'");
      expect(before.violations(await Witness.take(h)), isNotEmpty);
    });

    test('attempt 재개방 / 삭제', () async {
      final before = await Witness.take(h);
      await h.store.db.update('campaign_attempts', {'state': 'open'}, where: "state='closed'");
      expect(before.violations(await Witness.take(h)), isNotEmpty);
    });

    test('동결 색인 삭제', () async {
      final before = await Witness.take(h);
      await h.store.db.delete('campaign_attempt_source');
      expect(before.violations(await Witness.take(h)), isNotEmpty);
    });

    test('Pass 후퇴와 ccm 표식 삭제', () async {
      final before = await Witness.take(h);
      final b = CatchupBinding(
          ownerId: owner, fingerprint: 'fp1', dataset: dataset, local: 'local-1',
          connection: 'c1', epoch: 7, grant: 'g1');
      final key = 'ccpass:${b.base}#1';
      final p = (jsonDecode((await h.store.meta(key))!) as Map).cast<String, Object?>();
      await h.store.setMeta(key, jsonEncode({...p, 'phase': 'rebinding'}));
      expect(before.violations(await Witness.take(h)), isNotEmpty);
      await h.store.db.delete('meta', where: "key LIKE 'ccm:%'");
      expect((await Witness.take(h)).violations(await Witness.take(h)), isEmpty);
      expect(before.violations(await Witness.take(h)), isNotEmpty);
    });

    test('정상 rollover/roll은 통과한다', () async {
      final before = await Witness.take(h);
      await h.store.setContext(ctxOf(grant: 'g2'));
      await h.schedule(ctx: ctxOf(grant: 'g2'));
      await h.run();
      expect(before.violations(await Witness.take(h)), isEmpty);
    });
  });
}
