// M1d reconcile 진입점 `CampaignReconcileSender.step` (addendum v2 V2-7, D54).
//
// 한 호출 = 요청 1개(또는 ResendExact 1개) + 그 정착 1회. 여러 페이지를 도는
// 루프는 호출자(M1f)가 `nextReconcileDue`로 이어 부른다. M1c의 sender는 수정하지
// 않고 세션/서명/sequence 조각만 같은 방식으로 재사용한다.
library;

import 'package:sqflite/sqflite.dart';

import '../community_store.dart' show newUuidV4;
import '../ownership/applied_view.dart' show AppliedPin;
import 'campaign_store.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import 'reconcile_scope_fence.dart';
import 'manifest.dart';
import 'reconcile_attempt_view.dart';
import 'reconcile_constants.dart';
import 'reconcile_decide.dart';
import 'reconcile_due.dart';
import 'reconcile_fence.dart';
import 'reconcile_finalize.dart';
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';
import 'reconcile_request.dart';
import 'reconcile_transport.dart';
import 'reconcile_write.dart';
import 'run_key.dart';

class CampaignReconcileSender {
  CampaignReconcileSender({
    required this.store,
    required this.writeRunner,
    required this.transport,
    required this.sign,
    required this.sequenceAllocator,
    required this.scopeFence,
    required this.scopeCurrent,
    this.accountControlPin,
    this.notePreparation,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// D90 signed revision for NEW reconcile requests. No provider = no ownership
  /// gate (tests/tools: '0'); a provider returning null = hold, build nothing.
  final Future<AppliedPin?> Function()? accountControlPin;

  /// Binds the view pin to this request id (EM-P2-F).
  final void Function(String requestId, String stamp)? notePreparation;

  final CampaignStore store;
  final auth.UnitSqlRunner writeRunner;
  final ReconcileTransport transport;

  /// device 서명 DER 바이트 (M1c와 같은 계약).
  final Future<List<int>> Function(List<int>) sign;

  /// 공유 native sequence allocator (M1c와 같은 session 키).
  final Future<int> Function() sequenceAllocator;

  /// tx 안 ScopeFence: context·local·work_generation·upload lease·snapshot 일치.
  final ReconcileScopeCheck scopeFence;

  /// tx 밖 live 확인(로그인 epoch·snapshot 동등). HTTP 직전·세션 대기 뒤에 쓴다.
  final Future<bool> Function() scopeCurrent;
  final DateTime Function() _clock;

  Future<T> _transaction<T>(Future<T> Function(Transaction tx) action) =>
      writeRunner<T>((tx, wc) async {
        final unit = auth.UnitAuthSession.current;
        if (unit == null) {
          auth.AuthSqlInvocation.deny(
            const auth.AuthStale('unit_execution_required'),
          );
        }
        await unit.requireInTx(tx, wc);
        return action(tx);
      });

  Future<StepResult> step({
    required CampaignRunKey key,
    required int expectedAttemptSeq,
    required String leaseToken,
    required String runId,
    required Map<String, Object?> sessionScope,
    required bool uploadPause,
    ReconcileUnitGuard guard = const AlwaysValidGuard(),
  }) async {
    final now0 = _clock().toUtc();
    // G0 (D54): 앱 UploadPause 중에는 읽기·쓰기·HTTP 0.
    if (uploadPause) return const StepWaitExternal('upload_resume');
    try {
      return await _step(
        key: key,
        expectedAttemptSeq: expectedAttemptSeq,
        leaseToken: leaseToken,
        runId: runId,
        sessionScope: sessionScope,
        guard: guard,
      );
    } on auth.AuthStale {
      return const StepLostScope();
    } on auth.AuthUnavailable {
      return const StepLostScope();
    } on core.AuthStorageWait {
      return StepStorageWait(now0.add(const Duration(minutes: 1)));
    } on core.AuthFenceWait catch (e) {
      if (const {
        'write_not_granted',
        'write_observation_only',
      }.contains(e.code)) {
        return const StepFenced();
      }
      rethrow;
    } on DatabaseException {
      return StepStorageWait(now0.add(const Duration(minutes: 1)));
    }
  }

  Future<StepResult> _step({
    required CampaignRunKey key,
    required int expectedAttemptSeq,
    required String leaseToken,
    required String runId,
    required Map<String, Object?> sessionScope,
    required ReconcileUnitGuard guard,
  }) async {
    final run = key.stableId;
    // G1/G2: 사전 확인(읽기 전용).
    if (!await guard.valid(store.db)) return const StepFenced();
    if (!await scopeCurrent()) return const StepLostScope();

    // G3~G6: 한 읽기 tx.
    final pre = await _transaction((tx) async {
      final snap = await readAttemptSnapshot(store, key, tx);
      if (snap == null) return _Pre.result(const StepNotReady('no_run'));
      if (snap.terminal) return _Pre.result(const StepIdle());
      final now = _clock().toUtc();
      if (snap.run.leaseOwner != leaseToken ||
          snap.run.leaseUntil == null ||
          !snap.run.leaseUntil!.isAfter(now)) {
        return _Pre.result(const StepLostOwner());
      }
      if (expectedAttemptSeq != snap.attemptSeq) {
        return _Pre.result(const StepStaleAttempt());
      }
      if (!snap.openMatchesRun) {
        return _Pre.result(const StepNotReady('no_open_attempt'));
      }
      if (!snap.committed || snap.fix == null) {
        return _Pre.result(const StepNotReady('not_committed'));
      }
      final due = await readDueState(store, key, tx);
      return _Pre.ok(snap, due!);
    });
    if (pre.early != null) return pre.early!;
    final snap = pre.snap!;
    final ds = pre.due!;
    final a = snap.attemptSeq;

    // addendum v4: Step 입구도 owner due와 같은 planNext + eligibleAt 한 쌍만 쓴다.
    // now < eligibleAt 이면 새 K·서명·sequence·쓰기·HTTP 0 으로 Wait.
    final now1 = _clock().toUtc();
    final plan = planNext(ds, uploadPause: false);
    if (!plan.isRequest) {
      final d = plan.fixed!;
      if (d is BlockedDue) return StepStopScopes(d.reason);
      return const StepNotReady('none');
    }
    final at = eligibleAt(ds, plan, now1);
    if (at.isAfter(now1)) return StepWait(at, 'eligible_at');

    // G8: plan.kind == resend → 기존 K 바이트 재전송, 아니면 새 K.
    KRecord k;
    final curRid = await _transaction(
      (tx) => RecStore(tx).currentRequestId(run, a),
    );
    KRecord? existing;
    if (plan.kind == RequestKind.resend && curRid != null) {
      existing = await _transaction(
        (tx) => RecStore(tx).readRequest(run, a, curRid),
      );
    }
    if (existing != null && existing.phase.isOpen && existing.attemptSeq == a) {
      k = existing;
    } else {
      final created = await _createRequest(
        key: key,
        snap: snap,
        leaseToken: leaseToken,
        runId: runId,
        sessionScope: sessionScope,
        runnable: ds.runnable,
        guard: guard,
      );
      if (created.result != null) return created.result!;
      k = created.k!;
    }

    // G9: HTTP 직전 재대조 + prepared→sent.
    if (!await scopeCurrent()) return const StepLostScope();
    final FenceVerdict marked =
        await _write<FenceVerdict>(key, leaseToken, guard, (tx, now) async {
          final run0 = await store.loadRun(key, tx);
          if (run0 == null || run0.attemptSeq != a) {
            return FenceVerdict.terminal;
          }
          if (k.phase == KPhase.prepared) {
            await RecStore(tx).transition(
              run,
              a,
              k.requestId,
              KPhase.sent,
              now,
              onlyFrom: {KPhase.prepared},
            );
          }
          return FenceVerdict.ok;
        }).then(
          (v) => v,
          onError: (Object e) {
            if (e is WriteFenceClosed) return e.verdict;
            throw e;
          },
        );
    if (marked != FenceVerdict.ok) {
      return _fenceResult(marked, expectedAttemptSeq);
    }

    final outcome = await sendClassified(transport, k.canonicalBody);
    final settler = ReconcileSettler(
      store: store,
      writeRunner: writeRunner,
      key: key,
      leaseToken: leaseToken,
      guard: guard,
      scopeFence: scopeFence,
      clock: _clock,
    );
    // HTTP 응답이 있는 실패의 Retry-After는 분류(401·503·pause…)와 무관하게 먼저 run 하한에
    // 보존한다. 이후 분류별 효과는 그 위에 얹는다.
    final httpHint =
        outcome.kind != TransportKind.ok &&
            outcome.httpStatus != null &&
            outcome.retryAfter != null
        ? await _putRunBackoff(key, leaseToken, guard, outcome.retryAfter!)
        : null;
    switch (outcome.kind) {
      case TransportKind.sessionRenewal:
        // A definitive denial permits a NEW request. Keep the rejected K for
        // audit; never patch its session/sequence/request id/signature.
        await _guardedPut(key, leaseToken, a, guard, (rec, now) async {
          await rec.abandonOpenRequests(run, a, now);
        });
        if (httpHint != null) return StepWait(httpHint, 'server_retry_after');
        return const StepNotReady('session_renewal');
      case TransportKind.ok:
        final res = await settler.settle(
          ResponseCtx(attempt: a, requestId: k.requestId),
          outcome.response!,
        );
        return _toStep(res, key);
      case TransportKind.notParticipant:
        await _guardedPut(key, leaseToken, a, guard, (rec, now) async {
          await rec.put(run, 0, 'corrupt', {
            'reason': 'not_participant',
            'k_attempt': a,
            'current_attempt': a,
            'at_ms': now.millisecondsSinceEpoch,
          }, now);
        });
        return const StepStopScopes('not_participant');
      case TransportKind.ingestPaused:
        // 서버가 pause를 처음 알렸다: 거부 자체는 Anomaly/완료가 아니다. K는 열린 채 두고
        // 짧은 보류(wait:any)를 남겨 owner가 즉시 재호출해도 같은 요청을 되풀이하지 않는다.
        final holdUntil = _clock().toUtc().add(reconcileTransportWait);
        await _guardedPut(key, leaseToken, a, guard, (rec, now) async {
          await rec.put(run, a, 'wait:any', {
            'until_ms': holdUntil.millisecondsSinceEpoch,
            'reason': 'ingest_paused',
          }, now);
        });
        return const StepWaitExternal('upload_resume');
      case TransportKind.lostScope:
        return const StepLostScope();
      case TransportKind.authWait:
      case TransportKind.transportWait:
        if (outcome.code == 'ownership_refresh_required' ||
            outcome.code == 'ownership_rebuild_required') {
          // D90: refused before any write (an exact committed replay would have
          // returned its stored result). The stale-revision bytes are closed as
          // abandoned; the next step builds a NEW request with the refreshed
          // value. Hold, never an immediate resend loop.
          await _guardedPut(key, leaseToken, a, guard, (rec, now) async {
            await rec.abandonOpenRequests(run, a, now);
          });
          final until = _clock().toUtc().add(reconcileTransportWait);
          await _guardedPut(key, leaseToken, a, guard, (rec, n) async {
            await rec.put(run, a, 'wait:any', {
              'until_ms': until.millisecondsSinceEpoch,
              'reason': outcome.code,
            }, n);
          });
          return StepWait(until, outcome.code!);
        }
        if (httpHint != null) {
          // 서버 지시는 run 하한 B다(옛/새 attempt 공통). 반환 시각은 owner due와 같은
          // 함수(planNext+eligibleAt)의 값으로 맞춘다.
          final due = await nextReconcileDue(
            store,
            key,
            now: _clock().toUtc(),
            uploadPause: false,
          );
          final at = (due is RunnableAt && due.at.isAfter(httpHint))
              ? due.at
              : httpHint;
          return StepWait(at, 'server_retry_after');
        }
        // 연결 실패·예외·인증 대기(HTTP 지시 없음): attempt 단위 전송 대기.
        final until = _clock().toUtc().add(reconcileTransportWait);
        await _guardedPut(key, leaseToken, a, guard, (rec, n) async {
          await rec.put(run, a, 'wait:any', {
            'until_ms': until.millisecondsSinceEpoch,
            'reason': outcome.kind.name,
          }, n);
        });
        return StepWait(until, outcome.kind.name);
    }
  }

  /// 서버가 HTTP로 준 Retry-After는 **run 단위** 하한이다 (addendum v4 B). 옛 attempt가
  /// 응답 도중 roll로 바뀌어도 사라지지 않게 attempt 일치를 요구하지 않는다. 같은 run·
  /// scope·owner·UnitFence(= [reconcileTxFence])는 유지하고 terminal이면 쓰지 않는다.
  Future<DateTime> _putRunBackoff(
    CampaignRunKey key,
    String leaseToken,
    ReconcileUnitGuard guard,
    Duration hint,
  ) async {
    var until = _clock().toUtc().add(
      hint < const Duration(seconds: 1) ? const Duration(seconds: 1) : hint,
    );
    try {
      until = await _write<DateTime>(key, leaseToken, guard, (tx, n) async {
        final rec = RecStore(tx);
        final run = key.stableId;
        var u = until;
        final cur = (await rec.get(run, 0, 'backoff'))?['until_ms'] as int?;
        if (cur != null && cur > u.millisecondsSinceEpoch) {
          u = DateTime.fromMillisecondsSinceEpoch(cur, isUtc: true);
        }
        await rec.put(run, 0, 'backoff', {
          'until_ms': u.millisecondsSinceEpoch,
        }, n);
        return u;
      });
    } on WriteFenceClosed {
      // fence가 닫혔으면(사전·사후) 전부 rollback되어 아무것도 남지 않는다.
    }
    return until;
  }

  /// 모든 reconcile 쓰기의 단일 진입점 ([reconcileWriteTx]: pre·post fence + 전체 rollback).
  Future<T> _write<T>(
    CampaignRunKey key,
    String leaseToken,
    ReconcileUnitGuard guard,
    Future<T> Function(DatabaseExecutor tx, DateTime now) action,
  ) => reconcileWriteTx<T>(
    store: store,
    writeRunner: writeRunner,
    key: key,
    leaseToken: leaseToken,
    guard: guard,
    scopeFence: scopeFence,
    clock: _clock,
    action: (tx, wc, now) => action(tx, now),
  );

  StepResult _fenceResult(FenceVerdict v, int expected) {
    switch (v) {
      case FenceVerdict.fenced:
        return const StepFenced();
      case FenceVerdict.lostScope:
        return const StepLostScope();
      case FenceVerdict.lostOwner:
        return const StepLostOwner();
      case FenceVerdict.terminal:
        return const StepStaleAttempt();
      case FenceVerdict.noRun:
        return const StepNotReady('no_run');
      case FenceVerdict.ok:
        return const StepIdle();
    }
  }

  Future<StepResult> _toStep(SettleOutcome res, CampaignRunKey key) async {
    switch (res.kind) {
      case SettleKind.ignored:
        return res.reason == 'terminal'
            ? const StepIdle()
            : const StepStaleAttempt();
      case SettleKind.stale:
      case SettleKind.staleAttempt:
        return const StepStaleAttempt();
      case SettleKind.corrupt:
        return const StepStopScopes('corrupt');
      case SettleKind.fenced:
        return const StepFenced();
      case SettleKind.lostScope:
        return const StepLostScope();
      case SettleKind.lostOwner:
        return const StepLostOwner();
      case SettleKind.settled:
        if (res.terminal) {
          return StepSettled(done: res.done, terminal: true);
        }
        // 새로 완료된 scope가 있으면 먼저 알린다(R_set이 비었어도). 이후 owner due가
        // Blocked(reconcile_stopped)로 재발견된다.
        if (res.done.isNotEmpty) {
          return StepSettled(done: res.done, terminal: false);
        }
        if (res.allStopped) return const StepStopScopes('reconcile_stopped');
        final next = await nextReconcileDue(
          store,
          key,
          now: _clock().toUtc(),
          uploadPause: false,
        );
        return StepProgress(next, stopped: res.stopped);
    }
  }

  /// attempt가 같을 때만 쓰는 단일 쓰기(wait·corrupt·정지 clear). pre/post fence와 전체
  /// rollback은 [_write]가 한다. fence가 닫혔거나 attempt가 바뀌었으면 아무것도 쓰지 않는다.
  Future<void> _guardedPut(
    CampaignRunKey key,
    String leaseToken,
    int attempt,
    ReconcileUnitGuard guard,
    Future<void> Function(RecStore rec, DateTime now) body,
  ) async {
    try {
      await _write<void>(key, leaseToken, guard, (tx, now) async {
        final run0 = await store.loadRun(key, tx);
        if (run0 == null || run0.attemptSeq != attempt) return;
        await body(RecStore(tx), now);
      });
    } on WriteFenceClosed {
      // 전부 rollback됨.
    }
  }

  Future<_Created> _createRequest({
    required CampaignRunKey key,
    required AttemptSnapshot snap,
    required String leaseToken,
    required String runId,
    required Map<String, Object?> sessionScope,
    required Set<ReconcileScope> runnable,
    required ReconcileUnitGuard guard,
  }) async {
    final run = key.stableId;
    final a = snap.attemptSeq;
    final fix = snap.fix!;
    final shape = requestShapeFor(runnable);
    final deviceOnly = shape == RequestShape.deviceOnly;
    // 서명 전: 현재 trav 상태에서 cursor를 정한다(읽기).
    final trav = await _transaction((tx) => RecStore(tx).get(run, a, 'cursor'));
    final travOpen = trav != null && trav['open'] == true;
    final cursor = (!deviceOnly && travOpen)
        ? trav['next_cursor'] as String?
        : null;
    final pin = accountControlPin == null
        ? const AppliedPin('0', '')
        : await accountControlPin!();
    final acr = pin?.acr;
    if (pin == null || acr == null) {
      // D90: no applied complete snapshot / refresh pending — no request ID,
      // sequence or signature is spent.
      return _Created.result(
        StepWait(
          _clock().toUtc().add(reconcileTransportWait),
          'ownership_snapshot_pending',
        ),
      );
    }
    final rid = newUuidV4();
    final seq = await sequenceAllocator();
    final body = buildReconcileBody(
      sessionScope: sessionScope,
      key: key,
      runId: runId,
      fix: fix,
      cursor: cursor,
      sequence: seq,
      requestId: rid,
      accountControlRevision: acr,
    );
    notePreparation?.call(rid, pin.stamp);
    final signed = await signReconcileBody(body, sign);
    if (!await scopeCurrent()) return const _Created.result(StepLostScope());
    final k = KRecord(
      runKey: run,
      attemptSeq: a,
      requestId: rid,
      sequence: seq,
      sessionId: sessionScope['session_id'] as String?,
      cursor: cursor,
      manifestVersion: fix.manifestVersion,
      fixDigest: reconcileFixDigest(fix),
      runId: runId,
      canonicalBody: signed,
      bodyDigest: reconcileBodyDigest(signed),
      createdMs: _clock().toUtc().millisecondsSinceEpoch,
      phase: KPhase.prepared,
      phaseMs: _clock().toUtc().millisecondsSinceEpoch,
      deviceOnly: deviceOnly,
    );
    StepResult? res;
    try {
      res = await _write<StepResult?>(key, leaseToken, guard, (tx, now) async {
        final run0 = await store.loadRun(key, tx);
        if (run0 == null || run0.attemptSeq != a) {
          return const StepStaleAttempt();
        }
        final rec = RecStore(tx);
        await rec.abandonOpenRequests(run, a, now);
        // trav 준비: account 순회 요청이면 열린 trav가 없을 때 새 trav_id.
        var travId = trav?['trav_id'] as String?;
        if (!deviceOnly && !travOpen) {
          travId = newUuidV4();
          await rec.put(run, a, 'cursor', {
            ...?trav,
            'trav_id': travId,
            'open': true,
            'next_cursor': null,
            'consumed': <String>[],
            'page_no': 0,
            'restarts': (trav?['restarts'] as num?)?.toInt() ?? 0,
            'churn_total': (trav?['churn_total'] as num?)?.toInt() ?? 0,
          }, now);
        }
        final withTrav = KRecord.fromJson({...k.toJson(), 'trav_id': travId});
        await rec.insertRequest(withTrav, now);
        await rec.setCurrentRequest(run, a, rid, now);
        return null;
      });
    } on WriteFenceClosed catch (e) {
      res = _fenceResult(e.verdict, a);
    }
    if (res != null) return _Created.result(res);
    return _Created.ok(k);
  }

  /// 정지한 scope의 자동 조회를 사용자 재시도로 재개한다 (V2-2.3). 기대 attempt
  /// CAS. 카운터를 0으로 되돌리고 증거는 보존한다.
  Future<bool> clearScopeStop({
    required CampaignRunKey key,
    required int expectedAttemptSeq,
    required String leaseToken,
    required ReconcileScope scope,
    ReconcileUnitGuard guard = const AlwaysValidGuard(),
  }) async {
    var done = false;
    await _guardedPut(key, leaseToken, expectedAttemptSeq, guard, (
      rec,
      now,
    ) async {
      final run = key.stableId;
      final s = ScopeState.fromJson(
        await rec.get(run, expectedAttemptSeq, 'scope:${scope.name}'),
      );
      if (!s.stopped) return;
      await rec.put(
        run,
        expectedAttemptSeq,
        'scope:${scope.name}',
        s.copy(stopped: false, failCount: 0, failRids: const []).toJson(),
        now,
      );
      done = true;
    });
    return done;
  }
}

class _Pre {
  _Pre.result(StepResult this.early) : snap = null, due = null;
  _Pre.ok(AttemptSnapshot this.snap, DueState this.due) : early = null;
  final StepResult? early;
  final AttemptSnapshot? snap;
  final DueState? due;
}

class _Created {
  const _Created.result(StepResult this.result) : k = null;
  const _Created.ok(KRecord this.k) : result = null;
  final StepResult? result;
  final KRecord? k;
}

/// CampaignItem을 쓰는 외부 호출자 편의 (동결 판 목록 → 보드 키 집합).
Set<String> boardKeys(List<CampaignItem> items) => {
  for (final i in items) i.sourceReportKey,
};
