import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import '../community/campaign/control/ownership.dart';
import '../community/campaign/control/control_v2_transport.dart';
import '../community/campaign/control/control_v2_codec.dart';
import '../community/campaign/control/completion_progress_types.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import 'owned_control_disposal.dart';
import 'package:flutter/foundation.dart';
import 'local_db_service.dart';

part 'worker_completion_progress.dart';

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
  _WorkerProgressReceipt? receipt,
}) async {
  final call = RuntimeDiagnostics.nextCall();
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel,
    RuntimeDiagStage.call,
    channel: RuntimeDiagChannel.communityWork,
    method: method,
    call: call,
  );
  var observed = false;
  void observedReply(Map<String, Object?> _) {
    if (observed) return;
    observed = true;
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.reply,
      channel: RuntimeDiagChannel.communityWork,
      method: method,
      call: call,
    );
  }

  receipt?.observations.add(observedReply);
  try {
    final reply = await channel.invokeMapMethod<String, Object?>(method, args);
    if (reply == null) throw const ControlV2Wait('worker_reply_unconfirmed');
    ControlV2Contract.instance.validate(definition, reply);
    verify?.call(reply);
    if (method == 'ready') {
      RuntimeDiagnostics.workerReady(call, reply);
    } else {
      observedReply(reply);
    }
    return reply;
  } catch (error) {
    if (!observed) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        channel: RuntimeDiagChannel.communityWork,
        method: method,
        call: call,
        code: error is PlatformException ? error.code : null,
        error: error,
      );
    }
    rethrow;
  } finally {
    receipt?.observations.remove(observedReply);
  }
}

enum OwnedWorkerFinishState { sent, pending, observer }

final _workerFlights = Expando<Future<OwnedWorkerFinishState>>();
final _workerPackets = Expando<Map<String, Object?>>();
final _workerProofs = Expando<OwnedScopeCompletionProof>();

final _workerResumes = Expando<_WorkerResumption>();
final _workerExtraClosed = Expando<bool>();

/// Original session only. Queue a reaction to a real progress event, never a
/// timer/backoff or a new task. A microtask coalesces progress notifications;
/// the original collector still joins actual work and rechecks every owner.
final class _WorkerResumption {
  _WorkerResumption(
    this.channel,
    this.session,
    this.broker,
    this.outcome,
    this.extraClose,
  ) {
    _subscription = broker.completionProgress.listen((_) {
      _revision++;
      _queue();
    });
    receipt = _WorkerProgressReceipt(this);
    receipt.install();
  }
  late final _WorkerProgressReceipt receipt;
  final MethodChannel channel;
  final WorkerSession session;
  final OwnershipBroker broker;
  final String outcome;
  final Future<void> Function()? extraClose;
  StreamSubscription<int>? _subscription;
  bool _stopped = false, _scheduled = false;
  int _revision = 0, _attemptRevision = 0;
  void beginningAttempt() => _attemptRevision = _revision;
  void completedAttempt(OwnedWorkerFinishState result) {
    if (result != OwnedWorkerFinishState.pending) {
      stop();
      return;
    }
    _queue();
  }

  void stop() {
    _stopped = true;
    _subscription?.cancel();
    _subscription = null;
  }

  void _queue() {
    if (_stopped ||
        _scheduled ||
        session.finishSent ||
        session.finishPhase != WorkerFinishPhase.finishPending ||
        _revision <= _attemptRevision) {
      return;
    }
    _scheduled = true;
    scheduleMicrotask(() async {
      _scheduled = false;
      if (_stopped ||
          session.finishSent ||
          !broker.ownsWorkerBinding(session) ||
          session.finishPhase != WorkerFinishPhase.finishPending ||
          _workerFlights[session] != null ||
          _revision <= _attemptRevision) {
        return;
      }
      try {
        await sendWorkerFinish(
          channel,
          session,
          OwnedDispatchOutcome(outcome),
          broker: broker,
          closeDatabase: extraClose,
        );
      } catch (error, stack) {
        // Background programming failures stay visible and never become a
        // successful finish. Native/close failures already retain pending.
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.owner,
          RuntimeDiagStage.error,
          code: 'worker_finish_unconfirmed',
          error: error,
        );
        Zone.current.handleUncaughtError(error, stack);
      }
    });
  }
}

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
  var resume = _workerResumes[session];
  if (resume == null) {
    resume = _WorkerResumption(channel, session, owner, outcome, closeDatabase);
    _workerResumes[session] = resume;
  } else if (!identical(resume.broker, owner) ||
      resume.channel.name != channel.name ||
      (closeDatabase != null && !identical(resume.extraClose, closeDatabase))) {
    return Future.error(const ControlV2Wait('worker_source_changed'));
  }
  final original = resume;
  final current = _workerFlights[session];
  if (current != null) return current;
  final done = Completer<OwnedWorkerFinishState>();
  final flight = done.future;
  _workerFlights[session] = flight;
  original.beginningAttempt();
  Future<OwnedWorkerFinishState>.sync(
    () => _finishOwnedWorker(
      channel,
      session,
      outcome,
      owner,
      original.extraClose,
    ),
  ).then(
    (value) {
      _workerFlights[session] = null;
      original.completedAttempt(value);
      done.complete(value);
    },
    onError: (Object error, StackTrace stack) {
      _workerFlights[session] = null;
      original.completedAttempt(OwnedWorkerFinishState.pending);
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
      if (extraClose != null && _workerExtraClosed[session] != true) {
        // Compatibility extra finalizer: actual Future is joined, but its Void
        // success cannot mint the manager receipt or native completion proof.
        await broker.runOwnedCompletionFinalizer(extraClose);
        _workerExtraClosed[session] = true;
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
    final receipt = _workerResumes[session]!.receipt;
    receipt.bind(packet, originalProof);
    Object? failure;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final reply = await Future.any<Map<String, Object?>>([
          _workerRpc(
            channel,
            'finish',
            packet,
            'workerFinishReply',
            receipt: receipt,
            verify: (reply) {
              final completion = packet!['completion'] as Map;
              if (reply['sessionId'] != completion['sessionId'] ||
                  reply['completionId'] != completion['completionId'] ||
                  reply['control'] != completion['control']) {
                throw const ControlV2Wait('worker_finish_mismatch');
              }
            },
          ),
          receipt.result,
        ]);
        receipt.apply(reply);
        return OwnedWorkerFinishState.sent;
      } on Error {
        rethrow;
      } catch (error) {
        if (receipt.applied) return OwnedWorkerFinishState.sent;
        if (receipt.offered) {
          receipt.apply(await receipt.result);
          return OwnedWorkerFinishState.sent;
        }
        failure = error;
      }
    }
    if (receipt.applied) return OwnedWorkerFinishState.sent;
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
    if (_workerResumes[session]?.receipt.applied == true) {
      return OwnedWorkerFinishState.sent;
    }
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
