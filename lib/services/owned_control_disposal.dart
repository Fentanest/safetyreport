import '../community/campaign/control/ownership.dart';
import '../community/campaign/control/control_v2_transport.dart';

enum OwnedControlDisposeState { complete, pending }

/// A controlled engine owner must await this result. Neither a Void timeout
/// nor task success is an original related-close/native-root acknowledgment.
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

/// FLOW's single AppExit/pre-engine-disposal hook; never call on ordinary pause
/// or between units. No root means no v2 call, including no status/get.
Future<OwnedControlDisposal> closeOwnedControlBeforeEngineDisposal({
  OwnershipBroker? broker,
  WorkerSession? worker,
}) async {
  final owner = broker ?? OwnershipBroker.engine;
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
  Object? failure;
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      await owner.controlTransport().finishOwnedScope(proof);
      return OwnedControlDisposal._(
        OwnedControlDisposeState.complete,
        proof: proof,
      );
    } on Error {
      rethrow;
    } catch (error) {
      failure = error;
      if (error is ControlV2NativeError && !error.retryable) break;
    }
  }
  return OwnedControlDisposal._(
    OwnedControlDisposeState.pending,
    proof: proof,
    reason: 'native_completion_unconfirmed',
    cause: failure,
  );
}
