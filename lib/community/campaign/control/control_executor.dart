// Original-owner executor for retained common control. Requests live as typed
// objects until their own ACK; actual work and cleanup have separate lifetimes.
library;

import 'dart:async';
import '../../auth/authorized_sql.dart';
import '../../auth/auth_commit_fence.dart' as core;
import '../../community_store.dart';
import 'control_channel.dart';
import 'control_types.dart';
import 'control_v2_transport.dart';
import 'ownership.dart';
import '../../diagnostics/runtime_diagnostics.dart';

class UnitFence {
  UnitFence({required this.handle, required this.dbUuid, required this.scope});
  final String handle, dbUuid;
  final Object? scope;
}

bool confirmEnded(Res result) => result.status == 'Ended';
bool confirmClosed(Res result) => result.status == 'Closed';

/// Retry a transport operation supplied by its owner. Callers must capture one
/// typed intent outside this closure; retry never constructs a new request ID.
Future<Object?> retryConfirmed(
  Future<Res> Function() call,
  bool Function(Res) confirmed, {
  int attempts = 3,
}) async {
  Object last = 'unconfirmed';
  for (var n = 0; n < attempts; n++) {
    try {
      final reply = await call();
      if (confirmed(reply)) return null;
      return 'unconfirmed:${reply.status}';
    } catch (error) {
      last = error;
    }
  }
  return last;
}

class UnitCleanupPending implements Exception {
  const UnitCleanupPending(this.handle, this.cause, {this.primaryCause});
  final String handle;
  final Object cause;

  /// The original body/fence failure is retained alongside the cleanup duty.
  final Object? primaryCause;
  @override
  String toString() => 'UnitCleanupPending';
}

class UnitOutcome<T> {
  UnitOutcome.ran(this.value, {this.handle}) : grant = 'FirstExecutionGrant';
  UnitOutcome.skipped(this.grant, {this.handle}) : value = null;
  final T? value;
  final String grant;
  final String? handle;
  bool get didRun => grant == 'FirstExecutionGrant';
}

class ControlExecutor {
  ControlExecutor({
    required this.control,
    required this.newRequestId,
    this.classifyFailure,
    OwnershipBroker? broker,
    this.consumerOwner,
  }) : broker = broker ?? control.broker;
  final CampaignControlClient control;
  final String Function() newRequestId;
  final String Function(Object)? classifyFailure;
  final OwnershipBroker broker;

  /// D221 (RECOVERY-PLAN v2 §1.2-5, Sol §5.1): the consumer every driver/unit allocation of this executor is
  /// made for. Only the control-only recovery continuation passes it — native's recovery consumer, which
  /// ControlRecoveryGate requires for the restricted entry. Null (every other caller): a fresh nonce per
  /// allocation, as before.
  final String? consumerOwner;

  Future<UnitOutcome<T>> withDriver<T>({
    required String dbUuid,
    Object? scope,
    WorkerSession? session,
    required Future<T> Function(UnitFence, List<Future<Object?>>) body,
  }) => _allocate(
    unit: null,
    dbUuid: dbUuid,
    scope: scope,
    session: session,
    body: body,
  );

  Future<UnitOutcome<T>> withUnit<T>({
    required String unit,
    required String dbUuid,
    required Object? scope,
    String? parent,
    WorkerSession? session,
    required Future<T> Function(UnitFence, List<Future<Object?>>) body,
  }) {
    final owner = broker.active(parent);
    if (owner == null ||
        owner.kind != OpKind.driver ||
        !owner.isOwner ||
        owner.startLatch != StartLatch.started ||
        owner.pendingWork == 0 ||
        owner.admissionsSealed) {
      throw ControlError('Invalid', 'parent_required');
    }
    return _allocate(
      unit: unit,
      dbUuid: dbUuid,
      scope: scope,
      parent: owner,
      session: session,
      body: body,
    );
  }

  Future<UnitOutcome<T>> _allocate<T>({
    required String? unit,
    required String dbUuid,
    required Object? scope,
    OperationRecord? parent,
    WorkerSession? session,
    required Future<T> Function(UnitFence, List<Future<Object?>>) body,
  }) async {
    await control.transport.retryPendingRequests();
    await control.status();
    final consumer = consumerOwner ?? controlV2NewNonce();
    OperationRecord? owner;
    var abandoned = false;
    final intent = control.request(
      method: unit == null ? 'enterOrCoalesceDriver' : 'reserveUnit',
      payload: unit == null
          ? {'dbUuid': dbUuid}
          : {
              'dbUuid': dbUuid,
              'unit': unit,
              'parentHandle': parent!.resourceId,
              'covered': true,
            },
      consumerOwner: consumer,
      onCancelled: (_) {
        abandoned = true;
        final op = owner;
        if (op != null) broker.markCleanupPending(op, 'allocation_cancelled');
      },
      consume: (request, reply) {
        if (reply.code != 'Reserved') return ControlConsumption.observed;
        owner ??= broker.adoptReservation(
          reply.data['handle'] as String,
          dbUuid,
          unit == null ? OpKind.driver : OpKind.unit,
          parent: parent,
          consumerOwner: consumer,
        );
        final op = owner;
        if (op == null || op.consumerOwner != consumer) {
          throw StateError('allocation_consumer_mismatch');
        }
        op.allocationIntent = request;
        // Register the original unused-reservation cleanup before ACK.
        op.cleanup = () => closeParticipant(op, 'yield');
        if (abandoned) {
          broker.markCleanupPending(op, 'allocation_reply_unconfirmed');
        }
        return ControlConsumption.reservationOwned;
      },
    );
    ControlReply reply;
    try {
      reply = await control.execute(intent);
    } catch (error) {
      abandoned = true;
      final op = owner;
      if (op != null) broker.markCleanupPending(op, error);
      rethrow;
    }
    if (owner == null) return UnitOutcome.skipped(reply.code);
    return withReservedUnit(
      handle: owner!.resourceId!,
      dbUuid: dbUuid,
      scope: scope,
      isDriver: unit == null,
      reserved: owner,
      session: session,
      body: body,
    );
  }

  Future<UnitOutcome<T>> withReservedUnit<T>({
    required String handle,
    required String dbUuid,
    required Object? scope,
    bool isDriver = false,
    OperationRecord? reserved,
    WorkerSession? session,
    required Future<T> Function(UnitFence, List<Future<Object?>>) body,
    Future<T> Function(T)? finalizeDriver,
  }) async {
    final diagnosticRun = RuntimeDiagnostics.failureRun();
    void report(RuntimeDiagFailureStage stage, Object error, StackTrace stack) {
      RuntimeDiagnostics.failureLocation(
        stage,
        error,
        stack,
        run: diagnosticRun,
      );
    }

    final op = reserved;
    if (op == null ||
        !identical(broker.active(handle), op) ||
        op.consumerOwner == null ||
        op.enterIntent != null ||
        op.closed) {
      return UnitOutcome.skipped('Observer', handle: handle);
    }
    broker.trackOwned(session, op);
    final actual = Completer<void>();
    Future<void>? registered;
    var start = false, abandoned = false;
    op.phase = OpPhase.awaitEnter;
    final intent = control.request(
      method: 'enterUnit',
      payload: {'handle': handle},
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) {
        abandoned = true;
        broker.trySuppress(op);
        broker.markCleanupPending(op, 'enter_cancelled');
      },
      consume: (request, reply) {
        if (reply.code == 'Running' &&
            reply.grant &&
            !reply.replayed &&
            !abandoned) {
          if (op.admissionsSealed || broker.admissionsSealed) {
            broker.trySuppress(op);
            return ControlConsumption.replaySuppressed;
          }
          // Own the original lifetime before ACK; defer business-start CAS until
          // immediately before body invocation, so orderly sealing can win.
          start = true;
          op.actual = actual.future;
          registered = broker.runWork<void>(op, () => actual.future);
          return ControlConsumption.freshEnterOwned;
        }
        if (op.startLatch == StartLatch.neverStarted) broker.trySuppress(op);
        return reply.replayed
            ? ControlConsumption.replaySuppressed
            : ControlConsumption.observed;
      },
    );
    op.enterIntent = intent;
    ControlReply? enter;
    Object? failed;
    for (var n = 0; n < 3; n++) {
      try {
        enter = await control.execute(intent);
        break;
      } catch (error) {
        failed = error;
        op.uncertainEnter = !intent.cancelled;
        if (intent.retired) break;
      }
    }
    if (enter == null || !start || !broker.tryStart(op)) {
      abandoned = true;
      if (!actual.isCompleted) actual.complete();
      await registered;
      if (op.startLatch == StartLatch.neverStarted) broker.trySuppress(op);
      try {
        if (!await closeParticipant(op, 'yield')) {
          broker.markCleanupPending(op, failed ?? 'enter_not_started');
          throw UnitCleanupPending(handle, failed ?? 'enter_not_started');
        }
      } catch (error, trace) {
        report(RuntimeDiagFailureStage.unitCleanup, error, trace);
        rethrow;
      }
      if (failed != null && enter == null) throw failed;
      return UnitOutcome.skipped(enter?.code ?? 'EnterUnknown', handle: handle);
    }
    void observe(RuntimeDiagStage stage, {String? code, Object? error}) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.unit,
        stage,
        code: code,
        error: error,
        db: dbUuid,
        handle: handle,
        parent: op.parent?.resourceId,
      );
    }

    observe(RuntimeDiagStage.entered);
    T? value;
    Object? failure;
    StackTrace? stack;
    try {
      observe(RuntimeDiagStage.bodyStart);
      value = await broker.runRelatedActual<T>(
        () => body(
          UnitFence(handle: handle, dbUuid: dbUuid, scope: scope),
          op.children,
        ),
      );
    } catch (error, trace) {
      report(RuntimeDiagFailureStage.unitBody, error, trace);
      failure = error;
      stack = trace;
    }
    observe(
      RuntimeDiagStage.bodyResult,
      code: failure == null ? 'completed' : 'failed',
      error: failure,
    );
    // Enrolled children are actual Futures, never timeout wrappers. Preserve the
    // first failure while joining every child before any terminal request.
    for (var n = 0; n < op.children.length; n++) {
      try {
        await op.children[n];
      } catch (error, trace) {
        if (failure == null) {
          report(RuntimeDiagFailureStage.unitChildJoin, error, trace);
          failure = error;
          stack = trace;
        }
      }
    }
    if (failure == null && finalizeDriver != null) {
      try {
        value = await broker.runRelatedActual(() => finalizeDriver(value as T));
      } catch (error, trace) {
        report(RuntimeDiagFailureStage.unitFinalize, error, trace);
        failure = error;
        stack = trace;
      }
    }
    // The original finalizer is part of this actual lifetime too. No proof or
    // End can overtake a factory whose raw Future has not settled.
    actual.complete();
    await registered;
    broker.quiescent(op);
    final outcome = failure == null
        ? 'yield'
        : (classifyFailure?.call(failure) == 'stopped' ? 'stopped' : 'failed');
    op.cleanup = () => closeParticipant(op, outcome);
    try {
      if (!await closeParticipant(op, outcome)) {
        broker.markCleanupPending(op, 'end_unconfirmed');
        throw UnitCleanupPending(handle, 'end_unconfirmed');
      }
    } catch (error, trace) {
      report(RuntimeDiagFailureStage.unitCleanup, error, trace);
      if (failure != null) {
        throw UnitCleanupPending(handle, error, primaryCause: failure);
      }
      rethrow;
    }
    observe(RuntimeDiagStage.ended, code: outcome);
    if (failure != null) Error.throwWithStackTrace(failure, stack!);
    return UnitOutcome.ran(value as T, handle: handle);
  }

  Future<bool> closeParticipant(OperationRecord op, String outcome) async {
    if (op.closed) return true;
    op.admissionsSealed = true;
    if (!broker.actualChildrenClosed(op) || op.consumerOwner == null) {
      return false;
    }
    if (op.startLatch == StartLatch.neverStarted &&
        broker.sealUnusedReservation(op) == null) {
      return false;
    }
    for (final original in [op.allocationIntent, op.enterIntent]) {
      if (original != null && !original.retired) {
        await control.execute(original);
      }
    }
    try {
      await op.beforeClose?.call();
    } catch (error) {
      broker.markCleanupPending(op, error);
      throw UnitCleanupPending(op.resourceId!, error);
    }
    final driver = op.kind == OpKind.driver;
    final proof = op.startLatch == StartLatch.suppressed
        ? broker.neverStartedProof(op)
        : broker.quiescent(op);
    if (proof == null) return false;
    if (op.closeIntent != null &&
        op.closeIntent!.retired &&
        !op.terminalConfirmed &&
        op.closeWorkVersion != op.workVersion) {
      op.closeIntent = null;
    }
    op.closeWorkVersion = op.workVersion;
    op.closeIntent ??= control.request(
      method: driver ? 'finishDriverWithoutPlan' : 'end',
      payload: {
        'handle': op.resourceId,
        if (driver) ...{'resourcesEnded': true, 'outcome': outcome},
      },
      consumerOwner: op.consumerOwner!,
      onCancelled: (_) => broker.markCleanupPending(op, 'end_cancelled'),
      consume: (_, reply) {
        if (reply.code == 'Ended') op.terminalConfirmed = true;
        return reply.code == 'Ended'
            ? ControlConsumption.cleanupConfirmed
            : ControlConsumption.observed;
      },
    );
    try {
      final reply = await control.execute(op.closeIntent!);
      if (reply.code == 'Ended') broker.markClosed(op);
      return reply.code == 'Ended';
    } catch (error) {
      broker.markCleanupPending(op, error);
      throw UnitCleanupPending(op.resourceId!, error);
    }
  }

  Future<UnitOutcome<T>> withAuthSql<T>({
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
        owner == null ||
        !owner.isOwner ||
        owner.startLatch != StartLatch.started ||
        ticket.dbUuid != fence.dbUuid) {
      AuthSqlInvocation.deny(const AuthStale('unit_execution_required'));
    }
    return UnitOutcome.ran(
      await session.write<T>((tx, context) async {
        await authFence.checkInTx(tx, ticket, context);
        if (await store.meta('db_incarnation', tx) != fence.dbUuid) {
          AuthSqlInvocation.deny(const AuthStale('db_mismatch'));
        }
        return body(tx, context);
      }),
      handle: fence.handle,
    );
  }
}
