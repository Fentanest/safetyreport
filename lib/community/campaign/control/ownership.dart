// M1f 소유·관찰 판정 (Astra reports/m1f-ownership-rule-astra.md 구현).
//
// 핵심: "응답을 받은 호출 ≠ resource의 실행 소유자 ≠ Worker engine의 최종 완료 담당자".
// code×grant×replayed만으로 소유자를 정하지 않는다. 그 응답이 어느 로컬 논리 연산의 어느 요청에 대한
// 것인지를 engine 단위 [OwnershipBroker] 하나가 기록하고, End/Close/abandon/Worker finish는 broker만
// 만들 수 있는 sealed 증거(capability/proof)가 있어야 발행한다. 관찰 응답은 소유권을 새로 만들지도
// 없애지도 않는다.
library;

import 'dart:async';
import 'dart:convert';

import '../../diagnostics/runtime_diagnostics.dart';

import 'control_types.dart';
import '../../auth/auth_commit_fence.dart' show AuthDbObservation;
import '../../auth/shared_scope_types.dart' show SharedOwnedActivity;
import 'control_v2_codec.dart';
import '../../../services/file_storage.dart'
    show ControlStorageScope, ControlStorageCloseAck;

import 'control_v2_transport.dart';

part 'owned_completion.dart';
part 'db_observation.dart';

enum OpKind { unit, driver, write, protected, bootstrap, barrier }

enum OpOrigin { createdHere, importedClaim, childOf }

/// 규칙 §2.2의 실제 수명 상태.
enum OpPhase {
  awaitAllocation,
  reservedOwned,
  awaitEnter,
  grantedNoBody,
  actualRunning,
  workQuiescent,

  /// Bootstrap: the owner's native end request (original capability, fixed requestId) is in flight.
  endInFlight,
  cleanupPending,
  closedOwned,
  observer,
  unknown,
}

/// 시작 래치: 한 resource에는 한 startLatch만 있고 start/suppress는 상호 배타적 CAS다.
enum StartLatch { neverStarted, started, suppressed }

/// 규칙 §3.2/§8.1 분류 결과.
enum EnterKind {
  /// N2: 자기 요청의 최초 grant. startLatch CAS를 이긴 호출만 1회 실행.
  fresh,

  /// N4: 자기 미확정 enter 요청의 최초 grant 재생 + 원 startLatch NeverStarted → 봉인 완료.
  ownedLostGrantNoBody,

  /// 관찰/거절(재생 포함). 어떤 종료 권한도 만들지 않는다.
  observed,

  /// 이미 시작된 원 실행의 재생 관찰.
  joinOriginal,

  /// 형식 오류·모순·증거 없음. 무변경 보존.
  unknown,
}

// ---------------------------------------------------------------------------
// sealed 증거: 생성자가 library-private이라 이 파일 밖에서 위조할 수 없다.
// ---------------------------------------------------------------------------

/// 이 논리 연산의 고유 reserve/begin 요청이 만든 예약 소유 증거. raw handle·claim으로는 만들 수 없다.
class ReservationCapability {
  ReservationCapability._(this.opId);
  final String opId;
}

/// 원 action/DB open/SQL/HTTP/child가 한 번도 시작되지 않았고 start가 영구 봉인됐다는 증거.
class NeverStartedOwnedProof {
  NeverStartedOwnedProof._(this.broker, this.operation);
  final OwnershipBroker broker;
  final OperationRecord operation;
  String get opId => operation.opId;
}

/// 자기 actual Future와 등록 child/resource가 모두 settled됐다는 증거.
class WorkQuiescentProof {
  WorkQuiescentProof._(this.broker, this.operation, this.version);
  final OwnershipBroker broker;
  final OperationRecord operation;
  final int version;
  String get opId => operation.opId;
}

/// Worker finish(resourcesEnded:true)를 보낼 수 있는 유일한 증거. broker만 만든다.
class WorkerCompletionProof {
  WorkerCompletionProof._(this.sessionKey, this.mode, this.claimedHandle);
  final String sessionKey;
  final WorkerMode mode;
  final String? claimedHandle;
}

enum WorkerMode { claimed, bootstrap, legacy }

/// A foreground bootstrap owner's end obligation, fixed when native Granted the capability: the original
/// capability, the ORIGINAL ledger/process epochs and one requestId. Every re-send uses exactly these.
class BootstrapEnd {
  const BootstrapEnd({
    required this.capability,
    required this.requestId,
    required this.ledgerEpoch,
    required this.processEpoch,
  });
  final String capability, requestId, ledgerEpoch, processEpoch;
}

/// 한 논리 연산. broker 밖에서는 읽기 전용으로만 쓴다.
class OperationRecord {
  OperationRecord._({
    required this.opId,
    required this.kind,
    required this.origin,
    required this.resourceId,
    required this.dbUuid,
    this.parent,
    this.nativeIdentity = const {},
  });

  final String opId;
  final OpKind kind;
  final OpOrigin origin;
  final String? resourceId;
  final String dbUuid;
  final OperationRecord? parent;
  final Map<String, String?> nativeIdentity;
  String? consumerOwner;
  bool admissionsSealed = false,
      terminalConfirmed = false,
      nativeEntered = false;
  int? closeWorkVersion;
  ControlRequestIntent? allocationIntent, enterIntent, closeIntent;

  OpPhase phase = OpPhase.awaitAllocation;
  StartLatch startLatch = StartLatch.neverStarted;

  /// 이 연산이 직접 만든 예약이면 non-null (broker만 설정).
  ReservationCapability? reservation;

  /// 앞선 enter 시도가 있었고 그 응답이 불명이었다(예외/무응답).
  bool uncertainEnter = false;
  RequestRecord? allocationRequest;
  String? enterRequestId;

  /// 실제 action Future(등록 후 설정). 있으면 [phase]는 actualRunning.
  Future<Object?>? actual;
  int pendingWork = 0;
  int workVersion = 0;
  final List<Future<Object?>> children = [];

  /// 이 연산 아래에 등록된 자식 연산(unit/write/protected). driver 종료 proof의 조건이다.
  final List<OperationRecord> childOps = [];

  /// driver가 최종 계획(Published/ScheduleWait ended)으로 이미 종료됐다.
  bool terminalByPlan = false;

  /// 이 연산의 종료가 확인됐다(Ended/Closed).
  bool get closed => phase == OpPhase.closedOwned;

  Object? pendingReason;

  /// 종료를 확인하지 못했을 때 같은 소유자가 다시 시도하는 정리(exact method 확인 포함).
  Future<bool> Function()? cleanup;
  Future<void> Function()? beforeClose;

  /// Bootstrap only: the fixed native end request (set before the first await of the end).
  BootstrapEnd? bootstrapEnd;
  Future<bool>? _cleanupFlight;

  /// 네이티브 resource 하나에 owner 하나: owner 완료 알림.
  final Completer<void> ownerDone = Completer<void>();

  bool get isOwner => phase != OpPhase.observer && phase != OpPhase.unknown;
}

/// Read-only view of the EXISTING original bootstrap source. Observation creates
/// neither a request nor an I/O lifetime; absent pre-grant slots stay absent.
final class BootstrapSourceObservation {
  BootstrapSourceObservation._(this._source);
  final OperationRecord _source;
  ControlRequestIntent? get originalRequest => _source.allocationIntent;
  Future<void>? get actual => _source.actual;
  int get actualWorkCount => _source.pendingWork;
  bool get closed => _source.closed;
}

enum WorkerFinishPhase {
  active,
  completionReady,
  finishInFlight,
  finishPending,
  finished,
}

/// Immutable wire request identity. Re-observation never changes its original owner.
class RequestRecord {
  RequestRecord(this.method, this.requestId, this.args, this.owner);
  final String method, requestId, args;
  final OperationRecord? owner;
  bool unresolved = true;
}

class WorkerSession {
  WorkerSession._(this.key, this.mode, this.claimedHandle);
  NativeCompletionBinding? nativeBinding;
  final String key;
  final WorkerMode mode;
  final String? claimedHandle;
  WorkerFinishPhase finishPhase = WorkerFinishPhase.active;
  bool get finishSent => finishPhase == WorkerFinishPhase.finished;
  String? finishOutcome;
  WorkerCompletionProof? finishProof;

  /// 이 session이 소유한 연산 (모두 ClosedOwned여야 proof가 만들어진다).
  final List<OperationRecord> ownedOps = [];

  /// 소유 증거 없이 받은 claim/handle 수 (남아 있으면 proof 불가).
  int unownedClaimRefs = 0;

  /// bootstrap: 자기 capability I/O가 시작된 적이 있는가 / 끝났는가.
  bool bootstrapIoStarted = false;
  bool bootstrapIoEnded = false;
  bool bootstrapEmptyScope = false;
}

// ---------------------------------------------------------------------------
// Worker dispatch 결과 (문자열이 아닌 typed 값)
// ---------------------------------------------------------------------------

sealed class DispatchResult {
  const DispatchResult();
}

/// 소유 종료 증거가 있는 완료. 유일한 finish sender가 이것으로만 resourcesEnded:true를 직렬화한다.
class OwnedTerminal extends DispatchResult {
  const OwnedTerminal(this.outcome, this.proof);
  final String outcome;
  final WorkerCompletionProof proof;
}

/// 소유한 의무가 아직 남았다(원 owner가 계속 추적). finish 전송 0.
/// Actual dispatch completed; the sole encoder still obtains fresh original
/// source/native completion evidence. This outcome carries no End authority.
final class OwnedDispatchOutcome extends DispatchResult {
  const OwnedDispatchOutcome(this.outcome);
  final String outcome;
}

class OwnedPending extends DispatchResult {
  const OwnedPending(this.reason);
  final String reason;
}

/// 다른 실행에 대한 관찰만 했다. finish 전송 0.
class Observed extends DispatchResult {
  const Observed(this.reason);
  final String reason;
}

class NotAdmitted extends DispatchResult {
  const NotAdmitted(this.reason);
  final String reason;
}

// ---------------------------------------------------------------------------
// broker
// ---------------------------------------------------------------------------

class OwnershipBroker {
  /// engine(isolate) 단위 하나. 시험은 [resetEngineForTest]로 비운다.
  static OwnershipBroker engine = OwnershipBroker();
  static void resetEngineForTest() => engine = OwnershipBroker();

  late final ControlStorageScope _relatedStorage = ControlStorageScope.create(
    onCompletionProgress: _notifyCompletionProgress,
  );
  final _completionProgress = StreamController<int>.broadcast(sync: true);
  int _completionProgressRevision = 0;

  /// Observation-only wakeups from original actual/source/cleanup progress.
  /// Listening cannot publish progress, mint proof or admit an operation.
  Stream<int> get completionProgress => _completionProgress.stream;
  void _notifyCompletionProgress() {
    _completionProgressRevision++;
    if (_completionProgress.hasListener) {
      _completionProgress.add(_completionProgressRevision);
    }
  }

  late final OriginalRelatedCloseSource relatedCloseSource =
      OriginalRelatedCloseSource._(this, _relatedStorage);
  final Set<Future<void>> _rootInvocations = {}, _finalizers = {};
  bool _engineSealed = false;
  int _ownerRevision = 0;
  NativeCompletionBinding? _nativeBinding;
  NativeCompletionBinding? get nativeCompletionBinding => _nativeBinding;
  Future<OwnedCompletionResult>? _completionFlight;
  OwnedCompletionResult? _ownedCompletion;
  ControlV2Transport? _transport;
  bool _foregroundProgressArmed = false;

  /// Receive-only registration; it cannot create a native root or grant work.
  void armForegroundCompletionProgress() {
    _foregroundProgressArmed = true;
    _transport?.installForegroundCompletionProgress();
  }

  /// Every client in this engine uses the same two lane queues and unresolved
  /// intent registry. NativeDispatcher shares the native arbiter, not this map.
  ControlV2Transport controlTransport({
    ControlV2Invoker? invoke,
    String Function()? newNonce,
  }) {
    if (_engineSealed && _transport == null) {
      throw const ControlV2Wait('engine_scope_closed');
    }
    final transport = _transport ??= ControlV2Transport(
      invoke ?? controlV2MethodChannelInvoker(),
      newNonce: newNonce ?? controlV2NewNonce,
      onStatus: _observeControlStatus,
      onRetired: _notifyCompletionProgress,
      onNativeProgress: _notifyCompletionProgress,
    );
    if (_foregroundProgressArmed) {
      transport.installForegroundCompletionProgress();
    }
    return transport;
  }

  void observeWorkerReady(Map<String, Object?> ready) {
    ControlV2Contract.instance.validate('workerReadyReply', ready);
    final descriptor = Map<String, Object?>.from(
      ready['completionSession'] as Map,
    );
    if (descriptor['runId'] != ready['run_id']) {
      throw const ControlV2ProtocolError('worker_run_mismatch');
    }
    _acceptNativeBinding(
      NativeCompletionBinding._(
        Map.unmodifiable(descriptor),
        ready['controlBinding'] == null
            ? null
            : Map.unmodifiable(
                Map<String, Object?>.from(ready['controlBinding'] as Map),
              ),
      ),
    );
  }

  Future<T> runOwnedSource<T>(Future<T> Function() rawStart) =>
      _runOwnedSource(rawStart, completionFinalizer: false);

  /// The finish attempt is enrolled normally, but its own success/failure is
  /// not independent progress that may recursively retry itself.
  Future<T> runOwnedCompletionFinalizer<T>(Future<T> Function() rawStart) =>
      _runOwnedSource(rawStart, completionFinalizer: true);

  Future<T> _runOwnedSource<T>(
    Future<T> Function() rawStart, {
    required bool completionFinalizer,
  }) {
    if (_engineSealed) {
      return Future.error(const ControlV2Wait('engine_scope_closed'));
    }
    final done = Completer<void>();
    _rootInvocations.add(done.future);
    _ownerRevision++;
    final actual = completionFinalizer
        ? _relatedStorage.runCompletionFinalizer(rawStart)
        : _relatedStorage.run(rawStart);
    return actual.whenComplete(() {
      _rootInvocations.remove(done.future);
      _ownerRevision++;
      done.complete();
      if (!completionFinalizer) _notifyCompletionProgress();
    });
  }

  int _identitySources = 0;
  Future<T> runIdentitySource<T>(Future<T> Function() rawStart) {
    _identitySources++;
    return runOwnedSource(rawStart).whenComplete(() {
      _identitySources--;
    });
  }

  /// Local original-owner observation only; no status/get/native/file access.
  SharedOwnedActivity inspectSharedActivity() {
    if (_identitySources > 0 ||
        _bootstraps.isNotEmpty ||
        _byResource.values.any(
          (op) =>
              op.isOwner &&
              (op.kind == OpKind.protected || op.kind == OpKind.barrier),
        )) {
      return SharedOwnedActivity.identityTransition;
    }
    if (_rootInvocations.isNotEmpty ||
        _byResource.values.any((op) => op.isOwner) ||
        (_transport?.pendingCount ?? 0) > 0) {
      return SharedOwnedActivity.ordinary;
    }
    return SharedOwnedActivity.none;
  }

  Future<T> runRelatedActual<T>(Future<T> Function() rawStart) =>
      _relatedStorage.run(rawStart);

  Future<OwnedCompletionResult> prepareOwnedCompletion(
    NativeCompletionBinding? binding, {
    WorkerSession? worker,
    OriginalRelatedCloseSource? closeSource,
  }) {
    final cached = _ownedCompletion;
    if (cached != null) {
      if (cached.proof == null || cached.proof!._current) {
        return Future.value(cached);
      }
      return Future.value(
        OwnedCompletionResult._(
          OwnedCompletionState.pending,
          reason: 'completion_source_changed',
        ),
      );
    }
    if (_completionFlight != null) return _completionFlight!;
    if (binding != null &&
        (_nativeBinding == null || !binding._sameSession(_nativeBinding!))) {
      return Future.value(
        OwnedCompletionResult._(
          OwnedCompletionState.pending,
          reason: 'foreign_completion_binding',
        ),
      );
    }
    if (worker != null && worker.unownedClaimRefs > 0) {
      return Future.value(
        OwnedCompletionResult._(
          OwnedCompletionState.pending,
          reason: 'unowned_worker_reference',
        ),
      );
    }
    final source = closeSource ?? relatedCloseSource;
    if (!identical(source, relatedCloseSource) ||
        (worker != null && !ownsWorkerSession(worker))) {
      return Future.value(
        OwnedCompletionResult._(
          OwnedCompletionState.pending,
          reason: 'foreign_completion_source',
        ),
      );
    }
    if (!_engineSealed) {
      _engineSealed = true;
      _ownerRevision++;
    }
    _relatedStorage.seal();
    _transport?.sealAdmission();
    final done = Completer<OwnedCompletionResult>();
    final flight = done.future;
    _completionFlight = flight;
    Future<OwnedCompletionResult>.sync(
      () => _collectOwnedCompletion(source),
    ).then(
      (result) {
        _completionFlight = null;
        done.complete(result);
      },
      onError: (Object error, StackTrace stack) {
        _completionFlight = null;
        done.completeError(error, stack);
      },
    );
    return flight;
  }

  Future<OwnedCompletionResult> _collectOwnedCompletion(
    OriginalRelatedCloseSource source,
  ) async {
    OwnedCompletionResult pending(String reason, [Object? cause]) =>
        OwnedCompletionResult._(
          OwnedCompletionState.pending,
          reason: reason,
          cause: cause,
        );
    try {
      await _transport?.retryOriginalStatus();
      await _transport?.retryPendingRequests();
      while (_rootInvocations.isNotEmpty) {
        await Future.wait(_rootInvocations.toList());
      }
      for (final op in [..._byResource.values, ..._bootstraps]) {
        if (op.actual != null) {
          await op.actual!.then<void>((_) {}, onError: (_) {});
        }
      }
      for (final op in [
        ..._byResource.values,
        ..._bootstraps,
      ].reversed.toList()) {
        if (op.closed) continue;
        if (op.startLatch == StartLatch.neverStarted) trySuppress(op);
        final cleanup = op.cleanup;
        if (cleanup == null || !await cleanup()) {
          return pending('owned_cleanup_pending');
        }
      }
      await retryPendingCleanups();
      await _transport?.waitForCalls();
      if (_requests.values.any((request) => request.unresolved)) {
        return pending('original_request_pending');
      }
      final finalizer = Completer<void>();
      _finalizers.add(finalizer.future);
      _ownerRevision++;
      late RelatedCloseResult closed;
      try {
        closed = await source._close(OwnedCompletionCandidate._(this));
      } finally {
        _finalizers.remove(finalizer.future);
        _ownerRevision++;
        finalizer.complete();
      }
      if (closed is! _RelatedClosed) {
        return pending(
          'related_close_pending',
          (closed as _RelatedPending).cause,
        );
      }
      if (!_completionClear) return pending('owned_references_pending');
      final current = _nativeBinding;
      if (current == null) {
        if (_transport?.controlAttempted == true) {
          return pending('completion_binding_unknown');
        }
        _transport?.sealCompletion();
        return _ownedCompletion = OwnedCompletionResult._(
          OwnedCompletionState.noControlScope,
        );
      }
      final unused = !current.hasControlScope;
      if (unused && _transport?.controlAttempted == true) {
        return pending('completion_binding_unknown');
      }
      final proof = OwnedScopeCompletionProof._(
        this,
        current,
        controlV2NewNonce(),
        _ownerRevision,
        closed.ack,
        unused,
      );
      _transport?.sealCompletion();
      return _ownedCompletion = OwnedCompletionResult._(
        unused
            ? OwnedCompletionState.noControlScope
            : OwnedCompletionState.ready,
        proof: proof,
      );
    } catch (error) {
      return pending('owned_completion_pending', error);
    }
  }

  int _seq = 0;
  final Map<String, OperationRecord> _byResource = {};
  final List<OperationRecord> _pending = [];
  WorkerSession? _worker;
  bool get admissionsSealed =>
      _engineSealed ||
      _worker != null && _worker!.finishPhase != WorkerFinishPhase.active;
  WorkerSession? get pendingWorkerFinish =>
      _worker?.finishPhase == WorkerFinishPhase.finishPending ? _worker : null;
  Map<String, String?> nativeIdentity = const {};
  final Set<OperationRecord> _bootstraps = {};
  List<BootstrapSourceObservation> get bootstrapSources =>
      List.unmodifiable(_bootstraps.map(BootstrapSourceObservation._));
  final Map<String, RequestRecord> _requests = {};

  /// Method, immutable arguments (including native identity), and original owner are fixed
  /// before the transport await. A replay can observe this record, never reassign it.
  void recordRequest(
    String method,
    String requestId,
    Map<String, Object?> args, {
    OperationRecord? owner,
  }) {
    Object? canonical(Object? value) {
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()..sort();
        return {for (final k in keys) k: canonical(value[k])};
      }
      if (value is List) return value.map(canonical).toList();
      return value;
    }

    final encoded = jsonEncode(canonical(args));
    final prior = _requests[requestId];
    if (prior != null) {
      if (prior.method != method || prior.args != encoded) {
        throw StateError('request_identity_changed');
      }
      return;
    }
    final target = (args['permitId'] ?? args['handle']) as String?;
    _requests[requestId] = RequestRecord(
      method,
      requestId,
      encoded,
      owner ?? active(target),
    );
  }

  String prepareBootstrapRequest(OperationRecord op, String requestId) {
    if (!_bootstraps.contains(op) || op.allocationRequest != null) {
      throw StateError('bootstrap_request_already_bound');
    }
    recordRequest('beginBootstrap', requestId, {
      'protocol': 1,
      'requestId': requestId,
    }, owner: op);
    op.allocationRequest = _requests[requestId];
    op.actual = op.ownerDone.future;
    return requestId;
  }

  RequestRecord? requestRecord(String requestId) => _requests[requestId];

  void confirmRequest(String requestId) {
    _requests[requestId]?.unresolved = false;
  }

  bool get _unresolvedAdmission => _requests.values.any(
    (r) =>
        r.unresolved &&
        const {
          'beginBootstrap',
          'enterOrCoalesceDriver',
          'reserveUnit',
          'beginWrite',
          'beginProtected',
          'enterUnit',
          'enterWrite',
          'enterProtected',
        }.contains(r.method),
  );

  /// Engine-local bootstrap scope is registered before status/begin/open can yield.
  OperationRecord? beginBootstrapScope() {
    if (_bootstraps.isNotEmpty ||
        (_worker != null && _worker!.finishPhase != WorkerFinishPhase.active)) {
      return null;
    }
    final op = OperationRecord._(
      nativeIdentity: Map.unmodifiable(nativeIdentity),
      opId: _opId(),
      kind: OpKind.bootstrap,
      origin: OpOrigin.createdHere,
      resourceId: null,
      dbUuid: '',
    );
    _bootstraps.add(op);
    return op;
  }

  void endBootstrapScope(OperationRecord op) {
    _bootstraps.remove(op);
    markClosed(op);
  }

  /// Fixes the owner's end obligation to its bootstrap record BEFORE any end request is sent. [send] re-sends
  /// the same request (same requestId/arguments/original identity) and returns true only when native confirmed
  /// that capability is gone. The scope stays registered (no new bootstrap, no admission) until confirmed.
  void registerBootstrapEnd(
    OperationRecord op,
    BootstrapEnd end,
    Future<bool> Function() send,
  ) {
    if (op.kind != OpKind.bootstrap || !_bootstraps.contains(op)) {
      throw StateError('not_a_bootstrap_scope');
    }
    if (op.bootstrapEnd != null) {
      throw StateError('bootstrap_end_already_bound');
    }
    op.bootstrapEnd = end;
    op.cleanup = send;
  }

  /// Single-flight end attempt for one bootstrap record: concurrent callers (another load, the auth entrance
  /// retry) observe the same attempt. A confirmed end releases pending + scope together; anything else leaves
  /// the original obligation as CleanupPending.
  Future<bool> runBootstrapCleanup(OperationRecord op) {
    final inFlight = op._cleanupFlight;
    if (inFlight != null) return inFlight;
    final send = op.cleanup;
    if (op.closed || send == null) return Future.value(op.closed);
    final flight = () async {
      op.phase = OpPhase.endInFlight;
      try {
        if (await send()) {
          completeBootstrapCleanup(op);
          return true;
        }
        markCleanupPending(op, 'bootstrap_cleanup_pending');
        return false;
      } catch (e) {
        markCleanupPending(op, 'bootstrap_cleanup_pending');
        return false;
      } finally {
        op._cleanupFlight = null;
      }
    }();
    op._cleanupFlight = flight;
    return flight;
  }

  /// Confirmed bootstrap cleanup: pending record AND scope are released together.
  void completeBootstrapCleanup(OperationRecord op) {
    _bootstraps.remove(op);
    markClosed(op);
  }

  /// True while an unconfirmed bootstrap end obligation exists (new bootstrap I/O must not start).
  bool get bootstrapCleanupPending =>
      _pending.any((o) => o.kind == OpKind.bootstrap);

  /// Business phases exclude the outer orchestration Future. Register before action
  /// invocation, including synchronous re-entry, and invalidate every earlier proof.
  Future<T> runWork<T>(OperationRecord op, Future<T> Function() action) async {
    if (op.closed || op.admissionsSealed || admissionsSealed) {
      throw StateError('work_after_terminal');
    }
    op.pendingWork++;
    _ownerRevision++;
    op.workVersion++;
    op.phase = OpPhase.actualRunning;
    try {
      return await _relatedStorage.run(action);
    } finally {
      op.pendingWork--;
      _ownerRevision++;
      if (op.pendingWork == 0) op.phase = OpPhase.workQuiescent;
    }
  }

  bool validatesDriverProof(
    Object proof,
    String handle, {
    String? dbUuid,
    Map<String, String?>? identity,
  }) {
    final op = active(handle);
    if (op == null ||
        op.kind != OpKind.driver ||
        (dbUuid != null && op.dbUuid != dbUuid)) {
      return false;
    }
    if (identity != null &&
        op.nativeIdentity.entries.any((e) => identity[e.key] != e.value)) {
      return false;
    }
    if (proof is NeverStartedOwnedProof) {
      return identical(proof.broker, this) &&
          identical(proof.operation, op) &&
          proof.opId == op.opId &&
          op.startLatch == StartLatch.suppressed;
    }
    return proof is WorkQuiescentProof &&
        identical(proof.broker, this) &&
        identical(proof.operation, op) &&
        proof.version == op.workVersion &&
        op.pendingWork == 0 &&
        op.startLatch == StartLatch.started &&
        op.childOps.every((c) => c.closed || c.phase == OpPhase.observer);
  }

  String _opId() {
    _ownerRevision++;
    return 'op-${++_seq}';
  }

  OperationRecord? active(String? resourceId) =>
      resourceId == null ? null : _byResource[resourceId];

  List<OperationRecord> get pendingCleanups => List.unmodifiable(_pending);

  // -- 등록 ----------------------------------------------------------------

  /// 받은(claimed) handle. 같은 resource에 활성 owner가 있으면 null(= 관찰자).
  /// 이 값은 [ReservationCapability]가 아니다.
  OperationRecord? adoptClaim(String handle, String dbUuid, OpKind kind) {
    if (_byResource[handle] != null) return null;
    final op = OperationRecord._(
      nativeIdentity: Map.unmodifiable(nativeIdentity),
      opId: _opId(),
      kind: kind,
      origin: OpOrigin.importedClaim,
      resourceId: handle,
      dbUuid: dbUuid,
    )..phase = OpPhase.awaitEnter;
    _byResource[handle] = op;
    return op;
  }

  /// 이 논리 연산의 고유 reserve/begin 요청이 만든 예약. 응답이 자기 allocation 결과(Reserved/Granted,
  /// grant:false)일 때만 호출한다.
  /// 같은 resource에 이미 활성 owner가 있으면 null: 이 응답은 다른 연산의 allocation 관찰이다.
  OperationRecord? adoptReservation(
    String resourceId,
    String dbUuid,
    OpKind kind, {
    OperationRecord? parent,
    String? consumerOwner,
  }) {
    if (_byResource[resourceId] != null) return null;
    final op = OperationRecord._(
      nativeIdentity: Map.unmodifiable(nativeIdentity),
      opId: _opId(),
      kind: kind,
      origin: parent == null ? OpOrigin.createdHere : OpOrigin.childOf,
      resourceId: resourceId,
      dbUuid: dbUuid,
      parent: parent,
    );
    op.reservation = ReservationCapability._(op.opId);
    op.consumerOwner = consumerOwner;
    op.phase = OpPhase.reservedOwned;
    _byResource[resourceId] = op;
    parent?.childOps.add(op);
    return op;
  }

  // -- allocation 요청 기록 (§3.2 N8) ------------------------------------------
  final Set<String> _allocationRequests = {};

  /// 이 논리 연산이 보낸 reserve/begin/enterOrCoalesce 요청을 첫 await 전에 기록한다.
  String registerAllocationRequest(String requestId) {
    _allocationRequests.add(requestId);
    return requestId;
  }

  /// allocation 응답이 **자기 요청**의 것인가. replay면 broker가 이미 보유한 그 원 요청이어야 한다.
  /// 새 논리 호출이 옛 requestId/receipt를 받아 capability를 만들지 않는다.
  bool ownsAllocation(String requestId, {required bool replayed}) =>
      _allocationRequests.contains(requestId);

  // -- enter 분류 (규칙 §3.2 N0~N7) ------------------------------------------

  static const _firstGrantCode = {
    OpKind.unit: 'Running',
    OpKind.driver: 'Running',
    OpKind.write: 'InUse',
    OpKind.protected: 'InUse',
  };

  /// 알려진 정상 code 집합 (r3). 이 밖은 N0.
  static const knownCodes = {
    'Ready',
    'Recovering',
    'Reserved',
    'Running',
    'Granted',
    'InUse',
    'Closed',
    'Ended',
    'Fenced',
    'Revoking',
    'Held',
    'Released',
    'InProgress',
    'Stopped',
    'Busy',
    'AlreadyEntered',
    'Coalesced',
    'Drained',
    'DrainedFenced',
    'Timeout',
    'NotHeld',
    'Lost',
    'RetryPlan',
    'Published',
    'Applied',
    'ScheduleWait',
    'Suspended',
    'RejectedObsolete',
    'AlreadyClaimed',
    'AlreadyFinished',
  };

  /// 엄격 r3 디코드: grant/replayed는 bool이어야 하고 둘 다 true면 계약 위반.
  static ({bool ok, bool grant, bool replayed}) _decode(Res r) {
    final g = r.data['grant'];
    final rp = r.data['replayed'] ?? false;
    if (g is! bool || rp is! bool) {
      return (ok: false, grant: false, replayed: false);
    }
    if (g && rp) return (ok: false, grant: g, replayed: rp);
    return (ok: true, grant: g, replayed: rp);
  }

  /// enter 계열 응답 분류. N4(봉인)와 N2(최초 grant) 모두 여기서 startLatch를 다룬다.
  EnterKind classifyEnter(OperationRecord op, Res reply) {
    final d = _decode(reply);
    if (!d.ok || !knownCodes.contains(reply.status)) return EnterKind.unknown;
    final first = _firstGrantCode[op.kind];
    if (first == null) return EnterKind.unknown;
    if (reply.status != first) {
      if (d.grant) return EnterKind.unknown; // 최초 code가 아닌 grant:true는 N3
      return EnterKind.observed;
    }
    if (d.grant && !d.replayed) {
      // N2: 자기 요청 + 그 resource의 유일한 pending owner.
      return op.phase == OpPhase.awaitEnter &&
              op.startLatch == StartLatch.neverStarted &&
              op.isOwner
          ? EnterKind.fresh
          : EnterKind.unknown;
    }
    if (!d.grant && d.replayed) {
      // N5a: 자기 원 request 기록이 없으면 Observer. 남의 receipt에서 소유권을 복원하지 않는다.
      if (op.enterRequestId == null) return EnterKind.observed;
      if (op.startLatch == StartLatch.started) {
        return EnterKind.joinOriginal; // N5
      }
      if (!op.uncertainEnter) return EnterKind.unknown; // 자기 미확정 시도 기록이 없다
      // N4: 봉인 CAS. 이긴 쪽만 미실행 정리 권한을 얻는다.
      return trySuppress(op)
          ? EnterKind.ownedLostGrantNoBody
          : EnterKind.joinOriginal;
    }
    return EnterKind.unknown; // 최초 code 이름만으로 승인하지 않는다 (N7)
  }

  /// start ↔ suppress 상호 배타 CAS.
  bool tryStart(OperationRecord op) {
    if (op.closed ||
        op.startLatch != StartLatch.neverStarted ||
        op.admissionsSealed ||
        admissionsSealed) {
      return false;
    }
    op.startLatch = StartLatch.started;
    op.phase = OpPhase.actualRunning;
    return true;
  }

  bool trySuppress(OperationRecord op) {
    if (op.startLatch != StartLatch.neverStarted) return false;
    op.startLatch = StartLatch.suppressed;
    return true;
  }

  /// N4 또는 독점 예약 + 영구 봉인 + 시작 0. 만들 수 없으면 null.
  NeverStartedOwnedProof? neverStartedProof(OperationRecord op) {
    if (op.startLatch != StartLatch.suppressed) return null;
    return NeverStartedOwnedProof._(this, op);
  }

  /// 독점 예약(직접 만든) + enter 결과 불명: 봉인 후 미실행 정리 증거.
  NeverStartedOwnedProof? sealUnusedReservation(OperationRecord op) {
    if (op.reservation == null) return null; // raw claimed handle은 불가
    if (!trySuppress(op) && op.startLatch != StartLatch.suppressed) return null;
    return NeverStartedOwnedProof._(this, op);
  }

  /// Actual work is settled and every owned descendant is closed/observed.
  /// A completed outer Future alone cannot authorize a parent's End.
  bool actualChildrenClosed(OperationRecord op) =>
      op.pendingWork == 0 &&
      op.childOps.every((c) => c.closed || c.phase == OpPhase.observer);

  /// driver 종료 proof: 자기 업무 phase(유닛·child)가 모두 끝나 닫혔을 때만. 열린/Pending child가
  /// 있으면 null — 바깥 함수가 아직 반환하지 않았다는 이유로 교착시키지도, 반환/timeout을 완료로 보지도 않는다.
  WorkQuiescentProof? quiescentDriverProof(OperationRecord op) {
    if (op.kind != OpKind.driver ||
        !op.isOwner ||
        op.startLatch != StartLatch.started) {
      return null;
    }
    if (op.pendingWork != 0 ||
        !op.childOps.every((c) => c.closed || c.phase == OpPhase.observer)) {
      return null;
    }
    return WorkQuiescentProof._(this, op, op.workVersion);
  }

  /// 실제 action/child가 모두 settled됐을 때.
  WorkQuiescentProof quiescent(OperationRecord op) {
    if (op.pendingWork != 0) throw StateError('actual_work_pending');
    op.phase = OpPhase.workQuiescent;
    return WorkQuiescentProof._(this, op, op.workVersion);
  }

  // -- 종료 상태 -------------------------------------------------------------

  void markClosed(OperationRecord op) {
    if (op.closed) return;
    _ownerRevision++;
    op.phase = OpPhase.closedOwned;
    if (op.resourceId != null && identical(_byResource[op.resourceId], op)) {
      _byResource.remove(op.resourceId);
    }
    _pending.remove(op);
    op.parent?.childOps.remove(op);
    if (op.parent != null) op.parent!.workVersion++;
    _worker?.ownedOps.remove(op);
    if (!op.ownerDone.isCompleted) op.ownerDone.complete();
    _notifyCompletionProgress();
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.ended,
      code: op.kind.name,
      db: op.dbUuid,
      handle: op.resourceId,
      parent: op.parent?.resourceId,
    );
  }

  /// 종료를 확인하지 못했다: 의무와 원 identity를 보존한다(TTL/LRU로 버리지 않음).
  void markCleanupPending(OperationRecord op, Object reason) {
    op.phase = OpPhase.cleanupPending;
    op.pendingReason = reason;
    if (!_pending.contains(op)) _pending.add(op);
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.cleanupPending,
      code: reason is String ? reason : null,
      db: op.dbUuid,
      handle: op.resourceId,
      parent: op.parent?.resourceId,
      error: reason,
    );
  }

  /// 소유 증거 없이 받은 handle의 입장 결과 불명/관찰: 소유를 만들지 않고 등록만 푼다.
  void releaseObserver(OperationRecord op) {
    // An observer cannot erase a started owner's actual/cleanup obligation.
    if (op.startLatch == StartLatch.started || op.pendingWork != 0) return;
    op.phase = OpPhase.observer;
    if (op.resourceId != null && identical(_byResource[op.resourceId], op)) {
      _byResource.remove(op.resourceId);
    }
  }

  /// 최종 계획이 driver를 종료했다(Published 또는 ScheduleWait ended+capacityWait).
  void markPlanTerminal(String? handle) {
    final op = active(handle);
    if (op != null && op.kind == OpKind.driver && op.isOwner) {
      op.terminalByPlan = true;
    }
  }

  // -- Worker session --------------------------------------------------------

  /// 한 engine의 유일한 dispatcher만 session을 얻는다. 이미 활성이면 null(관찰자).
  WorkerSession? bindWorkerSession(WorkerMode mode, {String? claimedHandle}) {
    final cur = _worker;
    if (cur != null && !cur.finishSent) return null;
    final s = WorkerSession._('ws-${++_seq}', mode, claimedHandle);
    s.nativeBinding = _nativeBinding;
    _worker = s;
    return s;
  }

  void releaseWorkerSession(WorkerSession s) {
    if (identical(_worker, s)) _worker = null;
  }

  bool ownsWorkerBinding(WorkerSession s) => identical(_worker, s);

  bool ownsWorkerSession(WorkerSession s) =>
      identical(_worker, s) && !s.finishSent;

  /// claimed: 자기 소유 연산이 모두 ClosedOwned이고 소유 증거 없는 claim이 0일 때만 proof.
  WorkerCompletionProof? completionProof(WorkerSession s) {
    if (!identical(_worker, s) || s.finishSent) return null;
    if (s.finishProof != null) return s.finishProof;
    if (_unresolvedAdmission ||
        (_transport?.pendingCount ?? 0) != 0 ||
        _pending.isNotEmpty ||
        _bootstraps.isNotEmpty ||
        _byResource.values.any((o) => o.isOwner)) {
      return null;
    }
    switch (s.mode) {
      case WorkerMode.claimed:
        if (s.unownedClaimRefs > 0 || s.ownedOps.isEmpty) return null;
        if (!s.ownedOps.every((o) => o.closed)) return null;
        if (_pending.isNotEmpty) return null;
      case WorkerMode.bootstrap:
        if (_bootstraps.isNotEmpty || _pending.isNotEmpty) return null;
        // 자기 I/O가 끝났거나, 시작한 적이 없음이 입증된 빈 scope일 때만.
        if (s.bootstrapIoStarted && !s.bootstrapIoEnded) return null;
        if (!s.bootstrapIoStarted && !s.bootstrapEmptyScope) return null;
      case WorkerMode.legacy:
        break;
    }
    _transport?.sealAdmission();
    s.finishPhase = WorkerFinishPhase.completionReady;
    return WorkerCompletionProof._(s.key, s.mode, s.claimedHandle);
  }

  bool consumeFinish(WorkerSession s, WorkerCompletionProof proof) {
    if (!beginFinish(s, proof, 'test')) return false;
    acknowledgeFinish(s);
    return true;
  }

  bool beginFinish(
    WorkerSession s,
    WorkerCompletionProof proof,
    String outcome,
  ) {
    if (!identical(_worker, s) ||
        s.finishSent ||
        s.finishPhase == WorkerFinishPhase.finishInFlight ||
        proof.sessionKey != s.key) {
      return false;
    }
    if (s.finishProof != null &&
        (!identical(s.finishProof, proof) || s.finishOutcome != outcome)) {
      return false;
    }
    s.finishProof = proof;
    s.finishOutcome = outcome;
    s.finishPhase = WorkerFinishPhase.finishInFlight;
    return true;
  }

  void acknowledgeFinish(WorkerSession s) =>
      s.finishPhase = WorkerFinishPhase.finished;
  void deferFinish(WorkerSession s) =>
      s.finishPhase = WorkerFinishPhase.finishPending;

  void trackOwned(WorkerSession? s, OperationRecord op) => s?.ownedOps.add(op);

  /// 시험 전용: 이 broker 밖(직접 native 호출)에서 입장한 Running unit을 owner로 등록한다.
  /// 제품 코드는 쓰지 않는다 — 소유 증거를 만들지 않는 raw claim이 아니라 시험 fixture의 선언이다.
  OperationRecord debugAdoptRunning(
    String handle,
    String dbUuid, {
    OpKind kind = OpKind.unit,
  }) {
    final op = OperationRecord._(
      nativeIdentity: Map.unmodifiable(nativeIdentity),
      opId: _opId(),
      kind: kind,
      origin: OpOrigin.createdHere,
      resourceId: handle,
      dbUuid: dbUuid,
    );
    op.reservation = ReservationCapability._(op.opId);
    op.startLatch = StartLatch.started;
    op.phase = OpPhase.actualRunning;
    _byResource[handle] = op;
    return op;
  }

  /// 소유자가 남긴 정리 의무를 다시 시도한다(관찰자 호출은 하지 않는다). 확인된 것만 닫는다.
  Future<void> retryPendingCleanups() async {
    final attempted = Set<ControlRequestIntent>.of(
      _transport?.pendingIntents ?? const <ControlRequestIntent>[],
    );
    Object? transportFailure;
    StackTrace? transportStack;
    try {
      await _transport?.retryPendingRequests();
    } catch (error, stack) {
      transportFailure = error;
      transportStack = stack;
    }
    for (final op in List.of(_pending)) {
      // The transport sweep already tried this exact unresolved request. Do not
      // send it twice in one entrance, while still servicing unrelated owners.
      if (transportFailure != null &&
          [op.allocationIntent, op.enterIntent, op.closeIntent].any(
            (request) =>
                request != null &&
                !request.retired &&
                attempted.contains(request),
          )) {
        continue;
      }
      if (op.kind == OpKind.bootstrap) {
        await runBootstrapCleanup(op);
        continue;
      }
      final c = op.cleanup;
      if (c == null) continue;
      try {
        if (await c()) markClosed(op);
      } catch (_) {}
    }
    if (transportFailure != null) {
      Error.throwWithStackTrace(transportFailure, transportStack!);
    }
  }
}
