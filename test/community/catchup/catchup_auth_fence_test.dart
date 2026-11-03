// 공통 인증 세대 계약(auth-fence-astra.md §6)의 M2 소비 시험: A01·A03·A04·A05·A07~A11·A23·A26.
// 외부 세션은 tx 밖에서 captureTicket으로 한 번 읽고, tx 안은 SQL만으로 ticket을 검증한다.
import 'dart:async';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:safetyreport/community/auth/product_auth_fence.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/catchup/catchup_v3.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import 'catchup_harness.dart';
import 'test_auth_fence.dart';

Future<int> journalG1(Harness h) async => (await h.rows(
  "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
)).length;

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async => h.dispose());

  /// capture 직후 (= tx 밖 snapshot 뒤) 전환이 일어나는 엔진.
  CatchupEngine afterCapture(
    Future<void> Function() hook, {
    CatchupTuning tuning = const CatchupTuning(),
  }) {
    final f = HookFence(h.fence, afterCapture: hook);
    return h.engine(fenceOverride: f, tuning: tuning);
  }

  test('A01 ticket g → T_begin commit → 업무 tx: 변경 0, pending 보존', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    final eng = afterCapture(
      () => h.authState.beginTransition(
        opId: 'op1',
        kind: 'logout',
        descriptor: 'x',
      ),
    ); // T_begin만 (finish 없음)
    final r = await h.run(eng: eng);
    expect(r.outcome, CatchupOutcome.wait);
    expect(r.reason, 'stale_auth');
    expect(await journalG1(h), 0);
    expect(await h.passOf(), isNull);
    final snap = (await h.authState.readSnapshot(h.store.db))!;
    expect(snap.phase, AuthPhase.transitioning);
    expect(snap.pendingOpId, 'op1');
  });

  test(
    'A03 tx 밖 snapshot 뒤 전환 완료: 같은 owner여도 옛 generation 거절, 새 ticket은 정상',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final eng = afterCapture(
        () => h.switchAuth(owner),
      ); // 같은 owner 재로그인 = 새 세대
      final r = await h.run(eng: eng);
      expect(r.reason, 'stale_auth');
      expect(await journalG1(h), 0);
      final ok = await h.run(); // 새 ticket
      expect(ok.trace, contains('X1'));
      expect(await journalG1(h), 1);
    },
  );

  test(
    'A04 A→B→A: owner 문자열이 같아도 첫 A ticket 재사용 0 (login instance·세대 비재사용)',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final eng = afterCapture(() async {
        await h.switchAuth('owner-b');
        await h.switchAuth(owner); // 다시 A
      });
      final r = await h.run(eng: eng);
      expect(r.reason, 'stale_auth');
      expect(await journalG1(h), 0);
      final snap = (await h.authState.readSnapshot(h.store.db))!;
      expect(
        snap.generation,
        3,
        reason: 'g1 → B(2) → A(3): 세대는 T_begin마다 +1, 감소·재사용 0',
      );
    },
  );

  test('A05 외부 세션 read 보류 동안 업무 DB tx 시작 0, 독립 DB 작업은 정상 완료', () async {
    await h.schedule();
    final entered = Completer<void>();
    final release = Completer<void>();
    final slow = _SlowReader(h, entered, release);
    final eng = CatchupEngine(
      store: h.store,
      fence: h.fence,
      sessionReader: slow,
      clock: () => h.now,
      loadRaw: h.loadRaw,
    );
    final run = h.run(eng: eng);
    await entered.future;
    var completed = false;
    final other = h.store
        .meta('local_dataset_id')
        .then((_) => completed = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(completed, isTrue, reason: 'K8: 외부 읽기는 SQLite tx 밖');
    expect(await h.count('campaign_runs'), 0, reason: '보류 동안 업무 tx 시작 0');
    release.complete();
    await run;
    await other;
    expect(slow.reads, 1, reason: '한 run에서 외부 세션은 한 번만 읽는다');
  });

  test(
    'A07 같은 stable non-null ticket으로 G5·G6·G14 정상 정착 (null expected 전달 0)',
    () async {
      // G5
      await h.store.setMeta(
        ConsentCatchup.jobKey(ctxOf(grant: 'g1')),
        '{"phase":"pending","scheduled_at":"2026-11-01T00:00:00.000Z"}',
      );
      await h.store.setMeta(
        ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
        '{"phase":"pending","scheduled_at":"2026-11-02T00:00:00.000Z"}',
      );
      expect((await h.run()).outcome, CatchupOutcome.superseded);
      // G6 / G14
      final h2 = await Harness.create();
      await h2.schedule();
      await h2.run();
      await h2.campaign.acquireLease(
        runKey(),
        'c',
        const Duration(hours: 1),
        now: h2.now,
      );
      await h2.campaign.markCompleteCertified(
        runKey(),
        certificateId: 'c',
        certificateVerified: true,
        owner: 'c',
        now: h2.now,
      );
      expect((await h2.run(useDirective: false)).outcome, CatchupOutcome.done);
      await h2.dispose();
      final h3 = await Harness.create();
      await h3.schedule();
      await h3.run();
      await h3.campaign.acquireLease(
        runKey(),
        'c',
        const Duration(hours: 1),
        now: h3.now,
      );
      await h3.campaign.markCompleteCertified(
        runKey(),
        certificateId: 'c',
        certificateVerified: true,
        owner: 'c',
        now: h3.now,
      );
      // 진짜 G14: Pass가 handed가 아니어야 G6이 먼저 반환하지 않는다 (rebound로 되돌림).
      final rows = await h3.store.db.rawQuery(
        "SELECT key, value FROM meta WHERE key LIKE 'ccpass:%'",
      );
      expect(rows, isNotEmpty);
      for (final r in rows) {
        final v = r['value'] as String;
        expect(v, contains('"phase":"handed"'));
        await h3.store.db.update(
          'meta',
          {'value': v.replaceFirst('"phase":"handed"', '"phase":"rebound"')},
          where: 'key=?',
          whereArgs: [r['key']],
        );
      }
      final g14 = await h3.run();
      expect(g14.outcome, CatchupOutcome.done, reason: 'G14 경로(directive 있음)');
      expect(g14.reason, 'campaign_already_complete');
      expect(g14.trace.last, 'G14');
      expect(g14.trace, isNot(contains('G6:certified')));
      await h3.dispose();
    },
  );

  test('A08 G5·_markPassDone의 tx 직전 전환: overlay/Pass 부분 변경 0', () async {
    // G5
    await h.store.setMeta(
      ConsentCatchup.jobKey(ctxOf(grant: 'g1')),
      '{"phase":"pending","scheduled_at":"2026-11-01T00:00:00.000Z"}',
    );
    await h.store.setMeta(
      ConsentCatchup.jobKey(ctxOf(grant: 'g2')),
      '{"phase":"pending","scheduled_at":"2026-11-02T00:00:00.000Z"}',
    );
    var r = await h.run(eng: afterCapture(() => h.switchAuth('owner-2')));
    expect(r.reason, 'stale_auth');
    expect(
      await h.store.meta(
        CatchupEngine.overlayKey(ConsentCatchup.jobKey(ctxOf(grant: 'g1'))),
      ),
      isNull,
    );
    // G6
    final h2 = await Harness.create();
    await h2.schedule();
    await h2.run();
    await h2.campaign.acquireLease(
      runKey(),
      'c',
      const Duration(hours: 1),
      now: h2.now,
    );
    await h2.campaign.markCompleteCertified(
      runKey(),
      certificateId: 'c',
      certificateVerified: true,
      owner: 'c',
      now: h2.now,
    );
    final eng = h2.engine(
      fenceOverride: HookFence(
        h2.fence,
        afterCapture: () => h2.switchAuth('owner-2'),
      ),
    );
    r = await h2.run(eng: eng, useDirective: false);
    expect(r.outcome, isNot(CatchupOutcome.done));
    expect((await h2.passOf())!['phase'], 'handed');
    await h2.dispose();
  });

  group('A09 X1~X5: snapshot 뒤/각 batch 사이/commit 직전 전환', () {
    test('X1: capture 직후 전환 → Pass 생성 0', () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await h.run(eng: afterCapture(() => h.switchAuth('owner-2')));
      expect(await h.passOf(), isNull);
      expect(await journalG1(h), 0);
    });

    for (final stage in ['X2', 'X3', 'X5']) {
      test('$stage 직후 전환: 앞서 commit한 합법 batch만 보존, 뒤 변경 0', () async {
        await h.schedule();
        for (var i = 0; i < 4; i++) {
          await h.journal('r-$i', i + 1, grant: 'g0');
        }
        await h.floor('r-0', 40);
        var switched = false;
        final eng = h.engine(
          tuning: const CatchupTuning(batchSize: 1, maxBatches: 10),
          hook: (s) async {
            if (s == stage && !switched) {
              switched = true;
              await h.switchAuth('owner-2');
            }
          },
        );
        final before = await Witness.take(h);
        await h.run(eng: eng);
        final after = await Witness.take(h);
        expect(before.violations(after), isEmpty);
        if (stage == 'X2') {
          expect(await journalG1(h), 1, reason: '첫 batch만');
        }
        if (stage == 'X3') {
          expect(
            (await h.passOf())!['phase'],
            'handed',
            reason: 'X3 commit까지는 합법',
          );
        }
        final more = await h
            .run(); // 옛 owner ticket으로는 더 진행 불가(새 owner는 scope 불일치)
        expect(more.outcome, isNot(CatchupOutcome.progressed));
      });
    }
  });

  test(
    'AP12 X4 committed demand snapshot then T_begin before its writer: attempt/Pass/journal changes zero',
    () async {
      await h.schedule();
      await h.journal('r-1', 1);
      h.putRaw('r-1');
      await h.run();
      await h.freezeBoard(commit: true);
      h.putRaw('r-1', '{"result":{"clean":false}}');
      final beforePass = await h.passOf();
      final beforeRows = await h.rows(
        'SELECT * FROM source_journal ORDER BY event_id',
      );
      var hit = false;
      final port = HookFence(
        h.fence,
        beforeWrite: (n) async {
          // init and lease are writers 1/2; the already-handed frozen run needs X4 next.
          if (n == 3) {
            hit = true;
            await h.authState.beginTransition(
              opId: 'before-x4',
              kind: 'fixture',
              descriptor: 'fixture',
            );
          }
        },
      );
      final result = await h.run(eng: h.engine(fenceOverride: port));
      expect(hit, isTrue);
      expect(result.trace, contains('X4'));
      expect(result.outcome, CatchupOutcome.wait);
      expect(result.reason, 'stale_auth');
      expect(
        (await h.authState.readSnapshot(h.store.db))!.phase,
        AuthPhase.transitioning,
      );
      expect((await h.campaign.loadRun(runKey()))!.attemptSeq, 1);
      expect(await h.passOf(), beforePass);
      expect(
        await h.rows('SELECT * FROM source_journal ORDER BY event_id'),
        beforeRows,
      );
      expect(
        await h.rows("SELECT 1 FROM leases WHERE name='consent-catchup'"),
        isNotEmpty,
        reason: 'original-ticket cleanup cannot DELETE after committed T_begin',
      );
    },
  );

  test(
    'A10 provider 없음/null·빈 값/행 누락/잘못된 형식/transitioning: 신규 쓰기 0, 기본 허용 0',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final base = await h.immutableProjection();
      // provider 없음 (제품 기본값)
      var eng = CatchupEngine(
        store: h.store,
        fence: const UnavailableAuthFence(),
        sessionReader: const UnavailableAuthSessionReader(),
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      expect((await h.run(eng: eng)).reason, 'auth_fence_unavailable');
      // reader null / 빈 owner
      h.sessionOwner = null;
      expect((await h.run()).reason, 'owner_unknown');
      h.sessionOwner = '';
      expect((await h.run()).reason, 'owner_unknown');
      h.sessionOwner = owner;
      // 행 누락 / 잘못된 형식 / 빈 owner
      await h.store.db.execute(
        'ALTER TABLE auth_authority RENAME TO auth_authority_x',
      );
      expect((await h.run()).reason, 'auth_fence_unavailable');
      await h.store.db.execute(
        'ALTER TABLE auth_authority_x RENAME TO auth_authority',
      );
      await h.store.db.update('auth_authority', {'format_version': 2});
      expect((await h.run()).reason, 'auth_fence_unavailable');
      await h.store.db.update('auth_authority', {
        'format_version': 1,
        'owner_id': '',
      });
      expect((await h.run()).reason, 'auth_fence_unavailable');
      await h.store.db.update('auth_authority', {'owner_id': owner});
      // transitioning
      await h.authState.beginTransition(opId: 'o', kind: 'k', descriptor: 'd');
      // Core reports all non-stable/missing authority as unavailable; effects remain zero.
      expect((await h.run()).reason, 'auth_fence_unavailable');
      expect(await h.immutableProjection(), base, reason: '신규 업무 쓰기 0');
      expect(await h.passOf(), isNull);
    },
  );

  test('A11 close/reopen: generation 보존, 세션 tag가 일치하는 새 ticket만', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.switchAuth(owner);
    final g = (await h.authState.readSnapshot(h.store.db))!.generation;
    await h.reopen();
    expect((await h.authState.readSnapshot(h.store.db))!.generation, g);
    h.loginInstance = 'li-stale'; // 세션 tag 불일치
    expect((await h.run()).reason, 'auth_session_mismatch');
    h.loginInstance = (await h.authState.readSnapshot(
      h.store.db,
    ))!.loginInstance!;
    expect((await h.run()).trace, contains('X1'));
  });

  test(
    'A23 외부 provider는 tx 안에서 호출되지 않는다 (reader가 DB를 읽어도 교착 없음, 읽기 1회)',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final reader = _DbTouchingReader(h);
      final eng = CatchupEngine(
        store: h.store,
        fence: h.fence,
        sessionReader: reader,
        clock: () => h.now,
        loadRaw: h.loadRaw,
      );
      final r = await h.run(eng: eng).timeout(const Duration(seconds: 20));
      expect(r.trace, contains('X3'));
      expect(reader.reads, 1, reason: '한 run에서 단 한 번, tx 밖');
    },
  );

  test('A26 generation 상한·DB 오류: typed 대기, 감소·wrap·기본 허용 0', () async {
    await h.schedule();
    final capped = FixtureAuthState(h.store, maxGeneration: 1);
    await expectLater(
      capped.beginTransition(opId: 'o', kind: 'k', descriptor: 'd'),
      throwsA(
        isA<AuthUnavailable>().having(
          (e) => e.reason,
          'reason',
          'capacity_wait',
        ),
      ),
    );
    expect((await h.authState.readSnapshot(h.store.db))!.generation, 1);
    await h.store.db.execute(
      "UPDATE auth_authority SET auth_generation='x'",
    ); // 잘못된 타입
    expect(
      await h.authState.readSnapshot(h.store.db),
      isNull,
      reason: '비정상 행은 읽히지 않는다',
    );
    expect((await h.run()).reason, 'auth_fence_unavailable');
  });

  Future<void> auditLeases() async {
    await h.store.db.execute('CREATE TABLE IF NOT EXISTS lease_audit(op TEXT)');
    for (final op in ['INSERT', 'UPDATE', 'DELETE']) {
      await h.store.db.execute(
        "CREATE TRIGGER IF NOT EXISTS la_$op AFTER $op ON leases BEGIN "
        "INSERT INTO lease_audit(op) VALUES('$op'); END",
      );
    }
  }

  Future<List<String>> leaseOps() async => [
    for (final r in await h.rows('SELECT op FROM lease_audit'))
      r['op'] as String,
  ];

  test(
    'A27 R4-P2-A lease 획득 직전 폐쇄: lease 쓰기(INSERT·DELETE) 0, stale_auth',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      await auditLeases();
      // Init pre/helper/post are checks 1/2/3; check 4 is the actual G15 lease writer precheck.
      // The injected pending row and business mutation must roll back together.
      final injections = <int>[];
      final f = HookFence(
        h.fence,
        onCheck: (n, tx) async {
          if (n == 4) {
            injections.add(n);
            await tx.update('auth_authority', {
              'auth_generation': 2,
              'phase': AuthPhase.transitioning,
              'pending_op_id': 'opx',
              'transition_kind': 'fixture',
              'target_descriptor': 'fixture',
            }, where: 'id=1');
          }
        },
      );
      final r = await h.run(eng: h.engine(fenceOverride: f));
      expect(r.outcome, CatchupOutcome.wait);
      expect(r.reason, 'stale_auth');
      expect(r.trace, contains('G15'));
      expect(injections, [4]);
      expect(r.trace.last, 'G15', reason: 'injection must reach the lease precheck, before X1');
      // Actual returned engine stage, not just a label inferred from n.
      debugPrint('A27 injected check=${injections.single}; actual last stage=${r.trace.last}; lease operations=${await leaseOps()}');
      expect(r.trace, isNot(contains('X1')));
      expect(await leaseOps(), isEmpty, reason: '권한 닫힘 뒤 lease 쓰기·정리 0');
      expect(
        await h.rows("SELECT 1 FROM leases WHERE name='consent-catchup'"),
        isEmpty,
      );
    },
  );

  test(
    'A28 R4-P2-A 합법 배치 뒤 폐쇄: finally의 raw release 0 (lease는 만료에 맡김)',
    () async {
      await h.schedule();
      for (var i = 0; i < 3; i++) {
        await h.journal('r-$i', i + 1, grant: 'g0');
      }
      await auditLeases();
      var hit = false;
      final eng = h.engine(
        tuning: const CatchupTuning(batchSize: 1),
        hook: (stage) async {
          if (stage == 'X2' && !hit) {
            hit = true;
            await h.authState.beginTransition(
              opId: 'opy',
              kind: 'logout',
              descriptor: 'x',
            );
          }
        },
      );
      final r = await h.run(eng: eng);
      expect(hit, isTrue);
      expect(r.reason, 'stale_auth');
      final ops = await leaseOps();
      expect(ops, isNot(contains('DELETE')), reason: '전환 뒤 raw release 금지');
      expect(
        await h.rows("SELECT 1 FROM leases WHERE name='consent-catchup'"),
        isNotEmpty,
      );
    },
  );

  test('A29 R4-P2-B capture 중 local이 바뀌면 옛 binding으로 stage를 만지지 않는다', () async {
    await h.schedule();
    await h.run(); // local-1: Pass 생성·handed
    await h.campaign.acquireLease(
      runKey(),
      'c',
      const Duration(hours: 1),
      now: h.now,
    );
    await h.campaign.markCompleteCertified(
      runKey(),
      certificateId: 'c',
      certificateVerified: true,
      owner: 'c',
      now: h.now,
    );
    // 공급자가 요청 scope를 무시하고 capture 완료 시점의 현재 scope로 ticket을 내는 경우(검수 오라클)
    final lax = _CurrentScopeFence(h.fence, h, () async {
      await h.store.setMeta('local_dataset_id', 'local-2');
    });
    final r = await h.run(
      eng: h.engine(fenceOverride: lax),
      useDirective: false,
    );
    expect(r.outcome, CatchupOutcome.wait);
    expect(r.reason, 'stale_auth');
    final pass = await h.rows(
      "SELECT value FROM meta WHERE key LIKE 'ccpass:%'",
    );
    for (final p in pass) {
      expect(
        p['value'],
        contains('"phase":"handed"'),
        reason: 'local-1 Pass는 done이 되지 않는다',
      );
    }
  });

  test(
    'A30 R5-P2-A 엔진이 검증하는 모든 ticket은 G4 원 ticket 그대로 (변형·빈 scope 0)',
    () async {
      await h.schedule();
      await h.journal('r-1', 1, grant: 'g0');
      final seen = <AuthTicket>[];
      AuthTicket? captured;
      final f = _RecordingFence(
        h.fence,
        onCapture: (t) => captured = t,
        onCheck: seen.add,
      );
      final r = await h.run(eng: h.engine(fenceOverride: f));
      expect(r.outcome, isNot(CatchupOutcome.wait));
      expect(seen.length, greaterThan(3), reason: 'init·lease 획득·배치·해제가 모두 검증');
      for (final t in seen) {
        expect(identical(t, captured), isTrue, reason: '새 ticket을 만들지 않는다');
      }
      expect(captured!.scope.keys.toSet(), {
        'fingerprint',
        'dataset',
        'local',
        'connection',
        'epoch',
        'grant',
      });
      expect(
        await h.rows("SELECT 1 FROM leases WHERE name='consent-catchup'"),
        isEmpty,
        reason: '정상 권한이면 해제가 즉시 이뤄진다',
      );
    },
  );

  test('A31 R5-P3-A lease 정리 저장 오류는 삼키지 않고 wait(storage)', () async {
    await h.schedule();
    await h.journal('r-1', 1, grant: 'g0');
    await h.store.db.execute(
      "CREATE TRIGGER lease_del_fail BEFORE DELETE ON leases BEGIN "
      "SELECT RAISE(ABORT,'injected_cleanup_storage'); END",
    );
    final r = await h.run();
    expect(r.outcome, CatchupOutcome.wait);
    expect(r.reason, 'storage');
    expect(
      h.sqlFaults.join(' '),
      contains('injected_cleanup_storage'),
    ); // exact SQL fault observed before core normalization
  });
}

class _SlowReader implements AuthSessionReader {
  _SlowReader(this.h, this.entered, this.release);
  final Harness h;
  final Completer<void> entered, release;
  int reads = 0;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    reads++;
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return AuthSessionIdentity(
      owner: h.sessionOwner!,
      loginInstance: h.loginInstance,
    );
  }
}

class _DbTouchingReader implements AuthSessionReader {
  _DbTouchingReader(this.h);
  final Harness h;
  int reads = 0;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    reads++;
    await h.store.meta('local_dataset_id'); // tx 안이었다면 exclusive tx와 교착
    return AuthSessionIdentity(
      owner: h.sessionOwner!,
      loginInstance: h.loginInstance,
    );
  }
}

/// 시험 전용: capture 중 [change]를 실행한 뒤 **현재 scope**로 ticket을 발급(요청 scope 무시).
class _CurrentScopeFence implements AuthFencePort {
  _CurrentScopeFence(this.inner, this.h, this.change);
  final ProductAuthFence inner;
  final Harness h;
  final Future<void> Function() change;
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final t = await inner.captureTicket(
      reader,
      execution: execution,
      scope: scope,
    );
    await change();
    final cur = (await h.authState.currentScope(h.store.db))!;
    return TestAuthTicket(
      dbUuid: t.dbUuid,
      authGeneration: t.authGeneration,
      ownerId: t.ownerId,
      loginInstance: t.loginInstance,
      scope: cur,
    );
  }

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    AuthWriteContext wc,
  ) => inner.checkInTx(tx, ticket, wc);

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) =>
      inner.withAuthWrite(ticket: ticket, execution: execution, action: action);
}

/// 시험 전용: 엔진이 fence에 넘기는 ticket을 기록한다 (동일 객체 검사).
class _RecordingFence implements AuthFencePort {
  _RecordingFence(this.inner, {required this.onCapture, required this.onCheck});
  final AuthFencePort inner;
  final void Function(AuthTicket) onCapture;
  final void Function(AuthTicket) onCheck;
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final t = await inner.captureTicket(
      reader,
      execution: execution,
      scope: scope,
    );
    onCapture(t);
    return t;
  }

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    AuthWriteContext wc,
  ) {
    onCheck(ticket);
    return inner.checkInTx(tx, ticket, wc);
  }

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) =>
      inner.withAuthWrite(ticket: ticket, execution: execution, action: action);
}
