part of 'ownership.dart';

/// Native adapter decoded memory binding. It authorizes no business body.
final class NativeCompletionBinding {
  NativeCompletionBinding._(this._descriptor, this._root);
  final Map<String, Object?> _descriptor;
  final Map<String, Object?>? _root;
  String get sessionId => _descriptor['sessionId'] as String;
  String get engineId => _descriptor['engineId'] as String;
  String? get runId => _descriptor['runId'] as String?;
  String get kind => _descriptor['kind'] as String;
  bool get hasControlScope => _root != null;
  bool _sameSession(NativeCompletionBinding other) =>
      controlV2Canonical(_descriptor) == controlV2Canonical(other._descriptor);
  @override
  String toString() => 'NativeCompletionBinding($kind)';
}

enum OwnedCompletionState { ready, noControlScope, pending }

final class OwnedCompletionResult {
  OwnedCompletionResult._(this.state, {this.proof, this.reason, this.cause});
  final OwnedCompletionState state;
  final OwnedScopeCompletionProof? proof;
  final String? reason;
  final Object? cause;
  @override
  String toString() => 'OwnedCompletionResult(${state.name})';
}

final class OwnedCompletionCandidate {
  OwnedCompletionCandidate._(this._broker);
  final OwnershipBroker _broker;
}

sealed class RelatedCloseResult {
  const RelatedCloseResult._();
}

final class _RelatedClosed extends RelatedCloseResult {
  const _RelatedClosed._(this.ack) : super._();
  final ControlStorageCloseAck ack;
}

final class _RelatedPending extends RelatedCloseResult {
  const _RelatedPending._(this.cause) : super._();
  final Object cause;
}

/// The original manager adapter alone creates RelatedCloseResult; callers
/// cannot upgrade a bool, timeout, isOpen flag or swallowing close helper.
final class OriginalRelatedCloseSource {
  OriginalRelatedCloseSource._(this._broker, this._scope);
  final OwnershipBroker _broker;
  final ControlStorageScope _scope;
  Future<RelatedCloseResult> _close(OwnedCompletionCandidate candidate) async {
    if (!identical(candidate._broker, _broker)) {
      throw StateError('foreign_close_source');
    }
    try {
      final ack = await _scope.closeRelated();
      if (!ack.belongsTo(_scope)) {
        return const _RelatedPending._('related_close_unconfirmed');
      }
      return _RelatedClosed._(ack);
    } catch (error) {
      return _RelatedPending._(error);
    }
  }
}

final class OwnedScopeCompletionProof {
  OwnedScopeCompletionProof._(
    this._broker,
    this.binding,
    this.completionId,
    this.ownerRevision,
    this._storageAck,
    this.unused,
  );
  final OwnershipBroker _broker;
  final NativeCompletionBinding binding;
  final String completionId;
  final int ownerRevision;
  final ControlStorageCloseAck _storageAck;
  final bool unused;
  bool _nativeClosed = false;
  bool get _current =>
      _broker._engineSealed &&
      _broker._ownerRevision == ownerRevision &&
      _storageAck.belongsTo(_broker._relatedStorage) &&
      _broker._completionClear &&
      _broker._nativeBinding != null &&
      binding._sameSession(_broker._nativeBinding!) &&
      controlV2Canonical(binding._root) ==
          controlV2Canonical(_broker._nativeBinding!._root);

  /// Validate the already frozen original source while its own final response
  /// delivery may still be pending. Other control work is never excluded.
  void validateForTerminalDelivery(ControlV2Transport transport) {
    if (!_broker._engineSealed ||
        _broker._ownerRevision != ownerRevision ||
        !_storageAck.belongsTo(_broker._relatedStorage) ||
        !_broker._actualCompletionClear ||
        transport.activeOwnerWorkCount != 0 ||
        _broker._nativeBinding == null ||
        !binding._sameSession(_broker._nativeBinding!) ||
        controlV2Canonical(binding._root) !=
            controlV2Canonical(_broker._nativeBinding!._root) ||
        unused ||
        !identical(_broker._transport, transport)) {
      throw const ControlV2Wait('completion_source_changed');
    }
  }

  /// Only the bound transport consumes this private source proof.
  Map<String, Object?> encodeForTransport(ControlV2Transport transport) {
    if (!_current || unused || !identical(_broker._transport, transport)) {
      throw const ControlV2Wait('completion_source_changed');
    }
    return {
      'protocol': 2,
      ...binding._root!,
      'producer': 'dartRoot',
      'sessionId': binding.sessionId,
      'completionId': completionId,
      'ownerRevision': ownerRevision,
    };
  }

  void confirmNativeClosure(
    ControlV2Transport transport,
    OwnedScopeCloseAck ack,
  ) {
    if (!_current ||
        !identical(_broker._transport, transport) ||
        !ack.matches(this, transport)) {
      throw const ControlV2Wait('completion_ack_mismatch');
    }
    _nativeClosed = true;
  }

  Map<String, Object?> workerFinishArgs(String outcome) {
    if (!_current ||
        binding.kind != 'worker' ||
        binding.runId == null ||
        (!unused && !_nativeClosed)) {
      throw const ControlV2Wait('owned_completion_required');
    }
    final args = <String, Object?>{
      'outcome': outcome,
      'completion': {
        'sessionId': binding.sessionId,
        'engineId': binding.engineId,
        'runId': binding.runId,
        'completionId': completionId,
        'ownerRevision': ownerRevision,
        'control': unused ? 'unused' : 'closed',
      },
    };
    ControlV2Contract.instance.validate('workerFinishArgs', args);
    return args;
  }

  @override
  String toString() => 'OwnedScopeCompletionProof';
}

extension _OwnedCompletionBroker on OwnershipBroker {
  bool get _completionClear =>
      _actualCompletionClear && (_transport?.activeCallCount ?? 0) == 0;
  bool get _actualCompletionClear =>
      _rootInvocations.isEmpty &&
      _finalizers.isEmpty &&
      !_requests.values.any((request) => request.unresolved) &&
      (_transport?.pendingCount ?? 0) == 0 &&
      _bootstraps.isEmpty &&
      _pending.isEmpty &&
      !_byResource.values.any((op) => op.isOwner);

  void _acceptNativeBinding(NativeCompletionBinding next) {
    final old = _nativeBinding;
    if (old != null &&
        (!old._sameSession(next) ||
            (old._root != null &&
                next._root != null &&
                controlV2Canonical(old._root) !=
                    controlV2Canonical(next._root)))) {
      throw const ControlV2ProtocolError('completion_binding_changed');
    }
    if (old?._root != null && next._root == null) return;
    _nativeBinding = next;
    _worker?.nativeBinding = next;
  }

  void _observeControlStatus(Map<String, Object?> status) {
    final descriptor = Map<String, Object?>.from(
      status['completionSession'] as Map,
    );
    ControlV2Contract.instance.validate('completionSession', descriptor);
    if (descriptor['engineId'] != status['engineId']) {
      throw const ControlV2ProtocolError('completion_engine_mismatch');
    }
    _acceptNativeBinding(
      NativeCompletionBinding._(
        Map.unmodifiable(descriptor),
        Map.unmodifiable({
          for (final key in [
            'ledgerEpoch',
            'processEpoch',
            'rootId',
            'generation',
            'producerCapability',
          ])
            key: status[key],
        }),
      ),
    );
  }
}
