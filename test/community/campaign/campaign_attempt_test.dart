// M1c-A: campaign_attempts / attempt_seq CAS / 동결 색인 / namespace 시험.
// 조합 시험 seed: 0x4d314341 (재현: 같은 seed → 같은 수열).
import '../../support/campaign_sql_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/v3/campaign_target.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

CampaignRunKey keyOf({int generation = 1, String local = 'local-1'}) =>
    CampaignRunKey(
      accountId: 'a1',
      datasetKey: 'd' * 64,
      localDatasetId: local,
      generation: generation,
    );

final t0 = DateTime.utc(2026, 11, 2, 12);
const owner = 'owner-a';

Map<String, Object?> itemJson(int n, {int rev = 1}) => CampaignItem(
      sourceReportKey: n.toRadixString(16).padLeft(64, '0'),
      rawSha256: 'a' * 64,
      supplementSha256: 'b' * 64,
      contentRevision: rev,
      state: campaignItemStates.first,
      exclusionReason: null,
    ).toJson();

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late String path;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('campaign_attempt_');
    path = '${dir.path}/c.db';
  });
  tearDown(() async => dir.delete(recursive: true));

  Future<CampaignStore> open() async {
    final store = campaignSqlFixture(await databaseFactoryFfi.openDatabase(path));
    await store.init();
    return store;
  }

  Future<CampaignStore> started({CampaignRunKey? key}) async {
    final store = await open();
    final k = key ?? keyOf();
    await store.observeSignal(k, now: t0, binding: {'connection_id': 'c1'});
    await store.acquireLease(k, owner, const Duration(hours: 1), now: t0);
    return store;
  }

  group('attempt 저장 계약', () {
    test('신규 run은 attempt 1 open 1개, binding 저장', () async {
      final store = await started();
      final a = await store.listAttempts(keyOf());
      expect(a.length, 1);
      expect(a.single.seq, 1);
      expect(a.single.open, isTrue);
      expect(a.single.reason, 'first');
      expect(a.single.binding, {'connection_id': 'c1'});
      expect((await store.loadRun(keyOf()))!.attemptSeq, 1);
    });

    test('기존 DB(attempt 열·표 없음)는 init에서 attempt 1을 보충하고 멱등', () async {
      final db = await databaseFactoryFfi.openDatabase(path);
      await db.execute('''CREATE TABLE campaign_runs(
        run_key TEXT PRIMARY KEY, account_id TEXT NOT NULL, dataset_key TEXT NOT NULL,
        local_dataset_id TEXT NOT NULL, generation INTEGER NOT NULL, state TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
        checkpoint_json TEXT NOT NULL DEFAULT '{}', lease_owner TEXT, lease_until_ms INTEGER,
        next_retry_ms INTEGER, unmet_json TEXT NOT NULL DEFAULT '[]', manifest_version TEXT)''');
      final k = keyOf();
      await db.insert('campaign_runs', {
        'run_key': k.stableId, 'account_id': 'a1', 'dataset_key': 'd' * 64,
        'local_dataset_id': 'local-1', 'generation': 1, 'state': 'active',
        'created_at_ms': 1, 'updated_at_ms': 1,
        'checkpoint_json': jsonEncode({'manifest_version': 'old-v'}),
      });
      final store = campaignSqlFixture(db);
      await store.init();
      await store.init();
      final a = await store.listAttempts(k);
      expect(a.length, 1);
      expect(a.single.open, isTrue);
      expect((await store.loadRun(k))!.checkpoint['manifest_version'], 'old-v');
    });

    test('roll 정상: archived 보존, 새 checkpoint 비어 있음, run/lease 유지', () async {
      final store = await started();
      final k = keyOf();
      expect(
          await store.writeCheckpoint(k, {'manifest_version': 'v1', 'next_page': 2},
              owner: owner, now: t0, expectedAttemptSeq: 1),
          isTrue);
      final out = await store.rollAttempt(k,
          reason: 'rollover', expectedSeq: 1, now: t0, binding: {'connection_id': 'c2'});
      expect(out, CampaignRollOutcome.rolled);
      final attempts = await store.listAttempts(k);
      expect(attempts.map((a) => a.open), [false, true]);
      expect(attempts[0].closedReason, 'rollover');
      expect(attempts[0].archivedCheckpoint, {'manifest_version': 'v1', 'next_page': 2});
      expect(attempts[1].binding, {'connection_id': 'c2'});
      final run = (await store.loadRun(k))!;
      expect(run.attemptSeq, 2);
      expect(run.checkpoint, isEmpty);
      expect(run.leaseOwner, owner);
    });

    test('StaleAttempt/terminal/NotFound/unknown reason은 변경 0', () async {
      final store = await started();
      final k = keyOf();
      expect(await store.rollAttempt(k, reason: 'content_change', expectedSeq: 9, now: t0),
          CampaignRollOutcome.staleAttempt);
      expect(() => store.rollAttempt(k, reason: 'bogus', expectedSeq: 1, now: t0),
          throwsArgumentError);
      expect(await store.rollAttempt(keyOf(generation: 7), reason: 'rollover', expectedSeq: 1, now: t0),
          CampaignRollOutcome.notFound);
      expect(await store.markCompleteCertified(k,
              certificateId: 'c', certificateVerified: true, owner: owner, now: t0),
          isTrue);
      expect(await store.rollAttempt(k, reason: 'rollover', expectedSeq: 1, now: t0),
          CampaignRollOutcome.runTerminal);
      expect((await store.listAttempts(k)).length, 1);
    });

    test('늦은 옛 attempt checkpoint/complete는 CAS 0행', () async {
      final store = await started();
      final k = keyOf();
      await store.rollAttempt(k, reason: 'stale_target', expectedSeq: 1, now: t0);
      expect(await store.writeCheckpoint(k, {'x': 1}, owner: owner, now: t0, expectedAttemptSeq: 1),
          isFalse);
      expect(await store.markCompleteCertified(k,
              certificateId: 'c', certificateVerified: true, owner: owner,
              now: t0, expectedAttemptSeq: 1),
          isFalse);
      expect((await store.loadRun(k))!.checkpoint, isEmpty);
      expect((await store.loadRun(k))!.state, isNot('complete'));
      expect(await store.writeCheckpoint(k, {'x': 1}, owner: owner, now: t0, expectedAttemptSeq: 2),
          isTrue);
    });

    test('동결 tx: items+색인 원자, 재호출은 덮어쓰지 않음, roll 뒤 옛 판 불변', () async {
      final store = await started();
      final k = keyOf();
      await store.transaction((tx) async {
        await store.writeCheckpoint(k, {'manifest_version': 'v1'},
            owner: owner, now: t0, expectedAttemptSeq: 1, executor: tx);
        await store.freezeAttemptBoard(k, 1, pages: [
          [itemJson(1), itemJson(2)],
          [itemJson(3)],
        ], executor: tx);
      });
      final before = await store.db.query('campaign_attempt_source', orderBy: 'source_key');
      expect(before.length, 3);
      await store.transaction((tx) => store.freezeAttemptBoard(k, 1,
          pages: [[itemJson(1, rev: 9)]], executor: tx));
      expect(await store.db.query('campaign_attempt_source', orderBy: 'source_key'), before);
      // 롤백 모델: tx 안에서 예외 → 둘 다 없음
      await expectLater(
          store.transaction((tx) async {
            await store.freezeAttemptBoard(k, 2,
                pages: [[itemJson(5)]], executor: tx);
            throw StateError('crash');
          }),
          throwsStateError);
      expect(await store.loadFrozenPages(k, 2), isEmpty);
      await store.rollAttempt(k, reason: 'content_change', expectedSeq: 1, now: t0);
      expect((await store.loadFrozenPages(k, 1)).expand((e) => e).length, 3);
      expect(await store.db.query('campaign_attempt_source', orderBy: 'source_key'), before);
    });

    test('동결 API: 달라진 집합은 거절(색인=페이지), 동일 재생은 멱등, 닫힌/비현재 attempt는 거절', () async {
      final store = await started();
      final k = keyOf();
      Future<FreezeOutcome> freeze(int seq, List<List<Map<String, Object?>>> pages) =>
          store.transaction((tx) =>
              store.freezeAttemptBoard(k, seq, pages: pages, executor: tx));
      expect(await freeze(1, [[itemJson(1)]]), FreezeOutcome.frozen);
      expect(await freeze(1, [[itemJson(1)]]), FreezeOutcome.replayed);
      expect(await freeze(1, [[itemJson(1), itemJson(2)]]),
          FreezeOutcome.changedRejected);
      expect(await freeze(1, [[itemJson(1)], [itemJson(9)]]),
          FreezeOutcome.changedRejected);
      expect(await freeze(2, [[itemJson(1)]]), FreezeOutcome.notOpenRejected,
          reason: '현재 attempt가 아님');
      var idx = await store.db.query('campaign_attempt_source', orderBy: 'source_key');
      expect(idx.map((e) => e['source_key']),
          (await store.loadFrozenPages(k, 1)).expand((e) => e).map((e) => e['source_report_key']));
      await store.rollAttempt(k, reason: 'rollover', expectedSeq: 1, now: t0);
      final before = await store.db.query('campaign_attempt_items');
      expect(await freeze(1, [[itemJson(1)], [itemJson(9)]]),
          FreezeOutcome.notOpenRejected);
      expect(await store.db.query('campaign_attempt_items'), before);
      // reopen 뒤에도 같다
      await store.db.close();
      final again = await open();
      idx = await again.db.query('campaign_attempt_source');
      expect(idx, hasLength(1));
      expect(await again.db.query('campaign_attempt_items'), before);
    });

    test('setNextRetry도 attempt CAS: 옛 attempt의 늦은 재시도 시각은 거절', () async {
      final store = await started();
      final k = keyOf();
      await store.rollAttempt(k, reason: 'rollover', expectedSeq: 1, now: t0);
      expect(
          await store.setNextRetry(k, t0.add(const Duration(hours: 1)),
              owner: owner, now: t0, expectedAttemptSeq: 1),
          isFalse);
      expect((await store.loadRun(k))!.nextRetryAt, isNull);
      expect(
          await store.setNextRetry(k, t0.add(const Duration(hours: 1)),
              owner: owner, now: t0, expectedAttemptSeq: 2),
          isTrue);
    });

    test('roll tx 중 crash는 옛 attempt/checkpoint를 그대로 둔다', () async {
      final store = await started();
      final k = keyOf();
      await store.writeCheckpoint(k, {'manifest_version': 'v1'}, owner: owner, now: t0);
      await expectLater(
          store.transaction((tx) async {
            await store.rollAttempt(k,
                reason: 'rollover', expectedSeq: 1, now: t0, executor: tx);
            throw StateError('kill');
          }),
          throwsStateError);
      final again = await open();
      expect((await again.listAttempts(k)).map((a) => a.open), [true]);
      expect((await again.loadRun(k))!.checkpoint, {'manifest_version': 'v1'});
      expect((await again.loadRun(k))!.attemptSeq, 1);
    });

    test('세대 교체(supersede)는 옛 attempt를 run_terminal로 닫고 삭제하지 않음', () async {
      final store = await started();
      await store.observeSignal(keyOf(generation: 2), now: t0);
      final old = await store.listAttempts(keyOf());
      expect(old.single.open, isFalse);
      expect(old.single.closedReason, 'run_terminal');
      expect((await store.listAttempts(keyOf(generation: 2))).single.open, isTrue);
    });
  });

  group('namespace · target', () {
    test('attempt 1은 기존 namespace, n>=2는 a<n>, 역변환', () {
      expect(campaignHeadNamespace(3), 'campaign:3:');
      expect(campaignHeadNamespace(3, 1), 'campaign:3:');
      expect(campaignHeadNamespace(3, 2), 'campaign:3:a2:');
      expect(campaignAttemptOfNamespace('campaign:3:'), 1);
      expect(campaignAttemptOfNamespace('campaign:3:a12:'), 12);
      expect(campaignAttemptOfNamespace(''), 1);
    });

    test('target: attempt 1 key/descriptor 호환, attempt 2는 key·namespace가 다름', () {
      Map<String, Object?> slot([int? attempt]) => {
            'account_id': 'a1',
            'dataset_key': 'd',
            'purpose': 'campaign',
            'campaign_generation': 3,
            'attempt_seq': ?attempt,
            'manifest_version': 'mv',
            'run_id': 'r',
            'source_report_id': 's',
            'source_revision': 1,
          };
      final c = {'raw_sha256': 'x', 'supplement_sha256': 'y'};
      final t1 = V3CampaignTarget(slot(), c);
      final t2 = V3CampaignTarget(slot(2), c);
      expect(t1.attemptSeq, 1);
      expect(t1.headNamespace, 'campaign:3:');
      expect(t1.descriptor.containsKey('attempt_seq'), isFalse);
      expect(t2.headNamespace, 'campaign:3:a2:');
      expect(t2.key, isNot(t1.key));
    });
  });

  group('연산 수열 조합 (seed 0x4d314341)', () {
    // 연산: roll(맞는 seq), staleRoll, cp(맞는/옛 seq), freeze, reopen, complete, supersede
    Future<String> witness(CampaignStore s, CampaignRunKey k, int upto) async {
      final closed = (await s.db.query('campaign_attempts',
          where: 'run_key=? AND state=?', whereArgs: [k.stableId, 'closed'],
          orderBy: 'attempt_seq'));
      final items = await s.db.query('campaign_attempt_items', orderBy: 'run_key,attempt_seq,page_idx');
      final src = await s.db.query('campaign_attempt_source', orderBy: 'run_key,attempt_seq,source_key');
      return jsonEncode([closed, items, src]);
    }

    Future<void> invariants(CampaignStore s, CampaignRunKey k, int modelSeq) async {
      final run = (await s.loadRun(k))!;
      final attempts = await s.listAttempts(k);
      final open = attempts.where((a) => a.open).toList();
      if (run.state == 'superseded') {
        expect(open, isEmpty);
      } else {
        expect(open.length, 1, reason: 'A1');
        expect(open.single.seq, run.attemptSeq, reason: 'A1');
      }
      expect(run.attemptSeq, modelSeq, reason: 'A2');
      expect(attempts.map((a) => a.seq), [for (var i = 1; i <= attempts.length; i++) i]);
    }

    Future<void> runSequence(int seed, {List<String>? fixedOps}) async {
      final rnd = Random(seed);
      var store = await started();
      final k = keyOf();
      var seq = 1;
      var terminal = false;
      var frozen = <int>{};
      final log = <String>[];
      final ops = fixedOps ??
          [for (var i = 0; i < 12; i++) ['roll', 'stale', 'cp', 'late', 'freeze', 'reopen', 'complete', 'super'][rnd.nextInt(8)]];
      for (final op in ops) {
        log.add(op);
        final before = await witness(store, k, seq);
        switch (op) {
          case 'roll':
            final r = await store.rollAttempt(k,
                reason: CampaignAttemptReasons.rollReasons[rnd.nextInt(3)],
                expectedSeq: seq, now: t0);
            expect(r, terminal ? CampaignRollOutcome.runTerminal : CampaignRollOutcome.rolled, reason: '$seed $log');
            if (!terminal) seq++;
          case 'stale':
            final r = await store.rollAttempt(k,
                reason: 'rollover', expectedSeq: seq + 1 + rnd.nextInt(3), now: t0);
            expect(r, terminal ? CampaignRollOutcome.runTerminal : CampaignRollOutcome.staleAttempt, reason: '$seed $log');
          case 'cp':
            final ok = await store.writeCheckpoint(k, {'n': rnd.nextInt(9)},
                owner: owner, now: t0, expectedAttemptSeq: seq);
            expect(ok, !terminal, reason: '$seed $log');
          case 'late':
            if (seq > 1) {
              expect(await store.writeCheckpoint(k, {'late': 1},
                      owner: owner, now: t0, expectedAttemptSeq: seq - 1),
                  isFalse, reason: 'A6 $seed $log');
            }
          case 'freeze':
            if (!terminal && !frozen.contains(seq)) {
              await store.transaction((tx) async {
                await store.writeCheckpoint(k, {'manifest_version': 'mv$seq'},
                    owner: owner, now: t0, expectedAttemptSeq: seq, executor: tx);
                await store.freezeAttemptBoard(k, seq,
                    pages: [[itemJson(seq), itemJson(seq + 100)]], executor: tx);
              });
              frozen.add(seq);
            }
          case 'reopen':
            await store.db.close();
            store = await open();
          case 'complete':
            final ok = await store.markCompleteCertified(k,
                certificateId: 'c', certificateVerified: true, owner: owner, now: t0,
                expectedAttemptSeq: seq);
            expect(ok, !terminal, reason: '$seed $log');
            terminal = true;
          case 'super':
            if (!terminal) {
              await store.observeSignal(keyOf(generation: 2), now: t0);
              terminal = true;
            }
        }
        // A3/A4: 이전에 닫힌 attempt·동결 행은 바이트 불변(새로 닫힌 것은 추가만)
        final after = await witness(store, k, seq);
        final b = jsonDecode(before) as List, a = jsonDecode(after) as List;
        for (var i = 0; i < 3; i++) {
          final bl = b[i] as List, al = a[i] as List;
          expect(al.length >= bl.length, isTrue);
          for (var j = 0; j < bl.length; j++) {
            if (i == 0 && (bl[j] as Map)['state'] == 'closed') {
              expect(al[j], bl[j], reason: 'A3 $seed $log');
            } else if (i != 0) {
              expect(al[j], bl[j], reason: 'A3 $seed $log');
            }
          }
        }
        await invariants(store, k, seq);
      }
      await store.db.close();
      File(path).deleteSync();
    }

    test('curated 12수열', () async {
      final curated = <List<String>>[
        ['roll', 'reopen', 'roll'],
        ['freeze', 'roll', 'late', 'reopen'],
        ['cp', 'freeze', 'roll', 'freeze', 'roll', 'reopen', 'late'],
        ['roll', 'stale', 'stale', 'cp'],
        ['freeze', 'complete', 'roll', 'late'],
        ['roll', 'complete', 'roll', 'cp'],
        ['freeze', 'super', 'roll', 'cp'],
        ['roll', 'roll', 'roll', 'late', 'freeze', 'reopen'],
        ['complete', 'complete'],
        ['freeze', 'reopen', 'freeze', 'roll', 'reopen', 'freeze'],
        ['stale', 'roll', 'late', 'late', 'cp'],
        ['super', 'reopen', 'stale'],
      ];
      for (var i = 0; i < curated.length; i++) {
        await runSequence(i, fixedOps: curated[i]);
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('seeded 40수열', () async {
      const base = 0x4d314341;
      for (var i = 0; i < 40; i++) {
        await runSequence(base + i);
      }
      // 명시 Timeout(2분) 근거(reports/m6-ci-timing-risk.md §1, D59): 40수열 × 12연산,
      // 연산마다 reopen·freeze 등 실제 파일 SQLite tx를 쓴다. 기본 30초 한도에 대해
      // 부하 환경 실측 25~30초(집중 실행에서 30초 timeout 실패 1회), 부하 없는 환경 약 9초.
      // 수열 수(40)와 단언은 줄이지 않는다.
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
