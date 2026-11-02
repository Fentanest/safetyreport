// Dart 실행기: withUnit / withWrite / repairDelivery (정본 §4.4, §7).
//
// 종료는 항상 "실제 Future의 settled"에 연결한다. 외부 timeout wrapper의 반환은
// 종료 증거가 아니다. 응답 유실 시 같은 requestId 재호출은 저장 결과만 돌려주고
// body/transaction을 두 번 실행하지 않는다.
library;

import 'dart:async';

import 'package:sqflite/sqflite.dart' show Transaction;

import '../../catchup/auth_fence_port.dart';
import '../../community_store.dart';
import 'control_ledger.dart';
import 'control_ports.dart';
import 'control_types.dart';

/// body에 전달되는 fence. DB incarnation은 immutable이다.
class UnitFence {
  UnitFence({required this.handle, required this.dbUuid, required this.scope});
  final String handle;
  final String dbUuid;
  final Object? scope;
}

/// native 종료 계열 응답 판정 (계약: `Busy`·`Stopped` 등 grant:false는 정상 **대기** 응답이지 성공이
/// 아니다). 종료가 **확인된** 코드만 성공이다. 참조 원장의 `Ok`는 `Ended`와 같다.
const _endedCodes = {'Ended', 'Ok', 'AlreadyFinished', 'Published'};
const _permitClosedCodes = {'Closed', 'Ok'};

bool endConfirmed(Res r) => _endedCodes.contains(r.status);
bool permitClosedConfirmed(Res r) => _permitClosedCodes.contains(r.status);

/// 종료 계열 호출 하나를 확인될 때까지 제한 재시도한다. 예외·미확인 응답(Busy 등)은 실패다.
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
    if (i + 1 < attempts) await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return last;
}

/// 입장 전 예외 뒤 handle을 끝내지 못했다: 소유자는 이 handle의 종료 의무를 아직 지고 있다.
/// 삼키지 않고 호출자에게 알린다(예약이 단일 driver 슬롯을 점유한 채 남을 수 있다).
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

/// 최초 실행권: 참조 원장은 FirstExecutionGrant, native 계약은 `grant:true`.
bool _first(Res r) => r.status == 'FirstExecutionGrant' || r.data['grant'] == true;

class ControlExecutor {
  ControlExecutor({
    required this.control,
    required this.newRequestId,
    this.classifyFailure,
  });

  final CampaignControlPort control;
  final String Function() newRequestId;

  /// 예외 → 'stopped' | 'failure'. 기본은 failure.
  final String Function(Object error)? classifyFailure;

  /// 같은 requestId는 isolate 안에서 single-flight (body 한 번).
  final Map<String, Future<Object?>> _flights = {};

  /// 유닛 실행. [children]은 body가 시작한 모든 child Future이며 finally에서 join한다.
  Future<UnitOutcome<T>> withUnit<T>({
    required String unit,
    required String dbUuid,
    required Object? scope,
    String? parent,
    required Future<T> Function(UnitFence fence, List<Future<Object?>> children) body,
  }) async {
    final reserve = await control.reserveUnit(
      requestId: newRequestId(),
      unit: unit,
      dbUuid: dbUuid,
      parentHandle: parent,
    );
    if (reserve.status != 'Granted' && reserve.status != 'Reserved') {
      return UnitOutcome.skipped(reserve.status);
    }
    return withReservedUnit(
      handle: reserve.data['handle'] as String,
      dbUuid: dbUuid,
      scope: scope,
      ownsReservation: true, // 이 호출이 만든 예약: 다른 실행이 같은 handle을 가질 수 없다
      body: body,
    );
  }

  /// 이미 Reserved인 handle(예: claim이 만든 driver)의 one-shot 입장 + 실행.
  Future<UnitOutcome<T>> withReservedUnit<T>({
    required String handle,
    required String dbUuid,
    required Object? scope,
    bool isDriver = false,
    bool ownsReservation = false,
    Object? classifyFailureOverride,
    required Future<T> Function(UnitFence fence, List<Future<Object?>> children) body,
  }) async {
    // 입장은 **같은 requestId**로 재시도한다(멱등): native가 처리하지 않았다면 이 호출이 최초 grant를
    // 받고, 처리했다면 저장 결과를 replayed로 돌려준다 — 이것이 "이 handle의 첫 입장 시도는 우리 것"이라는
    // 증거다. 입장 실패 code나 "이 호출이 body를 안 돌렸다"는 사실은 같은 handle의 원 실행이 없다는
    // 증거가 아니다(다른 호출이 Running/Fenced로 실행 중일 수 있다).
    final enterReq = newRequestId();
    Res? enter;
    Object? enterErr;
    var retried = false;
    for (var i = 0; i < 3; i++) {
      try {
        enter = await control.enterUnit(handle, enterReq);
        break;
      } catch (e) {
        enterErr = e;
        retried = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (enter == null) {
      // 입장 결과 불명. 이 호출이 **직접 만든** 예약만 End한다(우리 외에 그 handle을 아는 실행이 없다).
      // 받은(claimed) handle은 원 실행이 있을 수 있으므로 End하지 않고 의무를 보존한다.
      if (ownsReservation && await endNeverRun(handle)) throw enterErr!;
      throw UnitCleanupPending(handle, enterErr!);
    }
    if (!_first(enter)) {
      final replayed = enter.data['replayed'] == true || enter.data['replay'] == true;
      if (retried && replayed) {
        // 같은 requestId의 저장 결과: 앞선 시도가 native에서 처리됐고 grant는 우리에게 전달되지 않았다.
        // 이 handle에는 우리 body가 없다 → 소유가 입증된 미실행 입장이므로 끝낸다.
        if (await endNeverRun(handle)) return UnitOutcome.skipped('EnterLost', handle: handle);
        throw UnitCleanupPending(handle, 'enter_lost');
      }
      return UnitOutcome.skipped(enter.status, handle: handle); // 관찰만, body 0, End 없음
    }
    final children = <Future<Object?>>[];
    var outcome = 'incomplete';
    try {
      final v = await body(UnitFence(handle: handle, dbUuid: dbUuid, scope: scope), children);
      outcome = 'completed';
      return UnitOutcome.ran(v, handle: handle);
    } catch (e) {
      outcome = classifyFailure != null ? classifyFailure!(e) : 'failure';
      rethrow;
    } finally {
      // timeout을 종료로 바꾸지 않는다: 시작한 child를 실제로 기다린다.
      for (final c in children) {
        try {
          await c;
        } catch (_) {}
      }
      // 종료 호출이 예외로 끝나면 같은 handle로 재시도한다. 끝내 실패하면 숨기지 않는다.
      final closeError = await retryConfirmed(
        () => isDriver
            ? control.finishDriverWithoutPlanIfStillLive(
                handle, outcome, newRequestId(), dbUuid)
            : control.end(handle, newRequestId()),
        endConfirmed,
      );
      if (closeError != null) throw UnitCleanupPending(handle, closeError);
    }
  }

  /// body를 시작하지 않은 handle을 끝낸다. 같은 handle에 새 requestId로 몇 번 재시도하고, 성공
  /// (Ended/Ok)했는지를 돌려준다. Busy·예외는 성공이 아니다.
  Future<bool> endNeverRun(String handle, {int attempts = 3}) async =>
      await retryConfirmed(() => control.end(handle, newRequestId()), endConfirmed,
          attempts: attempts) ==
      null;

  /// 업무 쓰기. [action]은 실제 DB transaction을 시작해 그 Future를 돌려준다.
  /// Close는 그 Future의 실제 settled 뒤에만 한다.
  Future<UnitOutcome<T>> withWrite<T>(
    UnitFence fence,
    Future<T> Function() action,
  ) async {
    final begin = await control.beginWrite(fence.handle, newRequestId());
    if (begin.status != 'Granted') return UnitOutcome.skipped(begin.status);
    final permit = (begin.data['permit'] ?? begin.data['permitId']) as String;
    final Res enter;
    try {
      enter = await control.enterWrite(permit, newRequestId());
    } catch (e) {
      // 입장 호출이 예외로 끝났다: tx를 시작한 적이 없다. 아직 Granted라면 abandon으로 닫는다.
      // abandon이 확인되지 않으면(이미 InUse일 수 있음) InUse를 actualTxnEnd로 닫지 않는다 —
      // 그 permit의 실행이 없다/끝났다는 확인이 없으므로 의무를 보존하고 알린다.
      final err = await _abandonUnusedPermit(permit);
      if (err == null) rethrow;
      throw UnitCleanupPending(permit, err);
    }
    if (!_first(enter)) {
      // grant가 아닌 응답(AlreadyEntered/InUse/Closed 등)은 **기존 실행의 상태 관찰**이다. 실행권이
      // 없으므로 body는 0이고, permit은 닫지 않는다: InUse의 종료는 원 실행의 실제 Future가 끝난
      // 뒤 그 호출의 actualTxnEnd만 한다 (core §4.3).
      return UnitOutcome.skipped(enter.status);
    }
    // 동기 예외도 actual Future의 종료로 포착한다.
    final actual = Future<T>.sync(action);
    try {
      return UnitOutcome.ran(await actual);
    } finally {
      try {
        await actual.then<void>((_) {}, onError: (_) {});
      } catch (_) {}
      // 실제 tx Future가 끝났다: 종료 통지 의무는 확인될 때까지 재시도한다(Busy·예외는 성공 아님).
      final err = await retryConfirmed(
          () => control.actualTxnEnd(permit, newRequestId()), permitClosedConfirmed);
      if (err != null) throw UnitCleanupPending(permit, err);
    }
  }

  /// 실행한 적 없는 Granted permit을 abandon으로만 닫는다. null이면 확인된 성공이다.
  /// abandon이 거절(InvalidTransition 등)이면 InUse일 수 있으므로 다른 방법으로 닫지 않는다.
  Future<Object?> _abandonUnusedPermit(String permit) => retryConfirmed(
      () => control.abandonWrite(permit, newRequestId()), permitClosedConfirmed,
      attempts: 2);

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
    required Future<T> Function(Transaction tx) body,
  }) => withWrite<T>(fence, () => store.transaction<T>((tx) async {
    // native 실행 identity(UnitFence)·slice ticket·실제 DB incarnation은 같은 DB여야 한다 (R2-P2-E).
    if (ticket.dbUuid != fence.dbUuid) throw const AuthStale('db_mismatch');
    final actual = await store.meta('db_incarnation', tx);
    if (actual != fence.dbUuid) throw const AuthStale('db_mismatch');
    final stale = await authFence.checkInTx(tx, ticket);
    if (stale != null) throw AuthStale(stale); // 전체 rollback
    return body(tx);
  }));

  /// 같은 requestId의 body 전체 single-flight.
  Future<T> singleFlight<T>(String requestId, Future<T> Function() body) {
    final existing = _flights[requestId];
    if (existing != null) return existing as Future<T>;
    final f = body();
    _flights[requestId] = f;
    return f;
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
        input: {'epoch': epoch, 'seq': seq, 'intent': begin.data['intent_id'], 'uuid': uuid},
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
