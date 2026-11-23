import 'dart:async';
import 'package:flutter/foundation.dart';
import '../community/campaign/control/ownership.dart';
import '../community/diagnostics/runtime_diagnostics.dart';

enum OwnedControlDisposeState { complete, pending }

final class OwnedControlDisposal {
  OwnedControlDisposal._(this.state, {this.proof, this.reason, this.cause});
  final OwnedControlDisposeState state;
  final OwnedScopeCompletionProof? proof;
  final String? reason;
  final Object? cause;
  bool get complete => state == OwnedControlDisposeState.complete;
  @override
  String toString() => 'OwnedControlDisposal(${state.name})';
}

enum OwnedControlDisposalStage {
  waitingSource,
  waitingNative,
  blocked,
  complete,
}

final class OwnedControlDisposalStatus {
  const OwnedControlDisposalStatus._(this.stage, this.reason);
  final OwnedControlDisposalStage stage;
  final String reason;
}

final _disposals = Expando<OwnedControlDisposalOperation>();

/// Eagerly seals the original source; repeated callers share the same operation.
/// done succeeds only on actual closure. Blocked is an explicit status, never
/// permission to destroy an engine or synthesize an End from a timeout.
OwnedControlDisposalOperation beginOwnedControlDisposal({
  OwnershipBroker? broker,
}) {
  final owner = broker ?? OwnershipBroker.engine;
  final old = _disposals[owner];
  if (old != null) return old;
  final operation = OwnedControlDisposalOperation._(owner);
  _disposals[owner] = operation;
  operation._start();
  return operation;
}

final class OwnedControlDisposalOperation {
  OwnedControlDisposalOperation._(this._owner);
  final OwnershipBroker _owner;
  final _done = Completer<OwnedControlDisposal>();
  final _status = ValueNotifier(
    const OwnedControlDisposalStatus._(
      OwnedControlDisposalStage.waitingSource,
      'waiting_source',
    ),
  );
  Future<OwnedControlDisposal> get done => _done.future;
  ValueListenable<OwnedControlDisposalStatus> get status => _status;
  StreamSubscription<int>? _progress;
  int _revision = 1, _attempted = 0;
  bool _running = false, _scheduled = false;
  void _start() {
    _progress = _owner.completionProgress.listen((_) {
      _revision++;
      _queue();
    });
    _owner.armForegroundCompletionProgress();
    _queue();
  }

  void _queue() {
    if (_done.isCompleted ||
        _running ||
        _scheduled ||
        _revision <= _attempted) {
      return;
    }
    _scheduled = true;
    scheduleMicrotask(() async {
      _scheduled = false;
      if (_done.isCompleted || _running || _revision <= _attempted) return;
      _running = true;
      _attempted = _revision;
      try {
        final result = await _closeOwnedOnce(
          _owner,
          onStage: (stage) {
            _status.value = OwnedControlDisposalStatus._(
              stage,
              stage == OwnedControlDisposalStage.waitingSource
                  ? 'waiting_source'
                  : 'waiting_native',
            );
          },
        );
        if (result.complete) {
          _status.value = const OwnedControlDisposalStatus._(
            OwnedControlDisposalStage.complete,
            'complete',
          );
          unawaited(_progress?.cancel());
          _progress = null;
          _done.complete(result);
        } else {
          _blocked(result.reason ?? 'owned_completion_pending', result.cause);
        }
      } catch (error) {
        _blocked('owned_completion_pending', error);
      } finally {
        _running = false;
        _queue(); // atomically hand off progress that arrived during the attempt
      }
    });
  }

  void _blocked(String reason, Object? error) {
    const reasons = {
      'owned_cleanup_pending',
      'related_close_pending',
      'original_request_pending',
      'owned_references_pending',
      'completion_binding_unknown',
      'owned_completion_pending',
      'native_completion_unconfirmed',
      'foreign_completion_source',
      'unowned_worker_reference',
      'completion_source_changed',
      'foreign_completion_binding',
    };
    _status.value = OwnedControlDisposalStatus._(
      OwnedControlDisposalStage.blocked,
      reasons.contains(reason) ? reason : 'owned_completion_pending',
    );
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.cleanupPending,
      code: _status.value.reason,
      error: error,
    );
  }
}

/// Compatibility one-attempt helper for the worker's original progress loop.
/// AppExit/legacy callers await beginOwnedControlDisposal().done instead.
Future<OwnedControlDisposal> closeOwnedControlBeforeEngineDisposal({
  OwnershipBroker? broker,
  WorkerSession? worker,
}) => _closeOwnedOnce(broker ?? OwnershipBroker.engine, worker: worker);

Future<OwnedControlDisposal> _closeOwnedOnce(
  OwnershipBroker owner, {
  WorkerSession? worker,
  void Function(OwnedControlDisposalStage)? onStage,
}) async {
  onStage?.call(OwnedControlDisposalStage.waitingSource);
  final result = await owner.prepareOwnedCompletion(
    owner.nativeCompletionBinding,
    worker: worker,
  );
  if (result.state == OwnedCompletionState.pending) {
    if (result.cause is Error) throw result.cause!;
    return OwnedControlDisposal._(
      OwnedControlDisposeState.pending,
      reason: result.reason,
      cause: result.cause,
    );
  }
  final proof = result.proof;
  if (proof == null || proof.unused) {
    return OwnedControlDisposal._(
      OwnedControlDisposeState.complete,
      proof: proof,
    );
  }
  onStage?.call(OwnedControlDisposalStage.waitingNative);
  try {
    await owner.controlTransport().finishOwnedScope(proof);
    return OwnedControlDisposal._(
      OwnedControlDisposeState.complete,
      proof: proof,
    );
  } on Error {
    rethrow;
  } catch (error) {
    return OwnedControlDisposal._(
      OwnedControlDisposeState.pending,
      proof: proof,
      reason: 'native_completion_unconfirmed',
      cause: error,
    );
  }
}
