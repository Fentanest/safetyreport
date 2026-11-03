// Dart 실행기: withUnit / withWrite / repairDelivery (정본 §4.4, §7).
//
// 소유·관찰 규칙(Astra reports/m1f-ownership-rule-astra.md): End/Close/abandon은 engine 단위
// [OwnershipBroker]가 발급한 증거(예약 capability·미실행 봉인 proof·actual Future 종료 proof)가 있는
// 호출만 발행한다. 응답을 받은 호출이 그 resource의 실행 소유자라는 뜻이 아니다. 종료는 항상 "자기 실제
// Future의 settled"에 연결하고, 종료 확인은 method별 exact code(end=Ended, actualTxnEnd=Closed …)만 인정한다.
library;

import 'dart:async';


import '../../catchup/auth_fence_port.dart';
import '../../auth/auth_commit_fence.dart' as core;
import '../../community_store.dart';
import 'control_ledger.dart';
import 'control_ports.dart';
import 'control_types.dart';
import 'ownership.dart';

/// body에 전달되는 fence. DB incarnation은 immutable이다.
class UnitFence {
  UnitFence({required this.handle, required this.dbUuid, required this.scope});
  final String handle;
  final String dbUuid;
  final Object? scope;
}

/// method별 종료 확인 (규칙 §6). 전역 성공 집합을 쓰지 않는다.
bool confirmEnded(Res r) =>
    r.status == 'Ended'; // end · finishDriverWithoutPlan
bool confirmClosed(Res r) =>
    r.status == 'Closed'; // actualTxnEnd · closeProtected · abandonWrite

/// finishDriverWithPlan의 종료 확인: Published, 또는 r3 ScheduleWait(ended:true, capacityWait:true).
bool confirmPlanFinish(Res r) =>
    r.status == 'Published' ||
    (r.status == 'ScheduleWait' &&
        r.data['ended'] == true &&
        r.data['capacityWait'] == true);

/// 자기 종료 호출 하나를 확인될 때까지 제한 재시도한다. 예외·미확인 응답(Busy 등)은 실패다.
/// 성공이면 null, 아니면 마지막 사유를 돌려준다(숨기지 않는다).
Future<Object?> retryConfirmed(
  Future<Res> Function() call,
  bool Function(Res) confirmed, {
  int attempts = 3,
}) async {
  Object? last = 'unconfirmed';
  for (var i = 0; i < attempts; i++) {
    try {
      final r = await call();
      if (confirmed(r)) return null;
      last = 'unconfirmed:${r.status}';
    } catch (e) {
      last = e;
    }
    if (i + 1 < attempts) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }
  return last;
}

/// 소유한 종료 의무를 확인하지 못했다(OwnedCleanupPending): 숨기지 않고 알린다. 원 owner의 기록은
/// broker에 남아 있다.
class UnitCleanupPending implements Exception {
  const UnitCleanupPending(this.handle, this.cause);
  final String handle;
  final Object cause;
  @override
  String toString() => 'UnitCleanupPending($handle, $cause)';
}

class UnitOutcome<T> {
  UnitOutcome.ran(this.value, {this.handle}) : grant = 'FirstExecutionGrant';
  UnitOutcome.skipped(this.grant, {this.handle}) : value = null;
  final T? value;
  final String grant;

  /// 이 실행의 유닛 handle (Ended여도 결과 기록(recordUnitOutcome)에 쓴다).
  final String? handle;
  bool get didRun => grant == 'FirstExecutionGrant';
}

class ControlExecutor {
  ControlExecutor({
    required this.control,
    required this.newRequestId,
    this.classifyFailure,
    OwnershipBroker? broker,
  }) : broker = broker ?? OwnershipBroker.engine;

  final CampaignControlPort control;
  final String Function() newRequestId;
  final OwnershipBroker broker;

  /// 예외 → 'stopped' | 'failure'. 기본은 failure.
  final String Function(Object error)? classifyFailure;

  /// 유닛 실행. [children]은 body가 시작한 모든 child Future이며 finally에서 join한다.
  /// [parent]는 같은 engine의 Running driver handle(native 계약 r3 필수).
  Future<UnitOutcome<T>> withUnit<T>({
    required String unit,
    required String dbUuid,
    required Object? scope,
    String? parent,
    WorkerSession? session,
    required Future<T> Function(UnitFence fence, List<Future<Object?>> children)
    body,
  }) async {
    final reserveReq = broker.registerAllocationRequest(newRequestId());
    final reserve = await control.reserveUnit(
      requestId: reserveReq,
      unit: unit,
      dbUuid: dbUuid,
      parentHandle: parent,
    );
    // allocation 결과(Reserved, grant:false)만 예약 소유다. 그 밖은 관찰이다.
    if (reserve.status != 'Reserved' && reserve.status != 'Granted') {
      return UnitOutcome.skipped(reserve.status);
    }
    final handle = reserve.data['handle'] as String;
    // 자기 요청의 allocation 결과만 예약 소유다(남의 receipt replay로 capability를 만들지 않는다).
    final op =
        broker.ownsAllocation(
          reserveReq,
          replayed: reserve.data['replayed'] == true,
        )
        ? broker.adoptReservation(
            handle,
            dbUuid,
            OpKind.unit,
            parent: parent == null ? null : broker.active(parent),
          )
        : null;
    if (op == null) return UnitOutcome.skipped('Observer', handle: handle);
    return withReservedUnit(
      handle: handle,
      dbUuid: dbUuid,
      scope: scope,
      reserved: op,
      session: session,
      body: body,
    );
  }

  /// 이미 Reserved인 handle의 one-shot 입장 + 실행.
  /// [reserved]는 이 논리 연산이 **직접 만든** 예약([OwnershipBroker.adoptReservation])일 때만 준다.
  /// 없으면 받은(claimed) handle이며 소유 증거 없이 입장 시도만 한다.
  Future<UnitOutcome<T>> withReservedUnit<T>({
    required String handle,
    required String dbUuid,
    required Object? scope,
    bool isDriver = false,
    OperationRecord? reserved,
    WorkerSession? session,
    required Future<T> Function(UnitFence fence, List<Future<Object?>> children)
    body,
    Future<T> Function(T value)? finalizeDriver,
  }) async {
    final op =
        reserved ??
        broker.adoptClaim(
          handle,
          dbUuid,
          isDriver ? OpKind.driver : OpKind.unit,
        );
    if (op == null) {
      // 같은 handle에 활성 owner가 있다: 이 호출은 관찰자다. 입장도 End도 하지 않는다.
      session?.unownedClaimRefs += 0;
      return UnitOutcome.skipped('Observer', handle: handle);
    }
    if (op.enterRequestId != null || op.startLatch != StartLatch.neverStarted) {
      return UnitOutcome.skipped('Observer', handle: handle);
    }
    broker.trackOwned(session, op);
    // 입장은 고정 requestId로 재시도한다(동일 인자). 처리 전 실패면 이 호출이 최초 grant를 받고,
    // 처리된 뒤 응답만 잃었다면 같은 요청의 재생이 돌아온다(N4).
    final enterReq = newRequestId();
    op.enterRequestId = enterReq;
    op.phase = OpPhase.awaitEnter;
    Res? enter;
    Object? enterErr;
    for (var i = 0; i < 3; i++) {
      try {
        enter = await control.enterUnit(handle, enterReq);
        break;
      } catch (e) {
        enterErr = e;
        op.uncertainEnter = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (enter == null) return _unknownEnter<T>(op, isDriver, enterErr!);
    switch (broker.classifyEnter(op, enter)) {
      case EnterKind.fresh:
        if (!broker.tryStart(op)) {
          broker.releaseObserver(op);
          return UnitOutcome.skipped('Observer', handle: handle);
        }
        break;
      case EnterKind.ownedLostGrantNoBody:
        final proof = broker.neverStartedProof(op)!;
        final err = await _abortUnusedUnit(op, proof, isDriver);
        if (err != null) throw UnitCleanupPending(handle, err);
        return UnitOutcome.skipped('EnterLost', handle: handle);
      case EnterKind.joinOriginal:
      case EnterKind.observed:
      case EnterKind.unknown:
        // 관찰·거절·모순: 어떤 End/Close 권한도 만들지 않는다. 우리가 시작한 것은 없다.
        broker.releaseObserver(op);
        return UnitOutcome.skipped(enter.status, handle: handle);
    }
    // ---- 최초 grant를 받은 소유자: body를 추적 실행하고, 실제로 끝난 뒤에만 정리한다 ----
    final children = op.children;
    var outcome = 'incomplete';
    Object? bodyError;
    StackTrace? bodyStack;
    T? value;
    final slot = Completer<void>();
    op.actual = slot.future; // action 호출 전에 등록 (등록 전 틈 없음)
    await broker.runWork<void>(op, () async {
      try {
        value = await Future<T>.sync(
          () => body(
            UnitFence(handle: handle, dbUuid: dbUuid, scope: scope),
            children,
          ),
        );
        outcome = 'completed';
      } catch (e, st) {
        outcome = classifyFailure != null ? classifyFailure!(e) : 'failure';
        bodyError = e;
        bodyStack = st;
      }
      // timeout을 종료로 바꾸지 않는다: 시작한 child를 실제로 기다린다.
      for (final c in children) {
        try {
          await c;
        } catch (_) {}
      }
      slot.complete();
    });
    if (bodyError == null &&
        finalizeDriver != null &&
        broker.actualChildrenClosed(op)) {
      try {
        value = await finalizeDriver(value as T);
      } catch (e, st) {
        bodyError = e;
        bodyStack = st;
        outcome = 'failure';
      }
    }
    broker.quiescent(op);
    Future<bool> cleanup() async {
      if (!broker.actualChildrenClosed(op)) return false;
      if (isDriver && op.terminalByPlan) return true; // 최종 계획이 이미 driver를 종료했다
      // driver는 업무 phase가 모두 닫혔다는 proof가 있어야 종료 RPC를 보낸다.
      final proof = isDriver ? broker.quiescentDriverProof(op) : null;
      if (isDriver && proof == null) return false;
      return await retryConfirmed(
            () => isDriver
                ? control.finishDriverWithoutPlanIfStillLive(
                    handle,
                    outcome,
                    newRequestId(),
                    dbUuid,
                    proof: proof,
                  )
                : control.end(handle, newRequestId()),
            confirmEnded,
          ) ==
          null;
    }

    if (!await cleanup()) {
      op.cleanup = cleanup;
      broker.markCleanupPending(op, 'end_unconfirmed');
      throw UnitCleanupPending(handle, 'end_unconfirmed');
    }
    broker.markClosed(op);
    if (bodyError != null) Error.throwWithStackTrace(bodyError!, bodyStack!);
    return UnitOutcome.ran(value as T, handle: handle);
  }

  /// 입장 결과 불명(모든 재시도 예외). 직접 만든 예약이면 독점 봉인 뒤 자기 미실행 정리만 한다.
  /// 받은(claimed) handle은 End하지 않고 의무를 보존한다(소유 증거 없음).
  Future<UnitOutcome<T>> _unknownEnter<T>(
    OperationRecord op,
    bool isDriver,
    Object err,
  ) async {
    final handle = op.resourceId!;
    final proof = broker.sealUnusedReservation(op);
    if (proof == null) {
      broker.releaseObserver(op);
      throw UnitCleanupPending(handle, err);
    }
    final cleanupErr = await _abortUnusedUnit(op, proof, isDriver);
    if (cleanupErr != null) throw UnitCleanupPending(handle, cleanupErr);
    throw err;
  }

  /// 자기 미사용 예약/미실행 입장의 정리. child는 End, driver는 finishWithoutPlan. null이면 확인된 성공.
  Future<Object?> _abortUnusedUnit(
    OperationRecord op,
    NeverStartedOwnedProof proof,
    bool isDriver,
  ) async {
    final handle = op.resourceId!;
    Future<bool> cleanup() async =>
        await retryConfirmed(
          () => isDriver
              ? control.finishDriverWithoutPlanIfStillLive(
                  handle,
                  'incomplete',
                  newRequestId(),
                  op.dbUuid,
                  proof: proof,
                )
              : control.end(handle, newRequestId()),
          confirmEnded,
        ) ==
        null;
    if (await cleanup()) {
      broker.markClosed(op);
      return null;
    }
    op.cleanup = cleanup;
    broker.markCleanupPending(op, 'unused_end_unconfirmed');
    return 'unused_end_unconfirmed';
  }

  /// 업무 쓰기. [action]은 실제 DB transaction을 시작해 그 Future를 돌려준다.
  /// Close는 그 Future의 실제 settled 뒤에만 한다. fence.handle은 이 호출의 Running owner unit이어야 한다.
  Future<UnitOutcome<T>> withWrite<T>(
    UnitFence fence,
    Future<T> Function() action,
  ) async {
    final parent = broker.active(fence.handle);
    if (parent == null ||
        !parent.isOwner ||
        parent.startLatch != StartLatch.started) {
      return UnitOutcome.skipped('NoOwner'); // 소유 증거 없는 호출은 permit을 만들지 않는다
    }
    final beginReq = broker.registerAllocationRequest(newRequestId());
    final begin = await control.beginWrite(fence.handle, beginReq);
    if (begin.status != 'Granted' || begin.data['grant'] == true) {
      return UnitOutcome.skipped(begin.status);
    }
    final permit = (begin.data['permit'] ?? begin.data['permitId']) as String;
    final op =
        broker.ownsAllocation(
          beginReq,
          replayed: begin.data['replayed'] == true,
        )
        ? broker.adoptReservation(
            permit,
            fence.dbUuid,
            OpKind.write,
            parent: parent,
          )
        : null;
    if (op == null) {
      // 같은 permit의 활성 owner가 이미 있다(begin 재생 관찰): 두 번째 owner를 만들지 않는다.
      return UnitOutcome.skipped('Observer');
    }
    final enterReq = newRequestId();
    op.enterRequestId = enterReq;
    op.phase = OpPhase.awaitEnter;
    Res? enter;
    Object? enterErr;
    for (var i = 0; i < 3; i++) {
      try {
        enter = await control.enterWrite(permit, enterReq);
        break;
      } catch (e) {
        enterErr = e;
        op.uncertainEnter = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (enter == null) {
      // 입장 결과 불명: 자기 미사용 예약이면 봉인한 뒤 abandon만 시도한다. 실패해도 InUse일 수
      // 있으므로 actualTxnEnd로 넘어가지 않고 의무를 보존한다.
      final proof = broker.sealUnusedReservation(op);
      if (proof == null) {
        broker.releaseObserver(op);
        throw UnitCleanupPending(permit, enterErr!);
      }
      Future<bool> abandon() async =>
          await retryConfirmed(
            () => control.abandonWrite(permit, newRequestId()),
            confirmClosed,
            attempts: 2,
          ) ==
          null;
      if (await abandon()) {
        broker.markClosed(op);
        throw enterErr!;
      }
      op.cleanup = abandon;
      broker.markCleanupPending(op, 'abandon_unconfirmed');
      throw UnitCleanupPending(permit, 'abandon_unconfirmed');
    }
    switch (broker.classifyEnter(op, enter)) {
      case EnterKind.fresh:
        if (!broker.tryStart(op)) {
          broker.releaseObserver(op);
          return UnitOutcome.skipped('Observer');
        }
        break;
      case EnterKind.ownedLostGrantNoBody:
        Future<bool> close() async =>
            await retryConfirmed(
              () => control.actualTxnEnd(permit, newRequestId()),
              confirmClosed,
            ) ==
            null;
        if (!await close()) {
          op.cleanup = close;
          broker.markCleanupPending(op, 'unused_close_unconfirmed');
          throw UnitCleanupPending(permit, 'unused_close_unconfirmed');
        }
        broker.markClosed(op);
        return UnitOutcome.skipped('EnterLost');
      case EnterKind.joinOriginal:
      case EnterKind.observed:
      case EnterKind.unknown:
        // 기존 실행의 상태 관찰이다. permit을 닫지 않는다 (core §4.3).
        broker.releaseObserver(op);
        return UnitOutcome.skipped(enter.status);
    }
    // 최초 grant: 자기 actual Future를 등록한 뒤 실행한다.
    final slot = Completer<void>();
    op.actual = slot.future;
    final actual = Future<T>.sync(action);
    try {
      return UnitOutcome.ran(await actual);
    } finally {
      try {
        await actual.then<void>((_) {}, onError: (_) {});
      } catch (_) {}
      slot.complete();
      broker.quiescent(op);
      Future<bool> close() async =>
          await retryConfirmed(
            () => control.actualTxnEnd(permit, newRequestId()),
            confirmClosed,
          ) ==
          null;
      if (!await close()) {
        op.cleanup = close;
        broker.markCleanupPending(op, 'close_unconfirmed');
        // ignore: control_flow_in_finally
        throw UnitCleanupPending(permit, 'close_unconfirmed');
      }
      broker.markClosed(op);
    }
  }

  /// 공통 인증 세대 계약 §4 `withAuthWrite`: native permit(실행권)이 **바깥**, community writer tx 안의
  /// SQL 검증(`checkInTx`)이 **안쪽**이다. permit은 인증 승인이 아니며 인증 세대를 native에 복제하지
  /// 않는다. 인증 불일치는 tx 전체 rollback이고, 그래도 `actualTxnEnd`는 실제 settled 뒤 수행한다
  /// (종료 제어는 옛 ticket이 무효여도 원 permit identity로 수행되며 쓰기 권한을 되살리지 않는다).
  /// [body]는 같은 executor의 SQL만 사용한다 (외부 세션·HTTP·MethodChannel·중첩 tx 금지).
  Future<UnitOutcome<T>> withAuthWrite<T>({
    required UnitFence fence,
    required CommunityStore store,
    required AuthFencePort authFence,
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> body,
  }) async {
    final session = UnitAuthSession.current;
    final owner = broker.active(fence.handle);
    if (session == null ||
        !identical(session.ticket, ticket) ||
        !identical(session.execution, execution) ||
        !identical(core.AuthExecutionContext.current, execution) ||
        execution.identity.handle != fence.handle ||
        execution.identity.dbUuid != fence.dbUuid ||
        ticket.dbUuid != fence.dbUuid ||
        owner == null ||
        !owner.isOwner ||
        owner.startLatch != StartLatch.started) {
      AuthSqlInvocation.deny(const AuthStale('unit_execution_required'));
    }
    // Core owns the only permit and writer transaction. No outer withWrite or
    // nested store.transaction surrounds this callback.
    final result = await session.write<T>((tx, wc) async {
      await authFence.checkInTx(tx, ticket, wc);
      if (await store.meta('db_incarnation', tx) != fence.dbUuid) {
        AuthSqlInvocation.deny(const AuthStale('db_mismatch'));
      }
      return body(tx, wc);
    });
    return UnitOutcome.ran(result, handle: fence.handle);
  }
}

/// §7 repairOne: 동일 intent의 동일 UUID/unique/abs_due로만 적용한다.
Future<Res> repairDelivery({
  required CampaignControlLedger ledger,
  required CampaignWorkPort wm,
  required String epoch,
  required int seq,
  required String Function() newRequestId,
  required int Function() wallMs,
}) async {
  final begin = await ledger.beginApply(epoch, seq, newRequestId());
  if (begin.status != 'ApplyGrant') return begin;
  final uuid = begin.data['request_uuid'] as String;
  final unique = begin.data['unique_name'] as String;
  final absDue = begin.data['abs_due_ms'] as int?;
  WorkObs obs;
  try {
    obs = await wm.getWorkInfo(uuid);
  } catch (_) {
    obs = WorkObs.queryFailed; // 조회 실패는 "없음"이 아니다
  }
  if (obs == WorkObs.absent) {
    try {
      await wm.enqueueKeep(
        requestUuid: uuid,
        uniqueName: unique,
        delayMs: absDue == null ? 0 : (absDue - wallMs()).clamp(0, 1 << 40),
        input: {
          'epoch': epoch,
          'seq': seq,
          'intent': begin.data['intent_id'],
          'uuid': uuid,
        },
      );
    } catch (_) {
      return ledger.recordApplyFailure(epoch, seq, newRequestId());
    }
    return ledger.recordApplied(epoch, seq, newRequestId());
  }
  final r = await ledger.reconcileObserved(epoch, seq, obs, newRequestId());
  if (r.status == 'EnqueueNeeded') {
    return ledger.recordApplyFailure(epoch, seq, newRequestId());
  }
  return r;
}
