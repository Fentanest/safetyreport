// R3-P2-B: reconcile의 **모든** 쓰기 tx는 pre·post fence와 전체 rollback (Astra §4).
// 결정적 주입: "이 tx가 방금 쓴 행이 보이면 UnitFence가 닫힌다" (= pre는 통과, post에서 철회).
import '../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/reconcile_decide.dart';
import 'package:safetyreport/community/campaign/reconcile_finalize.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/campaign/reconcile_resolution.dart';
import 'package:safetyreport/community/v3/client.dart' show V3Failure;
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:sqflite/sqflite.dart';

import 'reconcile_gc_fixture.dart';
import 'reconcile_test_support.dart';

/// pre에서는 열려 있고, 같은 tx 안에서 [sql]에 해당하는 행이 생기면 post에서 닫힌다.
class PostRevokeGuard implements ReconcileUnitGuard {
  PostRevokeGuard(this.table, this.where, [this.args = const []]);
  final String table, where;
  final List<Object?> args;
  int closedChecks = 0;
  @override
  Future<bool> valid(DatabaseExecutor tx) async {
    final rows = await tx.rawQuery(
      'SELECT 1 FROM $table WHERE $where LIMIT 1',
      args,
    );
    if (rows.isNotEmpty) {
      closedChecks++;
      return false;
    }
    return true;
  }
}

PostRevokeGuard recRow(String like) =>
    PostRevokeGuard('campaign_reconcile_rec', 'rec_key LIKE ?', [like]);

void main() {
  late Harness h;
  late CampaignManifestFix fix;
  final items = [item(1), item(2)];

  setUp(() async {
    h = await gcHarness();
    fix = await h.start(items: items);
  });
  tearDown(() => h.dispose());

  Future<int> count(String like) async => (await h.db.query(
    'campaign_reconcile_rec',
    where: 'rec_key LIKE ?',
    whereArgs: [like],
  )).length;

  test('backoff tx: 사후 UnitFence 철회 → 행이 남지 않는다 (reviewer 반례)', () async {
    // backoff 행이 생기면 철회. 대조군은 아래 별도 시험.
    h.transport.handler = (b) async => throw const V3Failure(
      'service_unavailable',
      retryable: true,
      retryAfter: Duration(hours: 1),
      httpStatus: 503,
    );
    final g = recRow('backoff');
    await h.step(guard: g);
    expect(await count('backoff'), 0);
    expect(g.closedChecks, greaterThan(0), reason: '사후 검사가 실제로 닫혔다');
  });

  test('대조군: 철회가 없으면 backoff가 정상 저장된다', () async {
    h.transport.handler = (b) async => throw const V3Failure(
      'service_unavailable',
      retryable: true,
      retryAfter: Duration(hours: 1),
      httpStatus: 503,
    );
    await h.step();
    expect(await count('backoff'), 1);
  });

  test('wait:any(연결 실패) tx: 사후 철회 → 행 없음', () async {
    h.transport.handler = (b) async => throw Exception('net');
    await h.step(guard: recRow('wait:any'));
    expect(await count('wait:any'), 0);
  });

  test('not_participant corrupt 쓰기: 사후 철회 → 행 없음', () async {
    h.transport.handler = (b) async =>
        throw const V3Failure('campaign_not_participant', retryable: false);
    await h.step(guard: recRow('corrupt'));
    expect(await count('corrupt'), 0);
  });

  test('ingest_paused 보류(wait:any) tx: 사후 철회 → 행 없음', () async {
    h.transport.handler = (b) async =>
        throw const V3Failure('ingest_paused', retryable: true);
    await h.step(guard: recRow('wait:any'));
    expect(await count('wait:any'), 0);
  });

  test('K 생성 tx: 사후 철회 → K·trav·req_cur 없음, HTTP 0', () async {
    h.transport.handler = (b) async => h.accountComplete(fix);
    await h.step(guard: recRow('req:%'));
    expect(await count('req:%'), 0);
    expect(await count('cursor'), 0);
    expect(h.transport.calls, 0);
  });

  test('clearScopeStop: 사후 철회 → 정지 상태 그대로', () async {
    final rec = RecStore(h.db);
    await rec.put(
      keyOf().stableId,
      1,
      'scope:account',
      const ScopeState(stopped: true, failCount: 3).toJson(),
      t0,
    );
    // clear가 scope 행을 stopped=false로 바꾸면 철회
    final g = PostRevokeGuard(
      'campaign_reconcile_rec',
      "rec_key='scope:account' AND value_json LIKE '%\"stopped\":false%'",
    );
    final ok = await h.sender().clearScopeStop(
      key: keyOf(),
      expectedAttemptSeq: 1,
      leaseToken: owner,
      scope: ReconcileScope.account,
      guard: g,
    );
    expect(ok, isTrue); // body는 실행됐지만 tx가 rollback되어
    expect(ScopeState.fromJson(await h.rec('scope:account')).stopped, isTrue);
  });

  group('정착 tx의 조기 반환 쓰기(late·corrupt)도 사후 검사', () {
    test('StaleSettle(late 행 + K stale 전이): 사후 철회 → 둘 다 없음', () async {
      h.transport.handler = (b) async {
        await h.store.rollAttempt(
          keyOf(),
          reason: 'rollover',
          expectedSeq: 1,
          now: h.clock,
        );
        return h.accountComplete(fix);
      };
      final g = recRow('late:%');
      final r = await h.step(guard: g);
      expect(r, isA<StepFenced>());
      expect(await count('late:%'), 0);
      final rid = h.transport.bodies.single['request_id'] as String;
      final k = await RecStore(h.db).readRequest(keyOf().stableId, 1, rid);
      expect(k!.phase, KPhase.sent); // settledStale 전이도 롤백
    });

    test('StopCorrupt(attempt_regress): 사후 철회 → corrupt 행 없음', () async {
      final rec = RecStore(h.db);
      await rec.insertRequest(
        KRecord(
          runKey: keyOf().stableId,
          attemptSeq: 9,
          requestId: 'fake',
          sequence: 1,
          sessionId: 's',
          cursor: null,
          manifestVersion: 'mv',
          fixDigest: 'fd',
          runId: runId,
          canonicalBody: {'a': 1},
          bodyDigest: 'bd',
          createdMs: 1,
          phase: KPhase.sent,
          phaseMs: 1,
        ),
        t0,
      );
      final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store,
        key: keyOf(),
        leaseToken: owner,
        guard: recRow('corrupt'),
        scopeFence: (tx, wc) async => true,
        clock: () => t0,
      );
      final out = await settler.settle(
        ResponseCtx(attempt: 9, requestId: 'fake'),
        h.accountComplete(fix),
      );
      expect(out.kind, SettleKind.fenced);
      expect(await count('corrupt'), 0);
    });

    test('fix 불일치 corrupt(fix_mismatch) 경로도 동일', () async {
      // K의 fixDigest가 현재 fix와 다르면 corrupt를 쓴다. 사후 철회로 롤백되어야 한다.
      final rec = RecStore(h.db);
      await rec.insertRequest(
        KRecord(
          runKey: keyOf().stableId,
          attemptSeq: 1,
          requestId: 'badfix',
          sequence: 1,
          sessionId: 's',
          cursor: null,
          manifestVersion: fix.manifestVersion,
          fixDigest: 'not-the-fix',
          runId: runId,
          canonicalBody: {'a': 1},
          bodyDigest: 'bd',
          createdMs: 1,
          phase: KPhase.sent,
          phaseMs: 1,
        ),
        t0,
      );
      final settler = ReconcileSettler(
        writeRunner: algorithmSqlRunner((h.store).db),
        store: h.store,
        key: keyOf(),
        leaseToken: owner,
        guard: recRow('corrupt'),
        scopeFence: (tx, wc) async => true,
        clock: () => t0,
      );
      final out = await settler.settle(
        ResponseCtx(attempt: 1, requestId: 'badfix'),
        h.accountComplete(fix),
      );
      expect(out.kind, SettleKind.fenced);
      expect(await count('corrupt'), 0);
    });

    test('ScopeFence가 사후에만 닫혀도 stale 경로는 롤백된다', () async {
      h.transport.handler = (b) async {
        await h.store.rollAttempt(
          keyOf(),
          reason: 'rollover',
          expectedSeq: 1,
          now: h.clock,
        );
        return h.accountComplete(fix);
      };
      var inTx = 0;
      final s = h.sender();
      final s2 = CampaignReconcileSenderProbe.withFence(s, h, (tx) async {
        // late 행이 보이면(= 사후) 닫는다.
        final rows = await tx.query(
          'campaign_reconcile_rec',
          where: "rec_key LIKE 'late:%'",
        );
        inTx++;
        return rows.isEmpty;
      });
      final r = await s2.step(
        key: keyOf(),
        expectedAttemptSeq: 1,
        leaseToken: owner,
        runId: runId,
        sessionScope: sessionScope,
        uploadPause: false,
      );
      expect(r, isA<StepLostScope>());
      expect(await count('late:%'), 0);
      expect(inTx, greaterThan(0));
    });
  });

  group('GC·resolution 쓰기도 UnitFence 사후 재검사', () {
    test('GC 사건 tx: gcres 기록 뒤 사후 철회 → gcres 롤백 (대조군은 기록)', () async {
      final h2 = await gcHarness();
      final gi = [gcItem()];
      await h2.start(items: gi);
      await SqlV3State(h2.db, gcScope).initialize();
      await gcEvidence(h2, gi);
      await gcQuarantine(h2.db);
      final g = PostRevokeGuard('v3_client_state', "key LIKE 'gcres:%'");
      final gcRevoked = ReconcileGc(
      writeRunner: algorithmSqlRunner((h2.store).db),
        executionGuard: const GcTestGuard(),
        challengePolicy: GcChallengePolicy.disabled,
        store: h2.store,
        clock: () => t0,
      );
      await gcRevoked
          .recordReopen(); // Actual initial-open prerequisite, before the revoke probe.
      final r = await gcRevoked.gcStep(guard: g);
      expect(r.recorded, 0);
      expect(
        (await h2.db.query(
          'v3_client_state',
          where: "key LIKE 'gcres:%'",
        )).length,
        0,
      );
      // 대조군: 철회가 없으면 기록된다
      final r2 = await ReconcileGc(
      writeRunner: algorithmSqlRunner((h2.store).db),
        executionGuard: const GcTestGuard(),
        challengePolicy: GcChallengePolicy.disabled,
        store: h2.store,
        clock: () => t0,
      ).gcStep();
      expect(r2.recorded, 1);
      await h2.dispose();
    });

    test('resolution 생산 tx: 사후 철회 → m1dres·seq·idx 없음', () async {
      final scope = 's';
      await SqlV3State(h.db, scope).initialize();
      await h.db.insert('v3_client_state', {
        'scope': scope,
        'key': 'quarantined:E1',
        'value': '{}',
      });
      final m3 = _M3()
        ..snap = const M3Snapshot(
          origin: 'o',
          dispositionVersion: 1,
          hVersion: 1,
          targetGeneration: 1,
          hStage: 'sealed_history',
          boundEventId: 'E1',
          consumedSeqHighWater: 0,
        );
      final prod = ReconcileResolutionProducer(
        store: h.store,
        m3: m3,
        evidence: _Ev(),
        clock: () => t0,
      );
      final g = PostRevokeGuard('v3_client_state', "key LIKE 'm1dres:%'");
      final r = await prod.produce(
        ResolutionRequest(
          scope: scope,
          base: m3.snap!,
          newEventId: 'E2',
          policyVersion: 1,
          originFingerprint: {'f': 1},
          requestedBy: 'u',
        ),
        guard: g,
      );
      expect(r, isA<ResolutionRefused>());
      expect(
        (await h.db.query(
          'v3_client_state',
          where: "key LIKE 'm1dres%'",
        )).length,
        0,
      );
    });
  });
}

class _M3 implements ReadsM3Disposition {
  M3Snapshot? snap;
  @override
  Future<M3Snapshot?> read(DatabaseExecutor tx, String s, String o) async =>
      snap;
}

class _Ev implements ResolutionEvidence {
  @override
  Future<bool> repairRequested(
    DatabaseExecutor tx,
    String s,
    String e1,
  ) async => true;
  @override
  Future<bool> e2Legitimate(
    DatabaseExecutor tx,
    String s,
    String e1,
    String e2,
  ) async => true;
  @override
  Future<Map<String, Object?>> validationRef(
    DatabaseExecutor tx,
    String s,
    String e1,
    String e2,
  ) async => {'ok': 1};
}

/// 기존 하니스 sender의 scopeFence만 바꿔 쓰는 보조.
class CampaignReconcileSenderProbe {
  static dynamic withFence(
    dynamic _,
    Harness h,
    Future<bool> Function(DatabaseExecutor) f,
  ) => h.senderWith(f);
}
