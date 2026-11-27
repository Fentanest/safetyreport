import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'dart:math';

import 'package:flutter/services.dart';

import 'control_recovery_approval.dart';
import 'control_recovery_types.dart';
import 'd370_alias_evidence.dart';
import 'control_v2_codec.dart';
import 'completion_progress_types.dart';
import 'legacy_recovery_approval.dart';
import '../../diagnostics/runtime_diagnostics.dart';
import 'ownership.dart'
    show OwnedScopeCompletionProof, OriginalDbObservationPermit;

const campaignControlV2ChannelName =
    'com.fentanest.mysafetyreport/campaign_control_v2';

final _nonceRandom = Random.secure();

/// Intent nonce only. Native is the sole issuer of the request's lane sequence.
String controlV2NewNonce() {
  final bytes = List<int>.generate(16, (_) => _nonceRandom.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

typedef ControlV2Invoker =
    Future<Map<Object?, Object?>?> Function(
      String method,
      Map<String, Object?> args,
    );

ControlV2Invoker controlV2MethodChannelInvoker([MethodChannel? channel]) {
  final native = channel ?? const MethodChannel(campaignControlV2ChannelName);
  return (method, args) {
    if (RootIsolateToken.instance == null) {
      throw const ControlV2Wait('root_broker_unavailable');
    }
    return native.invokeMapMethod<Object?, Object?>(method, args);
  };
}

final class ControlV2Wait implements Exception {
  const ControlV2Wait(this.reason);
  final String reason;
  @override
  String toString() => 'ControlV2Wait($reason)';
}

final class ControlV2NativeError implements Exception {
  const ControlV2NativeError(this.code, this.accepted, this.retryable);
  final String code;
  final bool? accepted;
  final bool retryable;
  @override
  String toString() => 'ControlV2NativeError($code, accepted=$accepted)';
}

/// D240 ticket purpose. [unknown] is the contract's absent value, never a
/// bootstrap default; only [ControlV2Transport.bootstrapIntent] labels a ticket.
/// The label narrows what the ticket may stage; it proves no I/O ended.
enum ControlIntentPurpose { unknown, bootstrap }

/// Wake only (ENGINE-ORPHAN 4.1): retry the original preparation once. Carries
/// no capability, grant, reservation or proof, and says nothing about status.
final class BootstrapAvailability {
  const BootstrapAvailability._(this.waiterId, this.generation);
  final String waiterId;
  final int generation;
  @override
  String toString() => 'BootstrapAvailability(generation=$generation)';
}

enum ControlConsumption {
  reservationOwned('reservation_owned'),
  freshEnterOwned('fresh_enter_owned'),
  replaySuppressed('replay_suppressed'),
  joinOriginal('join_original'),
  observed('observed'),
  cleanupConfirmed('cleanup_confirmed'),
  metadataRegistered('metadata_registered'),
  bootstrapOwned('bootstrap_owned');

  const ControlConsumption(this.wire);
  final String wire;
}

final class ControlV2Result {
  ControlV2Result._(this.method, this.data);
  final String method;
  final Map<String, Object?> data;
  String get code => data['code'] as String;
  bool get grant => data['grant'] as bool;
  bool get replayed => data['replayed'] as bool;
  ControlV2Result _replay() => ControlV2Result._(
    method,
    Map.unmodifiable({...data, 'grant': false, 'replayed': true}),
  );
}

/// Must synchronously adopt resource ownership and register actual Future/cleanup
/// obligations. The type deliberately cannot return a Future or await an RPC.
typedef ControlV2Reducer =
    ControlConsumption Function(
      ControlRequestIntent intent,
      ControlV2Result result,
    );

/// One logical intent for its whole lifetime. No UUID -> sequence lookup table:
/// after retirement this exact object stays retired even when registries shrink.
final class ControlRequestIntent {
  ControlRequestIntent._(
    this._transport,
    this.nonce,
    this.consumerOwner,
    this.command,
    this.lane,
    this.purpose,
    this._reduce,
    this._cancel,
    this._dbObservation,
  );
  final ControlV2Transport _transport;
  final String nonce;
  final String consumerOwner;
  final Map<String, Object?> command;
  final String lane;
  final ControlIntentPurpose purpose;
  final ControlV2Reducer _reduce;
  final void Function(ControlRequestIntent)? _cancel;
  final OriginalDbObservationPermit? _dbObservation;
  Map<String, Object?>? _issueArgs;
  Map<String, Object?>? _ticket;
  Map<String, Object?>? _handle;
  int? _expectedNext;
  bool _issueAttempted = false;
  bool _cancelRequested = false;
  bool _unassignedCancelConfirmed = false;
  bool _stageAttempted = false;
  bool _retired = false;
  bool _consumedNative = false;
  ControlConsumption? _consumption;
  ControlV2Result? _result;
  ControlV2NativeError? _rejection;

  String get method => command['businessMethod'] as String;
  bool get retired => _retired;
  bool get cancelled => _retired && _consumption != null && _result == null;
  int? get sequence => _handle?['seq'] as int?;
  String? get requestId => _handle?['requestId'] as String?;
  // Avoid capability/ticket disclosure via toString or diagnostics.
  @override
  String toString() =>
      'ControlRequestIntent($method, $lane, retired=$_retired)';
}

/// One instance belongs to the engine's OwnershipBroker. The two fixed queues
/// share native attachment authority with nativeDispatcher; observations never
/// lease the next sequence. Unknown requests hold only their own lane.
final class OwnedScopeCloseAck {
  OwnedScopeCloseAck._(
    this._proof,
    this._transport,
    this.sessionId,
    this.completionId,
  );
  final OwnedScopeCompletionProof _proof;
  final ControlV2Transport _transport;
  final String sessionId, completionId;
  bool matches(OwnedScopeCompletionProof proof, ControlV2Transport transport) =>
      identical(proof, _proof) &&
      identical(transport, _transport) &&
      proof.binding.sessionId == sessionId &&
      proof.completionId == completionId;
}

final class ControlV2Transport {
  ControlV2Transport(
    this._invoke, {
    required this.newNonce,
    this.onStatus,
    this.onRetired,
    this.onNativeProgress,
  });
  final void Function()? onRetired;
  final void Function()? onNativeProgress;
  final void Function(Map<String, Object?>)? onStatus;
  final ControlV2Invoker _invoke;
  final String Function() newNonce;
  final _contract = ControlV2Contract.instance;
  final Map<String, Future<void>> _tails = {};
  final Map<String, ControlRequestIntent> _pending = {};
  Map<String, Object?>? _identity;
  bool _admissionSealed = false,
      _completionSealed = false,
      _controlAttempted = false;
  final Set<Future<void>> _activeCalls = {};
  int get activeCallCount => _activeCalls.length;
  final Set<Future<void>> _completionDeliveries = {};
  int get activeOwnerWorkCount => _activeCalls
      .where((call) => !_completionDeliveries.contains(call))
      .length;
  Map<String, Object?>? _completionDescriptor, _ownedFinishArgs, _terminalReply;
  Completer<Map<String, Object?>>? _terminalReplyReady;
  bool _progressInstalled = false, _terminalApplied = false;
  int _nativeProgressRevision = 0;
  String? _lastProgressDigest;
  int? _terminalRevision;
  int? _foregroundRpcCall;
  bool _foregroundRpcObserved = false;
  void _observeForegroundReply() {
    final call = _foregroundRpcCall;
    if (call == null || _foregroundRpcObserved) return;
    _foregroundRpcObserved = true;
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.reply,
      channel: RuntimeDiagChannel.campaignControlV2,
      method: 'finishOwnedScope',
      call: call,
    );
  }

  void installForegroundCompletionProgress() {
    if (_progressInstalled || _completionDescriptor?['kind'] == 'worker') {
      return;
    }
    _progressInstalled = true;
    const MethodChannel(campaignControlV2ChannelName).setMethodCallHandler((
      call,
    ) async {
      if (call.method != 'completionProgress') throw MissingPluginException();
      return _receiveForegroundProgress(
        CompletionProgressEvent.fromWire(call.arguments),
      );
    });
  }

  Map<String, Object?> _receiveForegroundProgress(
    CompletionProgressEvent event,
  ) {
    final descriptor = _completionDescriptor;
    if (descriptor == null ||
        descriptor['kind'] != 'engine' ||
        event.sessionId != descriptor['sessionId'] ||
        event.engineId != descriptor['engineId'] ||
        event.runId != descriptor['runId']) {
      return event.ack(CompletionProgressDisposition.ignored);
    }
    final digest = sha256
        .convert(utf8.encode(controlV2Canonical(event.toWire())))
        .toString();
    if (event.revision == _nativeProgressRevision &&
        _lastProgressDigest != digest) {
      throw const ControlV2ProtocolError('progress_revision_rebound');
    }
    final terminal = event.terminalResult;
    if (terminal != null) {
      final args = _ownedFinishArgs, proof = _ownedFinishProof;
      if (args == null ||
          proof == null ||
          terminal['completionKind'] != 'foreground') {
        return event.ack(CompletionProgressDisposition.ignored);
      }
      final reply = terminal['reply'] as Map<String, Object?>;
      if (terminal['packetDigest'] !=
              sha256
                  .convert(utf8.encode(controlV2Canonical(args)))
                  .toString() ||
          reply['sessionId'] != proof.binding.sessionId ||
          reply['completionId'] != proof.completionId) {
        throw const ControlV2ProtocolError('terminal_packet_mismatch');
      }
      if (_terminalRevision != null && _terminalRevision != event.revision) {
        return event.ack(CompletionProgressDisposition.ignored);
      }
      if (_terminalReply != null && !_equal(_terminalReply, reply)) {
        throw const ControlV2ProtocolError('terminal_result_rebound');
      }
      _terminalRevision ??= event.revision;
      _terminalReply ??= reply;
      if (_terminalApplied) {
        return event.ack(CompletionProgressDisposition.resultReceived);
      }
      proof.validateForTerminalDelivery(this);
      // Commit ownership of the handoff BEFORE Received. The handler never
      // awaits an RPC or the original sender and busy cannot discard this reply.
      final handoff = _terminalReplyReady ??= Completer<Map<String, Object?>>();
      scheduleMicrotask(() {
        if (!handoff.isCompleted) {
          try {
            _applyForegroundTerminal(proof, reply);
            handoff.complete(reply);
          } catch (error, stack) {
            handoff.completeError(error, stack);
          }
        }
      });
      return event.ack(CompletionProgressDisposition.received);
    }
    if (event.revision == _terminalRevision) {
      throw const ControlV2ProtocolError('progress_revision_rebound');
    }
    if (event.revision > _nativeProgressRevision) {
      _nativeProgressRevision = event.revision;
      _lastProgressDigest = digest;
      onNativeProgress?.call(); // listener owns pending revision before ACK
    }
    return event.ack(
      _terminalApplied
          ? CompletionProgressDisposition.closed
          : CompletionProgressDisposition.received,
    );
  }

  /// Snapshot of the immutable original local intents, never reconstructed IDs.
  /// Exposes no capability/handle or reducer and confers no new execution grant.
  List<ControlRequestIntent> get pendingIntents =>
      List.unmodifiable(_pending.values);
  bool get controlAttempted => _controlAttempted;
  void sealCompletion() {
    _completionSealed = true;
    _admissionSealed = true;
  }

  Future<void> waitForCalls() async {
    while (_activeCalls.isNotEmpty) {
      await Future.wait(_activeCalls.toList());
    }
  }

  Future<OwnedScopeCloseAck>? _ownedFinishFlight;
  OwnedScopeCompletionProof? _ownedFinishProof;
  OwnedScopeCloseAck? _ownedFinishAck;
  Future<OwnedScopeCloseAck> finishOwnedScope(OwnedScopeCompletionProof proof) {
    final ack = _ownedFinishAck;
    if (ack != null && ack.matches(proof, this)) {
      return Future<OwnedScopeCloseAck>.sync(() {
        proof.encodeForTransport(
          this,
        ); // even cached ACKs revalidate the source
        return ack;
      });
    }
    final pending = _ownedFinishFlight;
    if (pending != null) {
      if (!identical(proof, _ownedFinishProof)) {
        return Future.error(const ControlV2Wait('foreign_completion'));
      }
      return pending;
    }
    final done = Completer<OwnedScopeCloseAck>();
    final flight = done.future;
    _ownedFinishProof = proof;
    _ownedFinishFlight = flight;
    Future<OwnedScopeCloseAck>.sync(() => _finishOwnedScope(proof)).then(
      (ack) {
        _ownedFinishFlight = null;
        _ownedFinishAck = ack;
        done.complete(ack);
      },
      onError: (Object error, StackTrace stack) {
        _ownedFinishFlight = null;
        final receipt = _ownedFinishAck;
        if (receipt != null && receipt.matches(proof, this)) {
          done.complete(receipt);
          return;
        }
        done.completeError(error, stack);
      },
    );
    return flight;
  }

  Future<OwnedScopeCloseAck> _finishOwnedScope(
    OwnedScopeCompletionProof proof,
  ) async {
    final args = proof.encodeForTransport(this);
    _ownedFinishArgs = controlV2Freeze(args) as Map<String, Object?>;
    final rpc = _rpc('finishOwnedScope', args, 'ownedScopeCompletionReply');
    final reply = proof.binding.kind == 'engine'
        ? await Future.any([
            rpc,
            (_terminalReplyReady ??= Completer<Map<String, Object?>>()).future,
          ])
        : await rpc;
    if (reply['sessionId'] != proof.binding.sessionId ||
        reply['completionId'] != proof.completionId) {
      throw const ControlV2ProtocolError('owned_close_ack_mismatch');
    }
    return _applyForegroundTerminal(proof, reply);
  }

  OwnedScopeCloseAck _applyForegroundTerminal(
    OwnedScopeCompletionProof proof,
    Map<String, Object?> reply,
  ) {
    final existing = _ownedFinishAck;
    if (existing != null && existing.matches(proof, this)) return existing;
    proof.validateForTerminalDelivery(this);
    _activeCalls.removeAll(_completionDeliveries);
    _completionDeliveries.clear();
    final ack = OwnedScopeCloseAck._(
      proof,
      this,
      reply['sessionId'] as String,
      reply['completionId'] as String,
    );
    proof.confirmNativeClosure(this, ack);
    _ownedFinishAck = ack;
    _terminalApplied = proof.binding.kind == 'engine';
    if (_terminalApplied) {
      _observeForegroundReply();
      onNativeProgress?.call();
    }
    return ack;
  }

  int get pendingCount => _pending.length;
  bool get admissionSealed => _admissionSealed;
  void sealAdmission() => _admissionSealed = true;

  ControlRequestIntent intent({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) {
    return _intent(
      method: method,
      payload: payload,
      consumerOwner: consumerOwner,
      consume: consume,
      onCancelled: onCancelled,
      purpose: ControlIntentPurpose.unknown,
    );
  }

  /// The original bootstrap gateway's intents only. The method must be one the
  /// contract lets a bootstrap ticket stage; native enforces the same set.
  ControlRequestIntent bootstrapIntent({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) {
    if (!_contract.bootstrapPurposeMethods.contains(method)) {
      throw ArgumentError.value(method, 'method', 'not a bootstrap stage');
    }
    return _intent(
      method: method,
      payload: payload,
      consumerOwner: consumerOwner,
      consume: consume,
      onCancelled: onCancelled,
      purpose: ControlIntentPurpose.bootstrap,
    );
  }

  ControlRequestIntent originalDbObservationIntent(
    OriginalDbObservationPermit permit, {
    required ControlV2Reducer consume,
  }) => _intent(
    method: 'dbResetObserved',
    payload: permit.payloadFor(this),
    consumerOwner: permit.consumerOwner,
    consume: consume,
    dbObservation: permit,
    purpose: ControlIntentPurpose.unknown,
  );

  ControlRequestIntent _intent({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
    OriginalDbObservationPermit? dbObservation,
    required ControlIntentPurpose purpose,
  }) {
    if (_completionSealed) throw const ControlV2Wait('engine_scope_closed');
    final command = {'businessMethod': method, 'payload': payload};
    _contract.validate('businessCommand', command);
    _contract.validate('uuid', consumerOwner);
    final nonce = newNonce();
    _contract.validate('uuid', nonce);
    final lane = (_contract.businessMethods[method] as Map)['lane'] as String;
    if (_admissionSealed && lane == 'work' && dbObservation == null) {
      throw const ControlV2Wait('admission_sealed');
    }
    return ControlRequestIntent._(
      this,
      nonce,
      consumerOwner,
      controlV2Freeze(command) as Map<String, Object?>,
      lane,
      purpose,
      consume,
      onCancelled,
      dbObservation,
    );
  }

  Future<void> retryOriginalStatus() async {
    if (_controlAttempted && _identity == null && !_completionSealed) {
      await _readStatus(); // same observation args/engine invoker, never a new worker
    }
  }

  /// ENGINE-ORPHAN 4.1 wake-only lifecycle call: ONE delivery attempt for the
  /// gateway's logical waiter [waiterId]/[generation]. Deferred natively, so no
  /// time limit here and no retry: attempt expiry/re-observation of the SAME
  /// IDs belongs to the gateway. It is outside counted owner work (W1): a
  /// pending wait never holds owned disposal. It does not read or update the
  /// status identity, and its reply authorizes nothing.
  Future<BootstrapAvailability> awaitBootstrapAvailability({
    required String waiterId,
    required int generation,
  }) async {
    if (_completionSealed || _admissionSealed) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final reply = await _rpcRaw('awaitBootstrapAvailability', {
      'protocol': 2,
      'waiterId': waiterId,
      'generation': generation,
    }, 'bootstrapAvailabilityReply');
    if (reply['waiterId'] != waiterId || reply['generation'] != generation) {
      throw const ControlV2ProtocolError('bootstrap_waiter_binding');
    }
    return BootstrapAvailability._(waiterId, generation);
  }

  /// `recoverControl` observe (CREATION-SCOPE §5): the native recovery state and its immutable original
  /// `nativeIntake` snapshot (the 4 native intake read keys, or null while no original inspection is ready).
  /// Read-only: it authorizes nothing and never approves a candidate. The D228-family adoption judgment reads
  /// the native intake only from this original observation, never from a caller bool.
  Future<ControlRecoveryReply> observeRecovery() async {
    if (_completionSealed || (_admissionSealed && _identity == null)) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final reply = await _rpcRaw('recoverControl', {
      'protocol': 2,
      'action': 'observe',
    }, 'recoveryReply');
    return ControlRecoveryReply.fromWire(reply);
  }

  Future<NativeRecoveryIntake?> readPinnedD370ProducerIntake() async {
    final reply = await _rpcRaw('recoverControl', {
      'protocol': 2,
      'action': 'd370ProducerIntake',
    }, 'd370ProducerReply');
    final intake = reply['nativeIntake'];
    return intake == null ? null : NativeRecoveryIntake.fromWire(intake);
  }

  Future<D370AliasEvidence> proposeD370Alias(String personalRole) async =>
      D370AliasEvidence.fromWire(
        await _rpcRaw('recoverControl', {
          'protocol': 2,
          'action': 'd370AliasPropose',
          'personalRole': personalRole,
        }, 'd370AliasReply'),
      );

  Future<D370AliasSealed> sealD370Alias(
    String personalRole,
    String challenge,
    Map<String, Object?> intake,
  ) async {
    final reply = D370AliasEvidence.fromWire(
      await _rpcRaw('recoverControl', {
        'protocol': 2,
        'action': 'd370AliasSeal',
        'personalRole': personalRole,
        'challenge': challenge,
        'intake': intake,
        'inputDigest': d370Digest(intake),
      }, 'd370AliasReply'),
    );
    if (reply is! D370AliasSealed ||
        d370Digest(reply.intake) != d370Digest(intake)) {
      throw const ControlV2ProtocolError('d370_seal_mismatch');
    }
    return reply;
  }

  /// One native approval step of a recorded legacy adoption (CREATION-SCOPE §5, D265), answering [latest].
  /// Native verifies the evidence and refuses with a typed ControlV2NativeError; the reply is an observation
  /// only (recovered/approved is not consent or a send permission).
  Future<ControlRecoveryReply> resolveLegacyRecovery(
    LegacyRecoveryStep step, {
    required ControlRecoveryReply latest,
    required LegacyRecoverySource source,
  }) async {
    if (_completionSealed || (_admissionSealed && _identity == null)) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final reply = await _rpcRaw(
      'recoverControl',
      legacyRecoveryArgs(step: step, latest: latest, source: source),
      'recoveryReply',
    );
    return ControlRecoveryReply.fromWire(reply);
  }

  /// One source notice of a verified control-only cold recovery (D221 §1.2), answering [latest]. Native checks
  /// binding, continuity↔program, archive and candidate and refuses with a typed ControlV2NativeError; the
  /// reply is an observation only (recovered/approved is not consent or a send permission).
  Future<ControlRecoveryReply> resolveControlRecovery(
    ControlRecoveryStep step, {
    required ControlRecoveryReply latest,
    required ControlRecoverySourceProof proof,
  }) async {
    if (_completionSealed || (_admissionSealed && _identity == null)) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final reply = await _rpcRaw(
      'recoverControl',
      controlRecoveryArgs(step: step, latest: latest, proof: proof),
      'recoveryReply',
    );
    return ControlRecoveryReply.fromWire(reply);
  }

  /// Read-only native inspection of the EXISTING checked sequence and key identity for [scopeHash] while the
  /// control-only recovery [latest] waits for its source (D221 §1.3). Never increments or creates a key; an
  /// absent sequence is a typed [MissingRecoverySequence], never 0.
  Future<ControlRecoverySequenceReply> inspectSequence({
    required ControlRecoveryReply latest,
    required String scopeHash,
  }) async {
    if (_completionSealed || (_admissionSealed && _identity == null)) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final reply = await _rpcRaw(
      'recoverControl',
      controlRecoveryInspectSequenceArgs(latest: latest, scopeHash: scopeHash),
      'recoverySequenceReply',
    );
    return ControlRecoverySequenceReply.fromWire(reply);
  }

  Future<Map<String, Object?>> status() async {
    if (_completionSealed || (_admissionSealed && _identity == null)) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    _controlAttempted = true;
    return _readStatus();
  }

  Future<Map<String, Object?>> _readStatus() async {
    final state = await _rpc('status', {'protocol': 2}, 'observationReply');
    final identity = <String, Object?>{
      'protocol': 2,
      for (final key in ['ledgerEpoch', 'processEpoch', 'rootId'])
        key: state[key],
    };
    if (_identity != null && !_equal(_identity, identity)) {
      throw const ControlV2ProtocolError('attachment_changed');
    }
    _identity ??= Map.unmodifiable(identity);
    _completionDescriptor = state['completionSession'] as Map<String, Object?>;
    onStatus?.call(state);
    return state;
  }

  Future<Map<String, Object?>> laneSnapshot(String lane) async {
    if (_identity == null) await status();
    final reply = await _rpc('laneSnapshot', {
      ..._identity!,
      'lane': lane,
    }, 'laneSnapshotReply');
    for (final key in _identity!.keys) {
      if (reply[key] != _identity![key]) {
        throw const ControlV2ProtocolError('snapshot_attachment');
      }
    }
    if (reply['lane'] != lane) {
      throw const ControlV2ProtocolError('snapshot_lane');
    }
    return reply['state'] as Map<String, Object?>;
  }

  Future<ControlV2Result> execute(ControlRequestIntent intent) {
    if (_completionSealed && !intent.retired) {
      return Future.error(const ControlV2Wait('engine_scope_closed'));
    }
    return _serial(intent, () => _execute(intent));
  }

  /// Cancels only the transport. The original consumer must synchronously keep
  /// any semantic outcome/cleanup duty; cancellation never erases that duty.
  Future<ControlV2Result?> cancelUnaccepted(ControlRequestIntent intent) {
    _owns(intent);
    if (intent._cancel == null) {
      throw const ControlV2ProtocolError('cancellation_consumer_required');
    }
    intent._cancelRequested = true;
    return _serial(intent, () => _cancelOriginal(intent));
  }

  Future<ControlV2Result?> _cancelOriginal(ControlRequestIntent intent) async {
    if (intent._retired) return intent._result?._replay();
    if (intent._unassignedCancelConfirmed) {
      await _ackUnassignedCancellation(intent);
      return null;
    }
    if (intent._consumption != null) {
      await _consumeAndAck(intent);
      return intent._result?._replay();
    }
    if (intent._ticket == null && !intent._issueAttempted) {
      // Same serial, before any issue send: no native ordinal/request exists.
      // A lost issue response does NOT satisfy this branch.
      intent._cancel!(intent);
      intent._consumption = ControlConsumption.observed;
      _retire(intent);
      return null;
    }
    final current = _pending[intent.lane];
    if (current != null && !identical(current, intent)) {
      throw const ControlV2Wait('unresolved_lane_head');
    }
    _pending[intent.lane] = intent;
    await _issue(intent); // same issue args only if delivery was unknown
    Map<String, Object?>? resolved;
    if (intent._handle == null) {
      Map<String, Object?>? cancelled;
      try {
        cancelled = await _rpc('cancelUnaccepted', {
          'ticket': intent._ticket!,
          'unassignedPhase': 'cancel',
        }, 'transportReply');
      } on ControlV2NativeError catch (error) {
        // A real assignment/execute won. This is not cancellation proof.
        // Resolve ONLY the original prepared sequence; never stage while closing.
        if (error.code != 'InvalidTransition' ||
            error.accepted != false ||
            intent._expectedNext == null) {
          rethrow;
        }
        final reply = await _rpc('resolveRequest', {
          'ticket': intent._ticket!,
          'expectedNext': intent._expectedNext!,
        }, 'transportReply');
        final disposition = reply['disposition'];
        if (!{
          'PreparedMine',
          'AcceptedMine',
          'Cancelled',
        }.contains(disposition)) {
          throw ControlV2Wait(disposition as String);
        }
        _adoptHandle(intent, reply);
        resolved = disposition == 'PreparedMine' ? null : reply;
      }
      if (cancelled != null) {
        _validateUnassignedCancellation(intent, cancelled, 'Cancelled');
        intent._unassignedCancelConfirmed = true;
        // ACK errors belong to this phase, never to the stage-winner branch.
        await _ackUnassignedCancellation(intent);
        return null;
      }
    } else {
      resolved = await _prepare(intent);
    }
    final reply =
        resolved ??
        await _rpc('cancelUnaccepted', {
          'handle': intent._handle!,
        }, 'transportReply');
    if (reply['disposition'] == 'Cancelled') {
      _adoptHandle(intent, reply);
      intent._cancel!(intent);
      intent._consumption = ControlConsumption.observed;
    } else {
      final result = _businessResult(intent, reply);
      if (result.grant || !result.replayed) {
        throw const ControlV2ProtocolError('cancel_replay_grant');
      }
      intent._consumption = intent._reduce(intent, result);
      intent._result = result;
    }
    await _consumeAndAck(intent);
    return intent._result;
  }

  void _validateUnassignedCancellation(
    ControlRequestIntent intent,
    Map<String, Object?> reply,
    String disposition,
  ) {
    if (reply['disposition'] != disposition ||
        reply['grant'] != false ||
        reply['accepted'] != true ||
        reply['intentState'] != 'retired' ||
        reply.containsKey('handle') ||
        !_equal(reply['ticket'], intent._ticket)) {
      throw const ControlV2ProtocolError('unassigned_cancel_reply');
    }
  }

  Future<void> _ackUnassignedCancellation(ControlRequestIntent intent) async {
    if (intent._consumption == null) {
      intent._cancel!(
        intent,
      ); // original synchronous semantic registration first
      intent._consumption = ControlConsumption.observed;
    }
    final ack = await _rpc('cancelUnaccepted', {
      'ticket': intent._ticket!,
      'unassignedPhase': 'ack',
    }, 'transportReply');
    _validateUnassignedCancellation(intent, ack, 'Acked');
    _retire(intent); // no seq, business receipt, consumeRequest or ackRequest
  }

  void _retire(ControlRequestIntent intent) {
    if (intent._retired) return;
    intent._retired = true;
    if (identical(_pending[intent.lane], intent)) _pending.remove(intent.lane);
    onRetired?.call();
  }

  /// A product source explicitly provides its semantic cancellation consumer.
  /// Assigned non-retryable rollback uses the original handle. Native closing
  /// with an original ticket uses native's authoritative unassigned predicate;
  /// an assignment winner is resolved rather than guessed absent. Other unknown
  /// commits and transient storage failures retain the original request.
  Future<ControlV2Result> executeOwned(ControlRequestIntent intent) async {
    try {
      return await execute(intent);
    } on ControlV2NativeError catch (error) {
      final assignedRollback =
          intent._handle != null && error.accepted == false && !error.retryable;
      final closingTicket =
          intent._ticket != null &&
          intent._handle == null &&
          error.code == 'CompletionPending';
      if (intent._cancel == null ||
          intent._consumption != null ||
          (!assignedRollback && !closingTicket)) {
        rethrow;
      }
      intent._rejection ??= error;
      final committed = await cancelUnaccepted(intent);
      if (committed != null) return committed;
      rethrow;
    }
  }

  Future<T> _serial<T>(ControlRequestIntent intent, Future<T> Function() run) {
    _owns(intent);
    final predecessor = _tails[intent.lane] ?? Future<void>.value();
    final finished = Completer<void>();
    _tails[intent.lane] = finished.future;
    return () async {
      await predecessor;
      try {
        return await run();
      } finally {
        finished.complete();
        if (identical(_tails[intent.lane], finished.future)) {
          _tails.remove(intent.lane);
        }
      }
    }();
  }

  Future<ControlV2Result> _execute(ControlRequestIntent intent) async {
    if (intent._rejection != null || intent._cancelRequested) {
      final committed = await _cancelOriginal(intent);
      if (committed != null) return committed._replay();
      throw intent._rejection ?? const ControlV2Wait('intent_cancelled');
    }
    if (intent._retired) {
      final result = intent._result;
      if (result == null) throw const ControlV2Wait('retired_without_result');
      return result._replay();
    }
    if (_admissionSealed &&
        intent.lane == 'work' &&
        intent._issueArgs == null &&
        intent._dbObservation == null) {
      throw const ControlV2Wait('admission_sealed');
    }
    intent._dbObservation?.payloadFor(this);
    final current = _pending[intent.lane];
    if (current != null && !identical(current, intent)) {
      throw const ControlV2Wait('unresolved_lane_head');
    }
    _pending[intent.lane] = intent;
    final alreadyReduced = intent._consumption != null;
    if (!alreadyReduced) {
      await _issue(intent);
      if (intent._cancelRequested ||
          (_admissionSealed &&
              intent.lane == 'work' &&
              intent._cancel != null &&
              intent._dbObservation == null)) {
        intent._cancelRequested = true;
        final committed = await _cancelOriginal(intent);
        if (committed != null) return committed;
        throw const ControlV2Wait('intent_cancelled');
      }
      final resolved = await _prepare(intent);
      final wire =
          resolved ??
          await _rpc('executeRequest', {'handle': intent._handle!}, null);
      final result = _businessResult(intent, wire);
      // A throwing reducer leaves the intent unresolved. Resumption obtains a
      // native replay (grant=false), never delivers the original grant again.
      final consumption = intent._reduce(intent, result);
      intent._result = result;
      intent._consumption = consumption;
    }
    await _consumeAndAck(intent);
    return alreadyReduced ? intent._result!._replay() : intent._result!;
  }

  Future<void> _issue(ControlRequestIntent intent) async {
    if (intent._ticket != null) return;
    if (intent._issueArgs == null) {
      final state = await status();
      intent._issueArgs = Map.unmodifiable({
        ..._identity!,
        'producer': 'dartRoot',
        'producerCapability': state['producerCapability'],
        'intentOrdinal': (state['nextIntentOrdinal'] as Map)[intent.lane],
        'intentNonce': intent.nonce,
        'consumerOwner': intent.consumerOwner,
        'lane': intent.lane,
        // Absent = UNKNOWN. Never retried without the field (D240).
        if (intent.purpose == ControlIntentPurpose.bootstrap)
          'purpose': 'bootstrap',
      });
    }
    intent._issueAttempted = true; // before the first asynchronous issue send
    final issued = await _rpc(
      'issueIntentTicket',
      intent._issueArgs!,
      'transportReply',
    );
    if (issued['disposition'] != 'IssuedMine' || issued['ticket'] is! Map) {
      throw const ControlV2Wait('ticket_not_issued');
    }
    final ticket = issued['ticket'] as Map<String, Object?>;
    for (final e in intent._issueArgs!.entries) {
      if (ticket[e.key] != e.value) {
        throw const ControlV2ProtocolError('issuer_binding');
      }
    }
    // Native cannot add or drop the label: the signed core carries purpose
    // exactly when it was requested.
    if (ticket.containsKey('purpose') !=
        intent._issueArgs!.containsKey('purpose')) {
      throw const ControlV2ProtocolError('issuer_binding');
    }
    intent._ticket = ticket;
  }

  /// Returns an already committed result from resolve/stage, otherwise leaves
  /// exactly one native-issued handle ready to execute. No local ++seq exists.
  Future<Map<String, Object?>?> _prepare(ControlRequestIntent intent) async {
    if (intent._stageAttempted) {
      final reply = await _rpc('resolveRequest', {
        'ticket': intent._ticket!,
        'expectedNext': intent._expectedNext!,
      }, 'transportReply');
      final state = reply['disposition'];
      if (state == 'NotPreparedThisIntent') {
        _unassigned(intent, reply);
        intent._stageAttempted = false;
      } else if (state == 'PreparedMine' ||
          state == 'AcceptedMine' ||
          state == 'Cancelled') {
        _adoptHandle(intent, reply);
        return state == 'PreparedMine' ? null : reply;
      } else {
        throw ControlV2Wait(state as String);
      }
    }
    final snapshot = await laneSnapshot(intent.lane);
    if (snapshot['sequenceExhausted'] == true) {
      throw const ControlV2Wait('SequenceExhausted');
    }
    if (snapshot['headState'] != 'empty') {
      throw const ControlV2Wait('native_lane_head_busy');
    }
    intent._expectedNext = snapshot['nextSeq'] as int;
    intent._stageAttempted = true; // before the first asynchronous send
    final reply = await _rpc('stageRequest', {
      'ticket': intent._ticket!,
      'expectedNext': intent._expectedNext!,
      'command': intent.command,
    }, 'transportReply');
    if (reply['disposition'] == 'NotPreparedThisIntent') {
      _unassigned(intent, reply);
      intent._stageAttempted = false;
      // Re-evaluation keeps the same intent/ticket. The caller may re-enter;
      // no automatic polling/backoff replaces the native disposition.
      throw const ControlV2Wait('NotPreparedThisIntent');
    }
    if (reply['disposition'] != 'PreparedMine' &&
        reply['disposition'] != 'AcceptedMine') {
      throw ControlV2Wait(reply['disposition'] as String);
    }
    _adoptHandle(intent, reply);
    return reply['disposition'] == 'AcceptedMine' ? reply : null;
  }

  void _unassigned(ControlRequestIntent intent, Map reply) {
    if (intent._handle != null ||
        reply['intentState'] != 'unassigned' ||
        !_equal(reply['ticket'], intent._ticket)) {
      throw const ControlV2ProtocolError('unassigned_proof');
    }
  }

  void _adoptHandle(ControlRequestIntent intent, Map reply) {
    final handle = reply['handle'];
    _contract.validate('requestHandle', handle);
    final h = handle as Map<String, Object?>;
    for (final e in intent._ticket!.entries) {
      if (h[e.key] != e.value) {
        throw const ControlV2ProtocolError('handle_owner');
      }
    }
    if (h.containsKey('purpose') != intent._ticket!.containsKey('purpose')) {
      throw const ControlV2ProtocolError('handle_owner');
    }
    if (h['seq'] != intent._expectedNext ||
        h['digest'] !=
            _contract.digest(
              intent._ticket!,
              h['seq'] as int,
              intent.command,
            )) {
      throw const ControlV2ProtocolError('handle_command');
    }
    if (intent._handle != null && !_equal(intent._handle, h)) {
      throw const ControlV2ProtocolError('handle_reassigned');
    }
    intent._handle ??= h;
  }

  ControlV2Result _businessResult(
    ControlRequestIntent intent,
    Map<String, Object?> wire,
  ) {
    final Map reply;
    if (wire.containsKey('disposition')) {
      _contract.validate('transportReply', wire);
      if (wire['disposition'] != 'AcceptedMine') {
        throw ControlV2Wait(wire['disposition'] as String);
      }
      _adoptHandle(intent, wire);
      if (wire['reply'] is! Map) {
        throw const ControlV2ProtocolError('accepted_result_missing');
      }
      reply = wire['reply'] as Map;
    } else {
      reply = wire;
    }
    _contract.validate('businessReply', reply);
    if (reply['businessMethod'] != intent.method) {
      throw const ControlV2ProtocolError('result_method');
    }
    return ControlV2Result._(
      intent.method,
      reply['result'] as Map<String, Object?>,
    );
  }

  Future<void> _consumeAndAck(ControlRequestIntent intent) async {
    if (!intent._consumedNative) {
      final consumed = await _rpc('consumeRequest', {
        'handle': intent._handle!,
        'consumption': intent._consumption!.wire,
      }, 'transportReply');
      if (consumed['disposition'] != 'Consumed') {
        throw ControlV2Wait(consumed['disposition'] as String);
      }
      intent._consumedNative = true;
    }
    final ack = await _rpc('ackRequest', {
      'handle': intent._handle!,
    }, 'transportReply');
    if (!const {'Acked', 'AlreadyAcked'}.contains(ack['disposition'])) {
      throw ControlV2Wait(ack['disposition'] as String);
    }
    _retire(intent);
    // The live broker holds no historical nonce/request map after ACK. The
    // caller's immutable object alone retains its original retired identity.
  }

  Future<Map<String, Object?>> _rpc(
    String method,
    Map<String, Object?> args,
    String? definition,
  ) async {
    if (_completionSealed && method != 'finishOwnedScope') {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final done = Completer<void>();
    _activeCalls.add(done.future);
    if (method == 'finishOwnedScope' && _equal(args, _ownedFinishArgs)) {
      _completionDeliveries.add(done.future);
    }
    try {
      return await _rpcRaw(method, args, definition);
    } finally {
      _activeCalls.remove(done.future);
      _completionDeliveries.remove(done.future);
      done.complete();
    }
  }

  Future<Map<String, Object?>> _rpcRaw(
    String method,
    Map<String, Object?> args,
    String? replyDefinition,
  ) async {
    _contract.validate('args_$method', args);
    final call = RuntimeDiagnostics.nextCall();
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.call,
      channel: RuntimeDiagChannel.campaignControlV2,
      method: method,
      call: call,
    );
    final finalDelivery =
        method == 'finishOwnedScope' &&
        _ownedFinishProof?.binding.kind == 'engine';
    if (finalDelivery) {
      _foregroundRpcCall = call;
      _foregroundRpcObserved = false;
    }
    try {
      final reply = await _rpcWire(method, args, replyDefinition);
      if (!finalDelivery || !_foregroundRpcObserved) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          RuntimeDiagStage.reply,
          channel: RuntimeDiagChannel.campaignControlV2,
          method: method,
          call: call,
          code: reply['code'] is String ? reply['code'] as String : null,
        );
      }
      if (finalDelivery) _foregroundRpcObserved = true;
      return reply;
    } catch (error) {
      if (!finalDelivery || !_foregroundRpcObserved) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel,
          RuntimeDiagStage.error,
          channel: RuntimeDiagChannel.campaignControlV2,
          method: method,
          call: call,
          code: error is ControlV2NativeError
              ? error.code
              : error is PlatformException
              ? error.code
              : error is ControlV2ProtocolError
              ? 'ProtocolUnknown'
              : null,
          error: error,
        );
      }
      if (finalDelivery) _foregroundRpcObserved = true;
      rethrow;
    }
  }

  Future<Map<String, Object?>> _rpcWire(
    String method,
    Map<String, Object?> args,
    String? replyDefinition,
  ) async {
    Map<Object?, Object?>? raw;
    try {
      raw = await _invoke(method, args);
    } on PlatformException catch (error) {
      // Native error details must carry explicit accepted=false/null. A platform
      // message string cannot establish rollback or authorize new issuance.
      final details = error.details;
      if (details is Map) {
        _contract.validate('error', details);
        if (details['code'] != error.code) {
          throw const ControlV2ProtocolError('error_code');
        }
        throw ControlV2NativeError(
          error.code,
          details['accepted'] as bool?,
          details['retryable'] as bool,
        );
      }
      rethrow;
    }
    if (raw == null) throw const ControlV2ProtocolError('missing_reply');
    final result = controlV2Freeze(raw) as Map<String, Object?>;
    if (result.containsKey('accepted') && result.containsKey('retryable')) {
      _contract.validate('error', result);
      throw ControlV2NativeError(
        result['code'] as String,
        result['accepted'] as bool?,
        result['retryable'] as bool,
      );
    }
    if (replyDefinition != null) _contract.validate(replyDefinition, result);
    return result;
  }

  /// Retry only the immutable original consumers. No new nonce/sequence or
  /// transfer of a pending owner's obligation is possible through this entry.
  Future<void> retryPendingRequests() async {
    Object? failure;
    StackTrace? trace;
    for (final intent in List<ControlRequestIntent>.of(_pending.values)) {
      try {
        if (_admissionSealed &&
            intent.lane == 'work' &&
            intent._cancel != null &&
            intent._consumption == null) {
          await cancelUnaccepted(intent);
        } else {
          await executeOwned(intent);
        }
      } catch (error, stack) {
        // Confirmed semantic cancellation has delivered its error to the
        // original caller. An unrelated entrance must not replay that failure.
        if (intent.cancelled &&
            (intent._rejection != null || intent._cancelRequested)) {
          continue;
        }
        failure ??= error;
        trace ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  }

  void _owns(ControlRequestIntent intent) {
    if (!identical(intent._transport, this)) {
      throw const ControlV2ProtocolError('foreign_local_consumer');
    }
  }

  bool _equal(Object? a, Object? b) =>
      controlV2Canonical(a) == controlV2Canonical(b);
}
