part of 'worker_finish.dart';

/// Only this original worker consumer can apply a result. A decoded DTO is not
/// sufficient: its private fixed packet/proof and actual session must match.
final class _WorkerProgressReceipt {
  _WorkerProgressReceipt(this.owner);
  final _WorkerResumption owner;
  Map<String, Object?>? _packet, _reply, _offeredReply;
  OwnedScopeCompletionProof? _proof;
  final _result = Completer<Map<String, Object?>>();
  Future<Map<String, Object?>> get result => _result.future;
  bool applied = false, offered = false, _handoffQueued = false;
  final Set<void Function(Map<String, Object?>)> observations = {};
  int _seen = 0;
  int? _terminalRevision;
  String? _seenDigest;

  void install() {
    MethodChannel(
      campaignControlV2ChannelName,
      const StandardMethodCodec(),
      owner.channel.binaryMessenger,
    ).setMethodCallHandler((call) async {
      if (call.method != 'completionProgress') throw MissingPluginException();
      return receive(CompletionProgressEvent.fromWire(call.arguments));
    });
  }

  void bind(Map<String, Object?> packet, OwnedScopeCompletionProof proof) {
    if (_packet != null &&
        controlV2Canonical(_packet) != controlV2Canonical(packet)) {
      throw const ControlV2Wait('worker_source_changed');
    }
    _packet ??= controlV2Freeze(packet) as Map<String, Object?>;
    _proof ??= proof;
  }

  void _validateReply(Map<String, Object?> reply) {
    final packet = _packet, proof = _proof;
    if (packet == null ||
        proof == null ||
        (!applied &&
            (!owner.broker.ownsWorkerBinding(owner.session) ||
                controlV2Canonical(proof.workerFinishArgs(owner.outcome)) !=
                    controlV2Canonical(packet)))) {
      throw const ControlV2Wait('worker_source_changed');
    }
    ControlV2Contract.instance.validate('workerFinishReply', reply);
    final completion = packet['completion'] as Map;
    if (reply['sessionId'] != completion['sessionId'] ||
        reply['completionId'] != completion['completionId'] ||
        reply['control'] != completion['control']) {
      throw const ControlV2Wait('worker_finish_mismatch');
    }
    if (_reply != null &&
        controlV2Canonical(_reply) != controlV2Canonical(reply)) {
      throw const ControlV2ProtocolError('terminal_result_rebound');
    }
  }

  void apply(Map<String, Object?> reply) {
    _validateReply(reply);
    if (applied) return;
    _reply = controlV2Freeze(reply) as Map<String, Object?>;
    applied = true;
    for (final observe in observations.toList()) {
      observe(_reply!);
    }
    owner.broker.acknowledgeFinish(owner.session);
    owner.stop(); // ordinary progress only; keep terminal dedup/handler alive
    if (!_result.isCompleted) _result.complete(_reply);
  }

  Map<String, Object?> receive(CompletionProgressEvent event) {
    final binding = owner.broker.nativeCompletionBinding;
    if (binding == null ||
        binding.kind != 'worker' ||
        !event.matches(binding)) {
      return event.ack(CompletionProgressDisposition.ignored);
    }
    final digest = sha256
        .convert(utf8.encode(controlV2Canonical(event.toWire())))
        .toString();
    if (event.revision == _seen && _seenDigest != digest) {
      throw const ControlV2ProtocolError('progress_revision_rebound');
    }
    final terminal = event.terminalResult;
    if (terminal != null) {
      final packet = _packet;
      if (packet == null || terminal['completionKind'] != 'worker') {
        return event.ack(CompletionProgressDisposition.ignored);
      }
      if (terminal['packetDigest'] !=
          sha256.convert(utf8.encode(controlV2Canonical(packet))).toString()) {
        throw const ControlV2ProtocolError('terminal_packet_mismatch');
      }
      final reply = terminal['reply'] as Map<String, Object?>;
      _validateReply(reply);
      if (_terminalRevision != null && _terminalRevision != event.revision) {
        return event.ack(CompletionProgressDisposition.ignored);
      }
      if (_offeredReply != null &&
          controlV2Canonical(_offeredReply) != controlV2Canonical(reply)) {
        throw const ControlV2ProtocolError('terminal_result_rebound');
      }
      _terminalRevision ??= event.revision;
      if (applied) {
        return event.ack(CompletionProgressDisposition.resultReceived);
      }
      _offeredReply ??= reply;
      offered = true;
      if (!_handoffQueued) {
        _handoffQueued = true;
        scheduleMicrotask(() {
          _handoffQueued = false;
          try {
            apply(reply);
          } catch (error, stack) {
            RuntimeDiagnostics.emit(
              RuntimeDiagEvent.owner,
              RuntimeDiagStage.error,
              code: 'worker_finish_unconfirmed',
              error: error,
            );
            if (!_result.isCompleted) _result.completeError(error, stack);
          }
        });
      }
      return event.ack(CompletionProgressDisposition.received);
    }
    if (_terminalRevision == event.revision) {
      throw const ControlV2ProtocolError('progress_revision_rebound');
    }
    if (event.revision > _seen) {
      _seen = event.revision;
      _seenDigest = digest;
      // Record responsibility even while busy; completedAttempt drains it.
      owner._revision++;
      owner._queue();
    }
    return event.ack(
      applied
          ? CompletionProgressDisposition.closed
          : CompletionProgressDisposition.received,
    );
  }
}
