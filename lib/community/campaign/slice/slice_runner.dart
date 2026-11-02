// M1f 앱 실행 주기 배선 (v7 Part A, 정본 Part B §7 의사코드).
//
// driver 하나가 여섯 유닛을 [M2, N, R, C.recv, C.local, G] 순서로 withUnit으로 실행하고,
// 실제 결과별 retry를 한 번만 저장한 뒤 소유자 due를 합성해 finishWithPlan으로 끝낸다.
// 유닛 본문(M1c lane·M1d reconcile/gc·M1e runDue/sweep·M2 run)은 소유 단위가 구현하며
// 이 파일은 SliceUnit 인터페이스로만 연결한다.
library;

import 'dart:async';

import '../../catchup/auth_fence_port.dart';
import '../control/control_channel.dart';
import '../control/control_executor.dart';
import '../control/control_plan.dart';
import '../control/control_types.dart';

/// 유닛 실행 결과(실제 slice 결과). 같은 outcomeId 재생은 카운터·시각을 올리지 않는다.
enum UnitResultKind { progress, yieldProgress, noProgress, waitExternal, blocked }

class UnitRunResult {
  const UnitRunResult(this.kind, {this.workIdentity = 'w0', this.outcomeId});
  final UnitResultKind kind;
  final String workIdentity;
  final String? outcomeId;
}

/// 공통 stop·scope 상실: 남은 유닛을 더 실행하지 않는다.
class StopOrLostScope implements Exception {
  const StopOrLostScope([this.reason = 'stop']);
  final String reason;
}

class SliceContext {
  SliceContext({
    required this.dbUuid,
    required this.sampleNowMs,
    required this.scope,
    this.executor,
    this.auth,
    this.networkAllowed,
  });

  /// 업로드용 gate·필수 버전 잠금·UploadPause를 지연 평가한다. 네트워크 유닛만 부른다.
  final Future<bool> Function()? networkAllowed;

  /// slice 입구에서 tx 밖으로 한 번 고정한 공통 인증 ticket (유닛 scope snapshot에 결합).
  final AuthTicket? auth;

  /// 유닛이 업무 쓰기를 `executor.withWrite(fence, …)`로 감싸는 데 쓴다.
  final ControlExecutor? executor;
  final String dbUuid;
  final int sampleNowMs;
  final Object? scope;
}

/// 여섯 유닛의 공통 형태.
abstract class SliceUnit {
  /// U-M2 | U-N | U-R | U-C.recv | U-C.local | U-G
  String get name;

  /// 이전 게이트(v2 §V2-4.2 C0~C11 등) 평가. false면 이번 slice에서 실행하지 않는다.
  Future<bool> gateAllows(SliceContext c);

  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence fence,
    List<Future<Object?>> children,
  );

  /// 읽기 전용 소유 due (같은 sampleNow). owner가 이미 적용한 하한을 낮추지 않는다.
  Future<OwnerDue> due(SliceContext c);

  /// 하한 키 `(db_uuid, unit, work_identity)`의 work_identity.
  String workIdentity(SliceContext c) => 'w0';
}

enum SliceStatus {
  ran,
  coalesced,
  waiting, // Recovering/Stopped/Suspended 등 typed wait
  unavailable,
}

class SliceResult {
  SliceResult(this.status, this.reason, this.trace, {this.plan});
  final SliceStatus status;
  final String reason;
  final List<String> trace; // 진입한 유닛 이름과 단계
  final PlanGoal? plan;
  @override
  String toString() => 'Slice($status,$reason,$trace)';
}

class CampaignSliceRunner {
  CampaignSliceRunner({
    required this.client,
    required this.units,
    required this.dbUuid,
    required this.wallMs,
    required this.newId,
    this.scope,
    this.constraintsDigest = 'c0',
    this.maxPlanTries = 3,
    this.authFence,
    this.sessionReader,
    this.networkAllowed,
    this.bootstrapDb,
    this.localDbUuid,
  }) : executor = ControlExecutor(control: client, newRequestId: newId);

  final CampaignControlClient client;
  final List<SliceUnit> units;
  final Future<String> Function() dbUuid;
  final int Function() wallMs;
  final String Function() newId;
  final Object? scope;
  final String constraintsDigest;
  final int maxPlanTries;
  final ControlExecutor executor;

  /// 공통 인증 세대(sol-m3a 서비스). 둘 다 주어지면 slice 입구에서 ticket을 고정한다.
  final AuthFencePort? authFence;
  final AuthSessionReader? sessionReader;
  final Future<bool> Function()? networkAllowed;

  /// bootstrap 전용: DB를 열어 검증하고 incarnation을 (없으면) 만든다. 정상 입장 경로에서는 부르지 않는다.
  final Future<String> Function()? bootstrapDb;

  /// 정상 경로의 읽기 전용 DB UUID. null이면 아직 식별되지 않음(생성하지 않는다).
  final Future<String?> Function()? localDbUuid;

  static const order = ['U-M2', 'U-N', 'U-R', 'U-C.recv', 'U-C.local', 'U-G'];

  /// 최초 부팅 bootstrap: capability로 DB UUID를 확인/생성하고 BootstrapDbVerified.
  /// body 권한이 없다. 이미 Ready면 아무것도 하지 않는다.
  Future<bool> bootstrapIfNeeded(Future<String> Function() openAndVerifyDb) async {
    final b = await client.beginBootstrap();
    final cap = b.data['capability'] as String?;
    if (cap == null) return true;
    final uuid = await openAndVerifyDb(); // 실제 DB Future/자원 종료 뒤에만 아래 호출
    final v = await client.bootstrapDbVerified(capability: cap, dbUuid: uuid);
    return v.code == 'Ready';
  }

  /// [claimedHandle]: WM ticket을 native가 engine 생성 전에 claim해 이미 Reserved인 driver.
  /// 없으면 foreground/주기 trigger로 입장한다.
  Future<SliceResult> runSlice(String trigger, {String? claimedHandle}) async {
    final trace = <String>[];
    ControlReply st;
    try {
      st = await client.status();
    } on ControlError catch (e) {
      return SliceResult(SliceStatus.unavailable, e.code, trace);
    }
    if (st.data['boundDbUuid'] == null) {
      // Recovering: bootstrap capability 흐름만 허용 (body 권한 없음). 끝난 뒤 별도로 입장한다.
      if (bootstrapDb == null) {
        return SliceResult(SliceStatus.waiting, 'Recovering', trace);
      }
      bool ready;
      try {
        ready = await bootstrapIfNeeded(bootstrapDb!);
      } on ControlError catch (e) {
        return SliceResult(SliceStatus.unavailable, e.code, trace);
      }
      trace.add('bootstrap:${ready ? 'ready' : 'not_ready'}');
      if (!ready) return SliceResult(SliceStatus.waiting, 'Recovering', trace);
      try {
        st = await client.status();
      } on ControlError catch (e) {
        return SliceResult(SliceStatus.unavailable, e.code, trace);
      }
      if (st.data['boundDbUuid'] == null) {
        return SliceResult(SliceStatus.waiting, 'Recovering', trace);
      }
    }
    String db;
    if (localDbUuid != null) {
      final local = await localDbUuid!();
      if (local == null) return SliceResult(SliceStatus.waiting, 'db_unidentified', trace);
      db = local;
      final bound = st.data['boundDbUuid'] as String?;
      if (bound != db) {
        // 로컬 DB와 바인딩이 다르다: 입장하지 않고, claim된 handle이 있으면 관찰만 보고한다.
        if (claimedHandle != null) {
          try {
            await client.dbResetObserved(claimedHandle, db);
          } on ControlError catch (_) {}
        }
        return SliceResult(SliceStatus.waiting, 'DbMismatch', trace);
      }
    } else {
      db = await dbUuid();
    }
    AuthTicket? ticket;
    if (authFence != null && sessionReader != null) {
      try {
        ticket = await authFence!.captureTicket(sessionReader!, scope: {'db': db});
      } on AuthUnavailable catch (e) {
        // 전환 중·세션 불일치·권한 공급 없음: 입장하지 않는다 (업무 쓰기 0).
        return SliceResult(SliceStatus.waiting, e.reason, trace);
      }
    }
    String driverHandle;
    if (claimedHandle != null) {
      driverHandle = claimedHandle;
    } else {
      ControlReply entry;
      try {
        entry = await client.enterOrCoalesceDriver(db);
      } on ControlError catch (e) {
        return SliceResult(SliceStatus.unavailable, e.code, trace);
      }
      if (entry.code == 'Coalesced') {
        return SliceResult(SliceStatus.coalesced, 'Coalesced', trace);
      }
      if (entry.code != 'Reserved') {
        return SliceResult(SliceStatus.waiting, entry.code, trace);
      }
      driverHandle = entry.data['handle'] as String;
    }
    SliceResult? result;
    final out = await executor.withReservedUnit<SliceResult>(
      handle: driverHandle,
      dbUuid: db,
      scope: scope,
      isDriver: true,
      classifyFailureOverride: null,
      body: (fence, children) async {
        result = await _body(trigger, driverHandle, db, trace, ticket);
        return result!;
      },
    );
    if (!out.didRun) {
      return SliceResult(SliceStatus.waiting, out.grant, trace);
    }
    // 종료 뒤: control outbox 적용만 (업무 DB 접근 없음).
    try {
      await client.repairPendingDeliveries(limit: 5);
    } catch (_) {}
    return out.value!;
  }

  Future<SliceResult> _body(
    String trigger,
    String driverHandle,
    String db,
    List<String> trace,
    AuthTicket? ticket,
  ) async {
    // 입구 복구: 기존 outbox 관찰/동일 절대 의도 repair. 현재 ticket은 이미 Claimed.
    try {
      await client.repairPendingDeliveries(limit: 5);
    } catch (_) {}
    final sampleNow = wallMs();
    final ctx = SliceContext(
        dbUuid: db,
        sampleNowMs: sampleNow,
        scope: scope,
        executor: executor,
        auth: ticket,
        networkAllowed: networkAllowed);
    final byName = {for (final u in units) u.name: u};
    var stopped = false;
    for (final name in order) {
      final unit = byName[name];
      if (unit == null) continue;
      if (stopped) break;
      bool allowed;
      try {
        allowed = await unit.gateAllows(ctx);
      } catch (_) {
        allowed = false;
      }
      if (!allowed) {
        trace.add('gate:$name:closed');
        continue;
      }
      // 입구 하한(유닛 입구와 최종 due 합성에 같은 값)
      final identity = unit.workIdentity(ctx);
      final bound = await _lowerBound(db, name, identity);
      if (bound != null && bound > sampleNow) {
        trace.add('gate:$name:backoff');
        continue;
      }
      final outcome = await executor.withUnit<UnitRunResult>(
        unit: name,
        dbUuid: db,
        scope: scope,
        parent: driverHandle,
        body: (fence, children) async {
          trace.add('run:$name');
          try {
            return await unit.run(ctx, fence, children);
          } on StopOrLostScope {
            stopped = true;
            trace.add('stop:$name');
            return const UnitRunResult(UnitResultKind.waitExternal);
          } catch (_) {
            // 유닛 실패는 다른 허용 유닛을 생략하지 않는다. 이 유닛의 NoProgress로 기록.
            trace.add('fail:$name');
            return UnitRunResult(UnitResultKind.noProgress,
                workIdentity: identity, outcomeId: newId()); // 순수 UUID (실패 종류는 UnitResultKind로만 구분)
          }
        },
      );
      if (!outcome.didRun) {
        if (outcome.grant == 'Stopped') stopped = true;
        continue;
      }
      final r = outcome.value!;
      final kind = switch (r.kind) {
        UnitResultKind.progress => 'Progress',
        UnitResultKind.yieldProgress => 'Yield',
        UnitResultKind.noProgress => 'NoProgress',
        UnitResultKind.waitExternal => 'WaitExternal', // 새 retry 없음, 하한 불감소
        UnitResultKind.blocked => 'Blocked',
      };
      if (outcome.handle != null) {
        try {
          await client.recordUnitOutcome(
            handle: outcome.handle!,
            workIdentity: identity, // 입구·최종 due와 같은 키
            outcomeId: r.outcomeId ?? newId(),
            outcome: kind,
            nowMs: wallMs(),
          );
        } on ControlError catch (e) {
          // 결과 기록 실패가 유닛 결과·종료 증거를 위장하지 않는다. 숨기지 않고 trace에 남긴다.
          trace.add('outcome_error:$name:${e.code}');
        }
      }
    }
    return _finishWithPlan(driverHandle, db, trace);
  }

  Future<int?> _lowerBound(String db, String unit, String identity) async {
    try {
      final r = await client.unitRetry(dbUuid: db, unit: unit, workIdentity: identity);
      return r.data['retryAtMs'] as int?;
    } on ControlError {
      return null;
    }
  }

  Future<SliceResult> _finishWithPlan(
    String driverHandle,
    String db,
    List<String> trace,
  ) async {
    ControlReply plan;
    try {
      plan = await client.acquirePlanner(driverHandle);
    } on ControlError catch (e) {
      return SliceResult(SliceStatus.waiting, 'planner:${e.code}', trace);
    }
    // native r1: acquirePlanner는 Granted(grant:false, plannerHandle, sampleRevision). grant:false는 실패가 아니다.
    if (plan.code != 'Granted' && plan.code != 'Ready') {
      return SliceResult(SliceStatus.waiting, 'planner:${plan.code}', trace);
    }
    try {
      for (var attempt = 1; attempt <= maxPlanTries; attempt++) {
        final sample = plan.data['sampleRevision'] as int;
        final now0 = wallMs();
        final ctx = SliceContext(dbUuid: db, sampleNowMs: now0, scope: scope);
        final dues = <OwnerDue>[];
        for (final u in units) {
          try {
            var d = await u.due(ctx);
            // owner 하한(unit_retry)을 입구와 같은 값으로 합성한다.
            final bound = await _lowerBound(db, u.name, u.workIdentity(ctx));
            if (d.kind == 'runnable' && bound != null && d.atMs! < bound) {
              d = OwnerDue.runnableAt(bound);
            }
            dues.add(d);
          } catch (_) {
            // 조회 실패는 empty가 아니다: 이 유닛 값 없이 확정하지 않고 재평가를 남긴다.
            await client.finishDriverWithoutPlan(driverHandle, 'failed');
            return SliceResult(SliceStatus.waiting, 'due_unknown', trace);
          }
        }
        final goal = aggregateOwnerDue(dues, now0, constraintsDigest: constraintsDigest);
        final fin = await client.finishDriverWithPlan(
          handle: driverHandle,
          dbUuid: db,
          semantic: goal.semantic,
          absDueMs: goal.absDueMs,
          sampleNowMs: now0,
          sampleRevision: sample,
        );
        // native: 계획 저장 + driver 종료 성공은 `Published`(참조 대역의 옛 Ended도 허용).
        if (fin.code == 'Published' || fin.code == 'Ended') {
          return SliceResult(SliceStatus.ran, 'Ended', trace, plan: goal);
        }
        if (fin.code == 'RetryPlan') {
          plan = await client.acquirePlanner(driverHandle);
          continue;
        }
        return SliceResult(SliceStatus.waiting, 'finish:${fin.code}', trace);
      }
      // 3회 소진: 실제 업무 오류로 세지 않고 고정 재평가 경로로 넘긴다.
      await client.finishDriverWithoutPlan(driverHandle, 'yield');
      return SliceResult(SliceStatus.ran, 'plan_exhausted', trace);
    } finally {
      try {
        await client.releasePlanner(driverHandle);
      } catch (_) {}
    }
  }
}
