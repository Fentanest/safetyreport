import 'dart:async';
import 'package:flutter/services.dart';
import '../community/campaign/control/ownership.dart';
import '../community/campaign/control/control_v2_transport.dart';
import '../community/campaign/control/control_v2_codec.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import 'owned_control_disposal.dart';
import 'package:flutter/foundation.dart';
import 'local_db_service.dart';

/// Legacy notification task-result helper. This Void result is NEVER a control
/// completion proof. Shared Worker/engine completion uses the original collector
/// and sendWorkerFinish below; FLOW integrates its notification disposal hook.
Future<void> finishWorkerAfterDbClose(
  Future<void> Function() finish, {
  Future<void> Function()? closeDatabase,
}) async {
  try {
    await (closeDatabase ?? LocalDbService.closeDb)();
  } catch (_) {
    debugPrint('FILE_STORAGE worker_close_failed');
  }
  await finish();
}

/// Memory-only ready observation; logging cannot attach a control root or
/// authorize completion. The original broker still checks the returned binding.
Future<Map<String, Object?>> readWorkerReady(MethodChannel channel) =>
    _workerRpc(channel, 'ready', null, 'workerReadyReply');

Future<Map<String, Object?>> _workerRpc(
  MethodChannel channel,
  String method,
  Map<String, Object?>? args,
  String definition, {
  void Function(Map<String, Object?>)? verify,
}) async {
  final call = RuntimeDiagnostics.nextCall();
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel,
    RuntimeDiagStage.call,
    channel: RuntimeDiagChannel.communityWork,
    method: method,
    call: call,
  );
  try {
    final reply = await channel.invokeMapMethod<String, Object?>(method, args);
    if (reply == null) throw const ControlV2Wait('worker_reply_unconfirmed');
    ControlV2Contract.instance.validate(definition, reply);
    verify?.call(reply);
    if (method == 'ready') {
      RuntimeDiagnostics.workerReady(call, reply);
    } else {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.reply,
        channel: RuntimeDiagChannel.communityWork,
        method: method,
        call: call,
      );
    }
    return reply;
  } catch (error) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      channel: RuntimeDiagChannel.communityWork,
      method: method,
      call: call,
      code: error is PlatformException ? error.code : null,
      error: error,
    );
    rethrow;
  }
}

enum OwnedWorkerFinishState { sent, pending, observer }

final _workerFlights = Expando<Future<OwnedWorkerFinishState>>();
final _workerPackets = Expando<Map<String, Object?>>();
final _workerProofs = Expando<OwnedScopeCompletionProof>();

/// Sole community_work.finish encoder. Task outcome alone never authorizes it.
/// Positive completion follows the original source and matching native ACK.
Future<OwnedWorkerFinishState> sendWorkerFinish(
  MethodChannel channel,
  WorkerSession session,
  DispatchResult result, {
  Future<void> Function()? closeDatabase,
  OwnershipBroker? broker,
}) {
  final owner = broker ?? OwnershipBroker.engine;
  if (!owner.ownsWorkerBinding(session)) {
    return Future.value(OwnedWorkerFinishState.observer);
  }
  if (session.finishSent) return Future.value(OwnedWorkerFinishState.sent);
  if (result is Observed ||
      result is NotAdmitted ||
      (result is OwnedTerminal && result.proof.sessionKey != session.key)) {
    return Future.value(OwnedWorkerFinishState.observer);
  }
  final outcome = result is OwnedDispatchOutcome
      ? result.outcome
      : result is OwnedTerminal
      ? result.outcome
      : session.finishOutcome ?? 'bootstrap_failed';
  if (session.finishOutcome != null && session.finishOutcome != outcome) {
    return Future.error(const ControlV2Wait('finish_outcome_changed'));
  }
  session.finishOutcome = outcome;
  final current = _workerFlights[session];
  if (current != null) return current;
  final done = Completer<OwnedWorkerFinishState>();
  final flight = done.future;
  _workerFlights[session] = flight;
  Future<OwnedWorkerFinishState>.sync(
    () => _finishOwnedWorker(channel, session, outcome, owner, closeDatabase),
  ).then(
    (value) {
      _workerFlights[session] = null;
      done.complete(value);
    },
    onError: (Object error, StackTrace stack) {
      _workerFlights[session] = null;
      done.completeError(error, stack);
    },
  );
  return flight;
}

Future<OwnedWorkerFinishState> _finishOwnedWorker(
  MethodChannel channel,
  WorkerSession session,
  String outcome,
  OwnershipBroker broker,
  Future<void> Function()? extraClose,
) async {
  session.finishPhase = WorkerFinishPhase.finishInFlight;
  try {
    var packet = _workerPackets[session];
    if (packet == null) {
      // Memory-only ready re-observation resolves a lost first status response.
      // It must name this original worker; a failed ready is never unused proof.
      final ready = await readWorkerReady(channel);
      broker.observeWorkerReady(ready);
      if (extraClose != null) {
        // Compatibility extra finalizer: actual Future is joined, but its Void
        // success cannot mint the manager receipt or native completion proof.
        await broker.runOwnedSource(extraClose);
      }
      final disposed = await closeOwnedControlBeforeEngineDisposal(
        broker: broker,
        worker: session,
      );
      if (!disposed.complete || disposed.proof == null) {
        broker.deferFinish(session);
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.owner,
          RuntimeDiagStage.cleanupPending,
          code: disposed.reason ?? 'owned_completion_pending',
          error: disposed.cause,
        );
        return OwnedWorkerFinishState.pending;
      }
      packet = disposed.proof!.workerFinishArgs(outcome);
      _workerPackets[session] = packet;
      _workerProofs[session] = disposed.proof!;
    }
    final originalProof = _workerProofs[session];
    if (originalProof == null ||
        controlV2Canonical(originalProof.workerFinishArgs(outcome)) !=
            controlV2Canonical(packet)) {
      throw const ControlV2Wait('worker_source_changed');
    }
    Object? failure;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        await _workerRpc(
          channel,
          'finish',
          packet,
          'workerFinishReply',
          verify: (reply) {
            final completion = packet!['completion'] as Map;
            if (reply['sessionId'] != completion['sessionId'] ||
                reply['completionId'] != completion['completionId'] ||
                reply['control'] != completion['control']) {
              throw const ControlV2Wait('worker_finish_mismatch');
            }
          },
        );
        broker.acknowledgeFinish(session);
        return OwnedWorkerFinishState.sent;
      } on Error {
        rethrow;
      } catch (error) {
        failure = error;
      }
    }
    broker.deferFinish(session);
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.cleanupPending,
      code: failure is PlatformException
          ? failure.code
          : 'worker_finish_unconfirmed',
      error: failure,
    );
    return OwnedWorkerFinishState.pending;
  } catch (error) {
    broker.deferFinish(session);
    if (error is Error) rethrow;
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.cleanupPending,
      code: error is PlatformException
          ? error.code
          : 'owned_completion_pending',
      error: error,
    );
    return OwnedWorkerFinishState.pending;
  }
}
