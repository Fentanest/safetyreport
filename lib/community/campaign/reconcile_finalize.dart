// M1d 응답 정착 tx — FinalizeResponse (설계 v4 §A.4/§B''/§C'' + addendum v2/v3).
//
// 한 응답의 모든 허용 결과를 **한 sqflite tx**에서 반영한다. HTTP는 tx 밖이다.
// 순서: (terminal 우선) → fence → AT 표 → 인계/fix 확인 → board edge 소비 →
// 공통 검증 → scope별 독립 결정 → K 정착·poll·cov → terminal 계산(마지막).
// 어떤 단계든 CAS가 실패하면 tx 전체를 롤백한다.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../v3/persistence.dart' show v3StateScope;

import 'campaign_codec.dart' show campaignCanonicalDigest;
import 'campaign_store.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import 'reconcile_scope_fence.dart';
import 'manifest.dart';
import 'reconcile_attempt_view.dart';
import 'reconcile_cert.dart';
import 'reconcile_constants.dart';
import 'reconcile_decide.dart';
import 'reconcile_fence.dart';
import 'reconcile_gc_proof.dart' show gcCertCopy, gcCertCopyPrefix;
import 'reconcile_gc_rules.dart' show readGcRecord, GcDecodeKind;
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';
import 'reconcile_request.dart';
import 'run_key.dart';

class _Rollback implements Exception {
  const _Rollback(this.kind);
  final String kind;
}

enum SettleKind {
  /// 변화 0 (terminal LateIgnore, NoOp 재생, 닫힌 K 응답 등).
  ignored,

  /// 옛 attempt 응답: late 요약(+K stale 전이)만 썼다.
  stale,

  /// 손상(attempt_regress, k_state, fix_mismatch): 진단 1행만, 자동 호출 중지.
  corrupt,

  /// 정착 완료 (Proceed).
  settled,

  /// fence/lease/scope 불일치: 쓰기 0.
  fenced,
  lostScope,
  lostOwner,

  /// terminal CAS가 roll과 경합해 졌다: 전체 롤백.
  staleAttempt,
}

class SettleOutcome {
  const SettleOutcome(
    this.kind, {
    this.done = const {},
    this.terminal = false,
    this.stopped = const {},
    this.allStopped = false,
    this.reason,
  });
  final SettleKind kind;
  final Set<ReconcileScope> done;
  final bool terminal;
  final Set<ReconcileScope> stopped;
  final bool allStopped;
  final String? reason;
}

/// 응답 호출 컨텍스트 = 요청을 보낼 때 고정한 `(k, rid)`.
class ResponseCtx {
  const ResponseCtx({required this.attempt, required this.requestId});
  final int attempt;
  final String requestId;
}

class ReconcileSettler {
  ReconcileSettler({
    required this.store,
    required this.writeRunner,
    required this.key,
    required this.leaseToken,
    required this.guard,
    required this.scopeFence,
    required this.clock,
    this.testBeforeCommit,
  });

  final CampaignStore store;
  final auth.UnitSqlRunner writeRunner;
  final CampaignRunKey key;
  final String leaseToken;
  final ReconcileUnitGuard guard;
  final ReconcileScopeCheck scopeFence;
  final DateTime Function() clock;

  /// 시험 전용 seam: 정착 tx의 모든 쓰기를 마친 직후, commit 직전에 호출된다
  /// (프로세스 강제 종료 probe가 여기서 SIGKILL한다). 제품 배선은 null.
  final void Function()? testBeforeCommit;

  String get _run => key.stableId;

  Future<SettleOutcome> settle(
    ResponseCtx ctx,
    Map<String, Object?> response,
  ) async {
    try {
      return await writeRunner<SettleOutcome>((tx, wc) async {
        final out = await _settleTx(tx, wc, ctx, response);
        // 해결안 §4 withAuthWrite: **쓰기가 있었던 모든 경로**(정착·late/stale 기록·corrupt
        // 조기 반환)는 action 뒤 commit 직전에 UnitFence/ScopeFence를 같은 executor로 다시
        // 확인하고, 하나라도 닫혔으면 이 tx의 모든 쓰기를 롤백한다.
        final wrote =
            out.kind == SettleKind.settled ||
            out.kind == SettleKind.stale ||
            out.kind == SettleKind.corrupt;
        if (wrote) {
          if (!await guard.valid(tx)) {
            auth.AuthSqlInvocation.deny(const _Rollback('post_fence_unit'));
          }
          if (!await scopeFence(tx, wc)) {
            auth.AuthSqlInvocation.deny(const _Rollback('post_fence'));
          }
          testBeforeCommit?.call();
        }
        return out;
      });
    } on _Rollback catch (e) {
      if (e.kind == 'post_fence') {
        return const SettleOutcome(SettleKind.lostScope, reason: 'post_fence');
      }
      if (e.kind == 'post_fence_unit') {
        return const SettleOutcome(
          SettleKind.fenced,
          reason: 'post_fence_unit',
        );
      }
      return SettleOutcome(SettleKind.staleAttempt, reason: e.kind);
    }
  }

  Future<SettleOutcome> _settleTx(
    DatabaseExecutor tx,
    core.AuthWriteContext wc,
    ResponseCtx ctx,
    Map<String, Object?> r,
  ) async {
    final now = clock().toUtc();
    final snap = await readAttemptSnapshot(store, key, tx);
    if (snap == null) {
      return const SettleOutcome(SettleKind.ignored, reason: 'no_run');
    }
    // AT1: terminal은 fence보다 먼저(terminal run이 StopStale로 오분류되지 않게).
    if (snap.terminal) {
      return const SettleOutcome(SettleKind.ignored, reason: 'terminal');
    }
    final fv = await reconcileTxFence(
      tx,
      store: store,
      writeContext: wc,
      key: key,
      leaseToken: leaseToken,
      guard: guard,
      scopeFence: scopeFence,
      now: now,
    );
    switch (fv) {
      case FenceVerdict.ok:
        break;
      case FenceVerdict.fenced:
        return const SettleOutcome(SettleKind.fenced);
      case FenceVerdict.lostScope:
        return const SettleOutcome(SettleKind.lostScope);
      case FenceVerdict.lostOwner:
        return const SettleOutcome(SettleKind.lostOwner);
      case FenceVerdict.terminal:
      case FenceVerdict.noRun:
        return const SettleOutcome(SettleKind.ignored, reason: 'terminal');
    }
    final rec = RecStore(tx);
    final cur = snap.attemptSeq;
    final k = ctx.attempt;
    final kRow = await rec.readRequest(_run, k, ctx.requestId);
    final at = classifyAttempt(
      terminal: false,
      rel: attemptRel(k, cur),
      kx: kStateOf(kRow?.phase, rowExists: kRow != null),
    );
    switch (at.action) {
      case AtAction.lateIgnore:
      case AtAction.noOp:
        return SettleOutcome(SettleKind.ignored, reason: at.row.name);
      case AtAction.stopCorrupt:
        await _corrupt(rec, at.reason ?? 'corrupt', k, cur, now);
        return SettleOutcome(SettleKind.corrupt, reason: at.reason);
      case AtAction.staleSettle:
        await rec.addLate(_run, k, ctx.requestId, _lateSummary(r, now), now);
        await rec.transition(
          _run,
          k,
          ctx.requestId,
          KPhase.settledStale,
          now,
          digest: _digest(r),
        );
        return const SettleOutcome(SettleKind.stale);
      case AtAction.staleHistory:
        await rec.addLate(_run, k, ctx.requestId, _lateSummary(r, now), now);
        return const SettleOutcome(SettleKind.stale);
      case AtAction.proceed:
        break;
    }
    final kr = kRow!;
    // C-5/AD4: 현재 attempt가 commit_acked이고 K에 고정된 fix가 현재 fix와 같다.
    if (!snap.committed ||
        snap.fix == null ||
        reconcileFixDigest(snap.fix!) != kr.fixDigest) {
      await _corrupt(rec, 'fix_mismatch', k, cur, now);
      return const SettleOutcome(SettleKind.corrupt, reason: 'fix_mismatch');
    }
    return _proceed(tx, rec, snap, kr, r, now);
  }

  Future<SettleOutcome> _proceed(
    DatabaseExecutor tx,
    RecStore rec,
    AttemptSnapshot snap,
    KRecord kr,
    Map<String, Object?> r,
    DateTime now,
  ) async {
    final a = snap.attemptSeq;
    final fix = snap.fix!;
    final rid = kr.requestId;
    final digest = _digest(r);

    // (V2-3) board edge 소비: release/terminal보다 앞, 어떤 결정이든.
    await _consumeBoardEdges(tx, rec, a, now);

    var acct = ScopeState.fromJson(await rec.get(_run, a, 'scope:account'));
    var devS = ScopeState.fromJson(await rec.get(_run, a, 'scope:device'));
    var dev = DevState.fromJson(await rec.get(_run, a, 'dev'));
    final accountDoneAtStart = acct.done;
    final accountTargeted = !kr.deviceOnly && !acct.done && !acct.stopped;
    final deviceTargeted = !devS.done && !devS.stopped && !dev.exempted;

    var travMap = await rec.get(_run, a, 'cursor') ?? <String, Object?>{};
    final polls = await rec.get(_run, a, 'poll') ?? <String, Object?>{};
    final covPrev = await rec.get(_run, a, 'cov');
    var pollK = (polls['k'] as num?)?.toInt() ?? 0;

    var newlyDone = <ReconcileScope>{};
    var progress = false;
    var traversalEnded = true; // 이 응답으로 순회가 끝났거나 순회가 없다
    var closeTrav = false;
    var restartTrav = false; // EmptyTail / 합집합 변화
    var normalEnd = false;

    // ---- 단계 1: 공통 검증 -------------------------------------------------
    final common = validateCommon(
      r,
      CommonCtx(
        generation: key.generation,
        manifestVersion: kr.manifestVersion,
        runId: kr.runId,
      ),
    );
    ScopeDecision? acctDec;
    ScopeDecision? devDec;
    var certForAccount = <String, Object?>{};

    if (common is CommonMismatch) {
      // 카운터 없이 증거만, 이번 응답은 폐기(K는 정착: 같은 응답 재생을 막는다).
      await rec.putIfAbsent(_run, a, 'ev:mismatch:${digest.substring(0, 16)}', {
        'reason': common.reason,
        'rid': rid,
        'at': now.millisecondsSinceEpoch,
      }, now);
      closeTrav = accountTargeted;
    } else if (common is CommonShape) {
      if (accountTargeted) acctDec = const ScAnomaly('shape');
      if (deviceTargeted) devDec = const ScAnomaly('shape');
      closeTrav = accountTargeted;
    } else {
      // ---- 단계 2: scope별 독립 결정 ---------------------------------------
      List<CampaignItem>? frozen;
      Future<List<CampaignItem>> frozenLazy() async =>
          frozen ??= await frozenItems(store, key, a, tx);

      Future<bool> verifyBlock(
        String scope,
        Map<String, Object?> block,
        Object? certRaw,
      ) async {
        if (certRaw is! Map) return false;
        final cert = certRaw.cast<String, Object?>();
        final items = await frozenLazy();
        // C-3: manifest sha를 동결 판에서 로컬 재계산해 저장된 fix와 대조.
        if (campaignManifestSha(sortCampaignItemsAscii(items)) !=
            fix.manifestSha256) {
          return false;
        }
        final verdict = verifyCertificate(
          cert,
          scope: scope,
          block: block,
          ctx: CertContext(
            accountId: key.accountId,
            datasetKey: key.datasetKey,
            generation: key.generation,
            manifestVersion: kr.manifestVersion,
            runId: kr.runId,
            manifestSha256:
                (kr.canonicalBody['manifest_sha256'] as String?) ??
                fix.manifestSha256,
            totalItems: fix.totalItems,
            writerEpoch: (kr.canonicalBody['writer_epoch'] as num).toInt(),
            deviceTargetSha256: scope == 'device'
                ? deviceTargetSha256(items)
                : null,
            now: now,
          ),
          accountBlockForDevice: scope == 'device' ? r : null,
        );
        return verdict.ok;
      }

      if (accountTargeted) {
        final trav = _travOf(travMap);
        if (r['state'] == 'pending' && unionChanged(r, trav)) {
          restartTrav = true;
          acctDec = const ScEmptyTail();
        } else {
          final viol = cursorViolation(r, requestCursor: kr.cursor, trav: trav);
          if (viol != null) {
            acctDec = const ScAnomaly('cursor');
            closeTrav = true;
          } else {
            var okc = false;
            if (r['state'] == 'complete' &&
                r['unresolved_count'] == 0 &&
                r['certificate'] != null) {
              okc = await verifyBlock('account', r, r['certificate']);
            }
            acctDec = decideAccount(r, okc: okc, c0: kr.cursor == null);
          }
        }
      }
      if (deviceTargeted) {
        final block = deviceBlock(r);
        var okc = false;
        if (block != null &&
            block['state'] == 'complete' &&
            block['unresolved_count'] == 0 &&
            block['certificate'] != null) {
          okc = await verifyBlock('device', block, block['certificate']);
        }
        devDec = decideDevice(block, okc: okc);
        if (devDec is ScAbsent) {
          final ab = applyAbsent(
            dev,
            rid,
            accountDoneAtStart: accountDoneAtStart,
          );
          dev = ab.dev;
          if (ab.droppedAnomaly) {
            devDec = const ScAnomaly('device_block_dropped');
          }
        }
      }
      certForAccount = r;
    }

    // ---- 결정 적용 ---------------------------------------------------------
    String? accountCertId;
    var uReleased = false;

    Future<ScopeState> anomaly(
      ReconcileScope scope,
      ScopeState s,
      String kind, {
      bool force = false,
    }) async {
      final res = applyAnomaly(s, rid, kind, forceStop: force);
      if (res.counted) {
        await rec.putIfAbsent(
          _run,
          a,
          'ev:${scope.name}:${digest.substring(0, 16)}',
          {'kind': kind, 'rid': rid, 'at': now.millisecondsSinceEpoch},
          now,
        );
      }
      return res.state;
    }

    Future<bool> storeCert(
      ReconcileScope scope,
      Map<String, Object?> cert,
    ) async {
      final id = cert['certificate_id'] as String;
      final cd = certificateContentDigest(cert);
      final copy = scope == ReconcileScope.device
          ? gcCertCopy(
              cert: cert,
              stateScope: v3StateScope(
                owner: key.accountId,
                dataset: key.datasetKey,
                local: key.localDatasetId,
              ),
              runKey: key,
              attemptSeq: a,
              requestId: rid,
              fixDigest: kr.fixDigest,
              verifiedMs: now.millisecondsSinceEpoch,
              binding: {
                for (final f in [
                  'connection_id',
                  'consent_grant_id',
                  'writer_epoch',
                ])
                  f: kr.canonicalBody[f],
              },
              requestBodyDigest: kr.bodyDigest,
              settlementDigest: digest,
              deviceCounts: deviceBlock(r)!,
            )
          : null;
      final existing = (await readGcRecord(
        tx,
        _run,
        a,
        'cert:${scope.name}',
      )).value;
      if (scope == ReconcileScope.device && copy != null) {
        final previous = await readGcRecord(
          tx,
          _run,
          a,
          '$gcCertCopyPrefix$id',
        );
        if (previous.kind != GcDecodeKind.missing &&
            (previous.value == null ||
                existing == null ||
                previous.value!['cert_digest'] != copy['cert_digest'])) {
          await rec.putIfAbsent(_run, a, 'cert_gc_conflict:$id', {
            'schema_version': 2,
            'reason': 'immutable_projection_conflict',
            'new_digest': copy['cert_digest'],
          }, now);
          return false;
        }
      }
      if (existing != null) {
        if (existing['certificate_id'] == id &&
            existing['content_digest'] != cd) {
          return false; // 같은 ID, 다른 내용 → cert_content_changed
        }
        return true;
      }
      await rec.put(_run, a, 'cert:${scope.name}', {
        'certificate_id': id,
        'content_digest': cd,
        'status': cert['status'],
        'target_sha256': cert['target_sha256'],
        'verified_ms': now.millisecondsSinceEpoch,
        'request_id': rid,
        'manifest_version': cert['manifest_version'],
      }, now);
      // Same settlement tx: no backfill from compact-only legacy records.
      if (copy != null) {
        await rec.putIfAbsent(_run, a, '$gcCertCopyPrefix$id', copy, now);
      }
      return true;
    }

    // account
    final ad = acctDec;
    if (ad != null) {
      switch (ad) {
        case ScComplete():
          final cert = (certForAccount['certificate'] as Map)
              .cast<String, Object?>();
          if (!await storeCert(ReconcileScope.account, cert)) {
            acct = await anomaly(
              ReconcileScope.account,
              acct,
              'cert',
              force: true,
            );
            closeTrav = true;
          } else {
            acct = acct.copy(done: true);
            newlyDone.add(ReconcileScope.account);
            progress = true;
            accountCertId = cert['certificate_id'] as String;
            normalEnd = true;
            // U 해제: 검증된 current account cert + status complete(갭 없음)일 때만.
            if (cert['status'] == 'complete') {
              await _releaseUnmet(
                rec,
                accountCertId,
                cert['target_sha256'],
                now,
              );
              uReleased = true;
            }
          }
        case ScPending():
          final t = _travOf(travMap);
          final nc = r['next_cursor'] as String?;
          final consumed = {...t.consumedCursors};
          if (kr.cursor != null) consumed.add(kr.cursor!);
          final first = t.pageNo == 0;
          travMap = {
            ...travMap,
            'trav_id': t.travId,
            'open': nc != null,
            'next_cursor': nc,
            'consumed': consumed.toList(),
            'page_no': t.pageNo + 1,
            'u0': first ? r['unresolved_count'] : t.u0,
            'e_pages': first
                ? expectedPagesFor(r['unresolved_count'] as int)
                : t.expectedPages,
            'first_target': first ? r['target_count'] : t.firstTarget,
            'first_unresolved': first
                ? r['unresolved_count']
                : t.firstUnresolved,
          };
          if (nc == null) {
            normalEnd = true; // 비어 있지 않은 missing으로 끝나는 마지막 페이지
          } else {
            traversalEnded = false;
          }
          final prevUn = (covPrev?['unresolved'] as num?)?.toInt();
          final un = r['unresolved_count'] as int;
          if (prevUn != null && un < prevUn) progress = true;
        case ScEmptyTail():
          restartTrav = true;
        case ScSupersede():
        case ScWaitManifest():
          closeTrav = true;
        case ScAnomaly(:final kind):
          acct = await anomaly(ReconcileScope.account, acct, kind);
          closeTrav = true;
        case ScAbsent():
        case ScIgnored():
          break;
      }
    }

    // device
    final dd = devDec;
    if (dd != null) {
      switch (dd) {
        case ScComplete():
          final block = deviceBlock(r)!;
          final cert = (block['certificate'] as Map).cast<String, Object?>();
          if (!await storeCert(ReconcileScope.device, cert)) {
            devS = await anomaly(
              ReconcileScope.device,
              devS,
              'cert',
              force: true,
            );
            dev = dev.copy(
              state: dev.state == 'never_seen' ? 'anomaly_seen' : dev.state,
            );
          } else {
            devS = devS.copy(done: true);
            dev = dev.copy(state: 'done');
            newlyDone.add(ReconcileScope.device);
            progress = true;
          }
        case ScPending():
          if (dev.state != 'done') dev = dev.copy(state: 'pending_seen');
        case ScAnomaly(:final kind):
          devS = await anomaly(ReconcileScope.device, devS, kind);
          if (dev.state == 'never_seen' || dev.state == 'pending_seen') {
            dev = dev.copy(state: 'anomaly_seen');
          }
        case ScAbsent():
        case ScEmptyTail():
        case ScSupersede():
        case ScWaitManifest():
        case ScIgnored():
          break;
      }
    }

    // ---- 순회 상태 갱신 ------------------------------------------------------
    var restarts = (travMap['restarts'] as num?)?.toInt() ?? 0;
    var churn = (travMap['churn_total'] as num?)?.toInt() ?? 0;
    DateTime? waitAccountUntil;
    if (restartTrav) {
      restarts += 1;
      churn += 1;
      travMap = _closedTrav(travMap, restarts, churn, 'restart');
      if (restarts >= reconcileRestartLimit) {
        waitAccountUntil = now.add(churnBackoff(restarts));
      }
    } else if (closeTrav) {
      travMap = _closedTrav(travMap, restarts, churn, 'closed');
    } else if (normalEnd) {
      restarts = 0;
      travMap = _closedTrav(travMap, 0, churn, 'end');
    } else if (travMap.isNotEmpty) {
      travMap = {...travMap, 'restarts': restarts, 'churn_total': churn};
    }
    if (travMap.isNotEmpty) await rec.put(_run, a, 'cursor', travMap, now);

    // wait_account: restarts>=3 이면 설정, 정상 종료/완료면 해제 (V3-1).
    if (waitAccountUntil != null) {
      await rec.put(_run, a, 'wait:account', {
        'until_ms': waitAccountUntil.millisecondsSinceEpoch,
        'reason': 'churn',
      }, now);
    } else if (normalEnd) {
      await rec.put(_run, a, 'wait:account', {'until_ms': null}, now);
    }
    // 전송 성공 응답을 받았으므로 전송 실패 대기는 해제.
    await rec.put(_run, a, 'wait:any', {'until_ms': null}, now);

    // ---- scope/dev 영속 ------------------------------------------------------
    if (accountTargeted || acctDec != null) {
      await rec.put(_run, a, 'scope:account', acct.toJson(), now);
    }
    await rec.put(_run, a, 'scope:device', devS.toJson(), now);
    await rec.put(_run, a, 'dev', dev.toJson(), now);

    // ---- 면제 평가 (done:account 이후, 이번 tx 상태 기준) -----------------------
    if (exemptionReady(dev, accountDone: acct.done) && !devS.done) {
      dev = dev.copy(
        exempt: {
          'at_ms': now.millisecondsSinceEpoch,
          'absent_count': dev.absentCount,
          'rid_digest': campaignCanonicalDigest(dev.absentRids),
          'attempt_seq': a,
        },
      );
      await rec.put(_run, a, 'dev', dev.toJson(), now);
    }

    // ---- K 정착, cov, poll ------------------------------------------------------
    await rec.transition(_run, a, rid, KPhase.settled, now, digest: digest);
    await rec.setCurrentRequest(_run, a, null, now);
    // 응답 모양이 검증된(CommonOk) 경우에만 요약을 저장한다(비정상 값의 복사 금지).
    if (common is CommonOk && r['target_count'] is int) {
      await rec.put(_run, a, 'cov', {
        'target': r['target_count'],
        'covered': r['covered_count'],
        'approved': r['approved_exclusion_count'],
        'unresolved': r['unresolved_count'],
        'state': r['state'],
        'device_state': deviceBlock(r)?['state'],
        'at_ms': now.millisecondsSinceEpoch,
      }, now);
    }

    final runnable = runnableScopes(account: acct, device: devS, dev: dev);
    final termReady = terminalReached(
      accountDone: acct.done,
      deviceDone: devS.done,
      deviceExempted: dev.exempted,
    );

    if (traversalEnded || kr.deviceOnly) {
      // 순회가 끝났다: 진전 없으면 k+1, 있으면 0.
      final noAnomalyOrChurn = !(acctDec is ScAnomaly || devDec is ScAnomaly);
      pollK = (progress && noAnomalyOrChurn) ? 0 : pollK + 1;
      await rec.put(_run, a, 'poll', {
        'k': pollK,
        'last_traversal_end_ms': now.millisecondsSinceEpoch,
        'next_ms': now.add(pollDelay(pollK)).millisecondsSinceEpoch,
      }, now);
    } else {
      await rec.put(_run, a, 'poll', {
        'k': pollK,
        'last_traversal_end_ms': polls['last_traversal_end_ms'],
        'next_ms': now.millisecondsSinceEpoch,
      }, now);
    }

    // ---- terminal 계산은 마지막, 같은 tx --------------------------------------
    var terminal = false;
    if (termReady) {
      final certRow = await rec.get(_run, a, 'cert:account');
      final certId = (certRow?['certificate_id'] as String?) ?? accountCertId;
      if (certId == null) {
        throw const _Rollback('terminal_without_account_cert');
      }
      final ok = await store.markCompleteCertified(
        key,
        certificateId: certId,
        certificateVerified: true,
        owner: leaseToken,
        now: now,
        expectedAttemptSeq: a,
        executor: tx,
      );
      if (!ok) throw const _Rollback('terminal_cas');
      await rec.signalGc(now);
      terminal = true;
    } else if (uReleased) {
      // GC 신호는 terminal/경보/외부 반입에서만 (V2-4.1).
    }

    final stopped = {
      if (acct.stopped) ReconcileScope.account,
      if (devS.stopped) ReconcileScope.device,
    };
    return SettleOutcome(
      SettleKind.settled,
      done: newlyDone,
      terminal: terminal,
      stopped: stopped,
      allStopped: !terminal && runnable.isEmpty,
    );
  }

  // ---- 보조 --------------------------------------------------------------------

  String _digest(Map<String, Object?> r) => campaignCanonicalDigest(r);

  /// late 요약은 **검증된 짧은 scalar만** 채택한다(원문·임의 문자열 복사 금지).
  /// 최종 UTF-8 크기가 [reconcileLateMaxBytes]를 넘으면 bounded 진단으로 바꾼다.
  Map<String, Object?> _lateSummary(Map<String, Object?> r, DateTime now) {
    int? count(Object? v) =>
        (v is int && v >= 0 && v <= 9007199254740991) ? v : null;
    String? token(Object? v, {int max = 80}) =>
        (v is String &&
            v.isNotEmpty &&
            v.length <= max &&
            RegExp(r'^[A-Za-z0-9._:-]+$').hasMatch(v))
        ? v
        : null;
    const states = [
      'manifest_incomplete',
      'pending',
      'superseded_waiting',
      'complete',
    ];
    final cert = r['certificate'];
    final dev = r['device'];
    final out = <String, Object?>{
      'at_ms': now.millisecondsSinceEpoch,
      'digest': _digest(r),
      'state': states.contains(r['state']) ? r['state'] : null,
      'target': count(r['target_count']),
      'covered': count(r['covered_count']),
      'approved': count(r['approved_exclusion_count']),
      'unresolved': count(r['unresolved_count']),
      'device_state':
          (dev is Map &&
              (dev['state'] == 'pending' || dev['state'] == 'complete'))
          ? dev['state']
          : null,
      'certificate_id': cert is Map
          ? token(cert['certificate_id'], max: 36)
          : null,
      'cert_manifest_version': cert is Map
          ? token(cert['manifest_version'])
          : null,
    };
    if (utf8.encode(jsonEncode(out)).length > reconcileLateMaxBytes) {
      return {
        'at_ms': now.millisecondsSinceEpoch,
        'digest': out['digest'],
        'oversize': true,
      };
    }
    return out;
  }

  Future<void> _corrupt(
    RecStore rec,
    String reason,
    int k,
    int cur,
    DateTime now,
  ) => rec.put(_run, 0, 'corrupt', {
    'reason': reason,
    'k_attempt': k,
    'current_attempt': cur,
    'at_ms': now.millisecondsSinceEpoch,
  }, now);

  TravState _travOf(Map<String, Object?> m) => TravState(
    travId: (m['trav_id'] as String?) ?? '',
    consumedCursors: {
      for (final e in (m['consumed'] as List? ?? const [])) '$e',
    },
    pageNo: (m['page_no'] as num?)?.toInt() ?? 0,
    u0: (m['u0'] as num?)?.toInt() ?? 0,
    expectedPages: (m['e_pages'] as num?)?.toInt() ?? 1,
    firstTarget: (m['first_target'] as num?)?.toInt(),
    firstUnresolved: (m['first_unresolved'] as num?)?.toInt(),
  );

  Map<String, Object?> _closedTrav(
    Map<String, Object?> m,
    int restarts,
    int churn,
    String reason,
  ) => {
    'trav_id': m['trav_id'],
    'open': false,
    'next_cursor': null,
    'consumed': <String>[],
    'page_no': 0,
    'restarts': restarts,
    'churn_total': churn,
    'closed_reason': reason,
  };

  // ---- U: board edge 소비 (addendum v2 V2-3) ------------------------------------

  Future<void> _consumeBoardEdges(
    DatabaseExecutor tx,
    RecStore rec,
    int a,
    DateTime now,
  ) async {
    final all = await frozenAttempts(tx, key);
    final frozen = [
      for (final s in all)
        if (s <= a) s,
    ];
    if (frozen.isEmpty) return;
    final anchorRow = await rec.get(_run, 0, 'u_anchor');
    var c = (anchorRow?['consumed_board_attempt'] as num?)?.toInt();
    final unmet = await rec.get(_run, 0, 'unmet');
    final tuples = <Map<String, Object?>>[
      for (final e in (unmet?['tuples'] as List? ?? const []))
        (e as Map).cast<String, Object?>(),
    ];
    c ??= frozen.first;
    var changed = false;
    var prev = c;
    for (final q in frozen.where((s) => s > c!)) {
      final before = await _sourceRows(tx, prev);
      final after = await _sourceRows(tx, q);
      final afterKeys = {for (final e in after) e['source_key'] as String};
      for (final e in before) {
        if (afterKeys.contains(e['source_key'])) continue; // 대체는 dropped 아님
        final t = <String, Object?>{
          'source_report_key': e['source_key'],
          'content_revision': e['content_revision'],
          'raw_sha256': e['raw_sha'],
          'supplement_sha256': e['supp_sha'],
          'from_attempt': prev,
        };
        final dup = tuples.any(
          (x) =>
              x['source_report_key'] == t['source_report_key'] &&
              x['content_revision'] == t['content_revision'] &&
              x['raw_sha256'] == t['raw_sha256'] &&
              x['supplement_sha256'] == t['supplement_sha256'],
        );
        if (!dup) {
          tuples.add(t);
          changed = true;
        }
      }
      prev = q;
    }
    final last = frozen.last;
    if (changed) {
      await rec.put(_run, 0, 'unmet', {
        'tuples': tuples,
        'released': unmet?['released'] ?? const [],
      }, now);
    }
    if (anchorRow?['consumed_board_attempt'] != last) {
      await rec.put(_run, 0, 'u_anchor', {'consumed_board_attempt': last}, now);
    }
  }

  Future<List<Map<String, Object?>>> _sourceRows(
    DatabaseExecutor tx,
    int attempt,
  ) => tx.query(
    'campaign_attempt_source',
    where: 'run_key=? AND attempt_seq=?',
    whereArgs: [key.stableId, attempt],
  );

  Future<void> _releaseUnmet(
    RecStore rec,
    String certId,
    Object? targetSha,
    DateTime now,
  ) async {
    final unmet = await rec.get(_run, 0, 'unmet');
    final tuples = (unmet?['tuples'] as List? ?? const []);
    if (tuples.isEmpty) return;
    await rec.put(_run, 0, 'unmet', {
      'tuples': const <Object?>[],
      'released': [
        ...(unmet?['released'] as List? ?? const []),
        {
          'certificate_id': certId,
          'target_sha256': targetSha,
          'count': tuples.length,
          'at_ms': now.millisecondsSinceEpoch,
        },
      ],
    }, now);
  }
}
