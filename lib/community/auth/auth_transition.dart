part of 'auth_commit_fence.dart';

enum AuthProtectionKind { communityPrepare, personalDestructive, dbReset }

enum AuthDrainEvidence { drained, drainedFenced }

/// The adapter has already performed stop/drain + begin/enterProtected (r1).
/// This is execution evidence, never an authentication generation mirror.
class AuthProtectedGrant {
  const AuthProtectedGrant({
    required this.permitId,
    required this.dbUuid,
    required this.ledgerEpoch,
    required this.processEpoch,
    required this.engineId,
    required this.barrierId,
    required this.ownerId,
    required this.barrierGeneration,
    required this.kind,
    required this.drain,
    required this.grant,
    this.replayed = false,
  });
  final String permitId,
      dbUuid,
      ledgerEpoch,
      processEpoch,
      engineId,
      barrierId,
      ownerId;
  final int barrierGeneration;
  final AuthProtectionKind kind;
  final AuthDrainEvidence drain;
  final AuthNativeGrant grant;
  final bool replayed;
}

abstract interface class AuthTransitionProtectionPort {
  Future<T> runOwnedSource<T>(Future<T> Function() body);
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  );
  Future<T> runActual<T>(AuthProtectedGrant grant, Future<T> Function() start);
  Future<void> actualProtectedEnd(AuthProtectedGrant grant);
  Future<void> releaseBarrier(AuthProtectedGrant grant);
}

enum AuthTransitionKind {
  login,
  logout,
  reauth,
  modeClear,
  officialScope,
  bootstrapLogout,
}

class AuthTransitionTarget {
  AuthTransitionTarget._(
    this.kind,
    this.phase,
    this.ownerId,
    this.loginInstance,
    this.scopeDescriptor,
  );
  final AuthTransitionKind kind;
  final AuthPhase phase;
  final String? ownerId, loginInstance, scopeDescriptor;
  String get descriptor => jsonEncode({
    'v': 1,
    'kind': kind.name,
    'phase': authPhaseName(phase),
    'owner': ownerId,
    'login': loginInstance,
    'scope': scopeDescriptor,
  });
  factory AuthTransitionTarget.login(String owner, String login) {
    _require(_text(owner) && _text(login), 'auth_target_invalid');
    return AuthTransitionTarget._(
      AuthTransitionKind.login,
      AuthPhase.stable,
      owner,
      login,
      null,
    );
  }
  factory AuthTransitionTarget.logout({
    bool modeClear = false,
    bool bootstrap = false,
  }) => AuthTransitionTarget._(
    bootstrap
        ? AuthTransitionKind.bootstrapLogout
        : modeClear
        ? AuthTransitionKind.modeClear
        : AuthTransitionKind.logout,
    AuthPhase.loggedOut,
    null,
    null,
    null,
  );
  factory AuthTransitionTarget.reauth(String owner, String login) {
    _require(_text(owner) && _text(login), 'auth_target_invalid');
    return AuthTransitionTarget._(
      AuthTransitionKind.reauth,
      AuthPhase.reauthRequired,
      owner,
      login,
      null,
    );
  }
  factory AuthTransitionTarget.officialScope(
    String owner,
    String login,
    String scopeDigest,
  ) {
    _require(
      _text(owner) &&
          _text(login) &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(scopeDigest),
      'auth_target_invalid',
    );
    return AuthTransitionTarget._(
      AuthTransitionKind.officialScope,
      AuthPhase.stable,
      owner,
      login,
      scopeDigest,
    );
  }
}

/// A request is prepared from the exact current row. Reusing it after another
/// operation cannot become a new transition by observing a newer current row.
class AuthTransitionRequest {
  AuthTransitionRequest._(
    this.operationId,
    this.dbUuid,
    this.target,
    this.expected,
    this.bootstrap,
    this.recovery, {
    this.expectedAbsent = false,
  });
  final String operationId, dbUuid;
  final AuthTransitionTarget target;
  final AuthAuthoritySnapshot? expected;
  final bool bootstrap, recovery;
  final bool expectedAbsent;
}

enum AuthTransitionStatus {
  completed,
  alreadyCompleted,
  pending,
  cancelled,
  unknown,
}

class AuthTransitionResult {
  const AuthTransitionResult(this.status, this.authority);
  final AuthTransitionStatus status;
  final AuthAuthoritySnapshot? authority;
  bool get complete =>
      status == AuthTransitionStatus.completed ||
      status == AuthTransitionStatus.alreadyCompleted;
}

/// Controller-only ownership of a pending transition. Cannot be used as an
/// ordinary ticket and does not authorize M2/M3b/campaign writes.
class AuthTransitionCapability {
  AuthTransitionCapability._(
    this.controller,
    this.request,
    this.generation,
    this.admission,
    this.protection,
  );
  final AuthTransitionController controller;
  final AuthTransitionRequest request;
  final int generation;
  final AccountTransitionAdmission admission;
  final AuthProtectedGrant protection;
  bool _open = true;
  static final _zone = Object();
  static AuthTransitionCapability? get current =>
      Zone.current[_zone] as AuthTransitionCapability?;
  String? get loginInstance => request.target.loginInstance;
  Future<void> requireInTx(Transaction tx) async {
    _require(
      _open && identical(tx.database, controller.fence.store.db),
      'transition_context_required',
    );
    _require(await admission.current(tx), 'transition_ownership_lost');
    final row = await controller.fence.readAuthority(tx);
    _require(
      row != null &&
          row.dbUuid == request.dbUuid &&
          row.phase == AuthPhase.transitioning &&
          row.generation == generation &&
          row.pendingOpId == request.operationId &&
          row.row['target_descriptor'] == request.target.descriptor,
      'stale_transition',
    );
    _require(
      await controller.fence.readDbUuid(tx) == request.dbUuid,
      'db_replaced',
    );
  }

  /// Short protected preparation SQL only. External/storage/personal work stays
  /// in the controller action, outside this writer transaction.
  Future<T> writeSql<T>(Future<T> Function(Transaction) action) async {
    AuthCommitFence.requireOutsideSql();
    _require(_open, 'stale_transition');
    try {
      return await controller.fence.store.db.transaction((tx) async {
        return runZoned(() async {
          await requireInTx(tx);
          final value = await action(tx);
          _require(value != false, 'preparation_declined');
          await requireInTx(tx);
          return value;
        }, zoneValues: {AuthCommitFence._sqlZone: true});
      }, exclusive: true);
    } on DatabaseException {
      throw const AuthStorageWait();
    }
  }
}

/// Provider bindings are configuration, not auth-state mirrors. No default
/// native/permit grant is fabricated while M1f bootstrap is unavailable.
abstract interface class AuthBusinessUnitProvider {
  /// Called only after account/sync admission. Implementations must acquire and
  /// join the real M1f unit before/after AuthExecutionContext.run, respectively.
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  );
}

class AuthCommitFenceBindings {
  static AuthSessionTransitions? sessionTransitions;
  static AuthBusinessUnitProvider? _foregroundUnits;
  static final _workerUnits = Object();
  static AuthBusinessUnitProvider? get businessUnits =>
      Zone.current[_workerUnits] as AuthBusinessUnitProvider? ?? _foregroundUnits;
  static set businessUnits(AuthBusinessUnitProvider? provider) =>
      _foregroundUnits = provider;
  static Future<T> withWorkerUnits<T>(
    AuthBusinessUnitProvider provider,
    Future<T> Function() body,
  ) => runZoned(body, zoneValues: {_workerUnits: provider});
  static Future<AuthProductResources> Function()? productBootstrap;

  /// The foreground start runs before FLOW binds its assembled sharing
  /// service. Only that explicit scope marks a missing binding as an expected
  /// startup wait. The static default stays "uninitialized": a background
  /// isolate or a worker-zone call outside the foreground start must keep the
  /// error so a wiring defect is never hidden by the startup allowance.
  static final _initialBindWait = Object();
  static bool get initialBindWaiting => Zone.current[_initialBindWait] == true;
  static Future<T> withInitialBindWait<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_initialBindWait: true});
}

class AuthTransitionController {
  AuthTransitionController({
    required this.fence,
    required this.protection,
    AuthSessionWriterLatch? sessionLatch,
  }) : sessionLatch = sessionLatch ?? AuthSessionWriterLatch();
  final AuthCommitFence fence;
  final AuthTransitionProtectionPort? protection;
  final AuthSessionWriterLatch sessionLatch;

  AuthTransitionRequest observedPending(AuthAuthoritySnapshot row) {
    _require(
      row.phase == AuthPhase.transitioning && row.dbUuid == fence.dbUuid,
      'stale_transition',
    );
    try {
      final d = jsonDecode(row.row['target_descriptor'] as String) as Map;
      final AuthTransitionTarget target = switch (d['kind']) {
        'login' => AuthTransitionTarget.login(
          d['owner'] as String,
          d['login'] as String,
        ),
        'reauth' => AuthTransitionTarget.reauth(
          d['owner'] as String,
          d['login'] as String,
        ),
        'logout' => AuthTransitionTarget.logout(),
        'modeClear' => AuthTransitionTarget.logout(modeClear: true),
        'bootstrapLogout' => AuthTransitionTarget.logout(bootstrap: true),
        'officialScope' => AuthTransitionTarget.officialScope(
          d['owner'] as String,
          d['login'] as String,
          d['scope'] as String,
        ),
        _ => throw const AuthFenceWait('pending_descriptor_unknown'),
      };
      _require(
        target.descriptor == row.row['target_descriptor'],
        'pending_descriptor_unknown',
      );
      return AuthTransitionRequest._(
        row.pendingOpId!,
        row.dbUuid,
        target,
        row,
        false,
        false,
      );
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthFenceWait('pending_descriptor_unknown');
    }
  }

  Future<AuthTransitionRequest> prepare(
    AuthTransitionTarget target, {
    String? operationId,
    bool bootstrap = false,
    bool expectedAbsent = false,
    AuthAuthoritySnapshot? recoverPending,
  }) async {
    AuthCommitFence.requireOutsideSql();
    _require(
      await fence.readDbUuid(fence.store.db) == fence.dbUuid,
      'db_replaced',
    );
    _require(
      operationId == null ||
          (operationId.isNotEmpty && operationId.length <= 256),
      'operation_invalid',
    );
    final before = await fence.readAuthority();
    if (expectedAbsent) {
      _require(
        before == null &&
            bootstrap &&
            recoverPending == null &&
            target.kind == AuthTransitionKind.login,
        'auth_bootstrap_conflict',
      );
    }
    if (recoverPending != null) {
      _require(
        recoverPending.phase == AuthPhase.transitioning &&
            before?.stamp == recoverPending.stamp,
        'stale_recovery',
      );
    }
    if (before == null) {
      _require(
        bootstrap &&
            (target.kind == AuthTransitionKind.login ||
                target.kind == AuthTransitionKind.bootstrapLogout),
        'auth_bootstrap_required',
      );
    }
    if (bootstrap) _require(before == null, 'auth_bootstrap_conflict');
    _require(
      target.phase != AuthPhase.transitioning &&
          utf8.encode(target.descriptor).length <= 16384,
      'auth_target_invalid',
    );
    return AuthTransitionRequest._(
      operationId ?? fence.newId(),
      fence.dbUuid,
      target,
      before,
      bootstrap,
      recoverPending != null,
      expectedAbsent: expectedAbsent,
    );
  }

  void _diagnose(
    AuthTransitionRequest request,
    RuntimeDiagStage stage, {
    int? generation,
    String? code,
    String? phase,
    Object? error,
  }) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      stage,
      operation: request.operationId,
      db: request.dbUuid,
      target: request.target.kind.name,
      generation: generation,
      code: code,
      phase: phase,
      error: error,
    );
  }

  Future<AuthTransitionResult> run(
    AuthTransitionRequest request, {
    required Future<void> Function(AuthTransitionCapability) effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
    Future<bool> Function()? beforeLegacyBegin,
  }) {
    final source = protection;
    if (source == null) {
      return Future.error(
        const AuthFenceWait('transition_protection_unavailable'),
      );
    }
    return source.runOwnedSource(
      () => _runOwned(
        request,
        effect: effect,
        readSession: readSession,
        beforeBegin: beforeBegin,
        beforeLegacyBegin: beforeLegacyBegin,
      ),
    );
  }

  Future<AuthTransitionResult> _runOwned(
    AuthTransitionRequest request, {
    required Future<void> Function(AuthTransitionCapability) effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
    Future<bool> Function()? beforeLegacyBegin,
  }) async {
    AuthCommitFence.requireOutsideSql();
    final inAuthExecution = AuthExecutionContext.current != null;
    if (inAuthExecution || SyncOperationAdmission.hasOwner) {
      throw AuthTransitionRequired(
        const ExternalAuthSession(usable: false),
        blockedByLocalAdmission: !inAuthExecution,
      );
    }
    final result =
        await SyncOperationAdmission.runAccountChange<AuthTransitionResult?>(
          (guard) => runWithAccountChangeGuard(
            guard,
            request,
            effect: effect,
            readSession: readSession,
            beforeBegin: beforeBegin,
            beforeLegacyBegin: beforeLegacyBegin,
          ),
          null,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => fence.store,
        );
    if (result == null) throw const AuthFenceWait('transition_admission_busy');
    return result;
  }

  Future<AuthTransitionResult> runWithAccountChangeGuard(
    AccountChangeGuard guard,
    AuthTransitionRequest request, {
    required Future<void> Function(AuthTransitionCapability) effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
    Future<bool> Function()? beforeLegacyBegin,
  }) {
    final source = protection;
    if (source == null) {
      return Future.error(
        const AuthFenceWait('transition_protection_unavailable'),
      );
    }
    return source.runOwnedSource(
      () => _runOwnedWithAccountChangeGuard(
        guard,
        request,
        effect: effect,
        readSession: readSession,
        beforeBegin: beforeBegin,
        beforeLegacyBegin: beforeLegacyBegin,
      ),
    );
  }

  Future<AuthTransitionResult> _runOwnedWithAccountChangeGuard(
    AccountChangeGuard guard,
    AuthTransitionRequest request, {
    required Future<void> Function(AuthTransitionCapability) effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
    Future<bool> Function()? beforeLegacyBegin,
  }) async {
    AuthCommitFence.requireOutsideSql();
    _require(
      AuthExecutionContext.current == null &&
          identical(AccountChangeGuard.current, guard) &&
          identical(guard.store, fence.store),
      'transition_admission_required',
    );
    final admission = SyncOperationAdmission.transitionAdmission(fence.store);
    _require(admission != null, 'transition_admission_required');
    final native = protection;
    _require(native != null, 'transition_protection_unavailable');
    _diagnose(request, RuntimeDiagStage.start);
    final kind = request.target.kind == AuthTransitionKind.officialScope
        ? AuthProtectionKind.personalDestructive
        : AuthProtectionKind.communityPrepare;
    final grant = await native!.enterProtection(
      fence.dbUuid,
      kind,
      fence.newId(),
    );
    _require(
      grant.grant == AuthNativeGrant.firstExecution &&
          !grant.replayed &&
          _text(grant.permitId) &&
          grant.dbUuid == fence.dbUuid &&
          grant.kind == kind &&
          [
            grant.ledgerEpoch,
            grant.processEpoch,
            grant.engineId,
            grant.ownerId,
            grant.barrierId,
          ].every(_text) &&
          grant.barrierGeneration > 0 &&
          (kind == AuthProtectionKind.communityPrepare ||
              grant.drain == AuthDrainEvidence.drained),
      'protected_observation_only',
    );
    try {
      return await native.runActual(grant, () async {
        if (beforeBegin != null && !await beforeBegin()) {
          return const AuthTransitionResult(
            AuthTransitionStatus.cancelled,
            null,
          );
        }
        return sessionLatch.run(() async {
          _require(
            request.expectedAbsent == (beforeLegacyBegin != null),
            'auth_bootstrap_conflict',
          );
          if (beforeLegacyBegin != null && !await beforeLegacyBegin()) {
            return const AuthTransitionResult(
              AuthTransitionStatus.cancelled,
              null,
            );
          }
          final begun = await _begin(request, admission!, grant);
          if (begun is AuthTransitionResult) {
            _diagnose(
              request,
              RuntimeDiagStage.observed,
              code: begun.status.name,
              generation: begun.authority?.generation,
            );
            if (begun.complete) {
              _require(
                _sessionMatches(request.target, await readSession()),
                'auth_session_mismatch',
              );
            }
            return begun;
          }
          final capability = begun as AuthTransitionCapability;
          _diagnose(
            request,
            RuntimeDiagStage.tBegin,
            generation: capability.generation,
            phase: 'transitioning',
          );
          try {
            _diagnose(
              request,
              RuntimeDiagStage.effectStart,
              generation: capability.generation,
            );
            await runZoned(
              () => effect(capability),
              zoneValues: {AuthTransitionCapability._zone: capability},
            ); // outside tx
            _diagnose(
              request,
              RuntimeDiagStage.effectDone,
              generation: capability.generation,
            );
            final session = await readSession();
            _require(
              _sessionMatches(request.target, session),
              'auth_session_mismatch',
            );
            final result = await _finish(capability);
            _diagnose(
              request,
              RuntimeDiagStage.finishCommitted,
              code: result.status.name,
              generation: capability.generation,
              phase: authPhaseName(request.target.phase),
            );
            return result;
          } finally {
            capability._open = false;
          }
        });
      });
    } catch (e) {
      _diagnose(
        request,
        RuntimeDiagStage.error,
        code: e is AuthFenceWait ? e.code : null,
        error: e,
      );
      rethrow;
    } finally {
      await native.actualProtectedEnd(grant);
      await native.releaseBarrier(grant);
    }
  }

  bool _sessionMatches(
    AuthTransitionTarget target,
    ExternalAuthSession? session,
  ) {
    if (target.phase == AuthPhase.loggedOut) {
      return session == null ||
          (!session.usable &&
              session.ownerId == null &&
              session.loginInstance == null);
    }
    return session != null &&
        session.matches(target.ownerId, target.loginInstance) &&
        (target.phase == AuthPhase.stable ? session.usable : !session.usable);
  }

  Future<Object> _begin(
    AuthTransitionRequest r,
    AccountTransitionAdmission admission,
    AuthProtectedGrant grant,
  ) async {
    try {
      return await fence.store.db.transaction(
        (tx) async => runZoned(() async {
          _require(
            await admission.current(tx) &&
                await fence.readDbUuid(tx) == fence.dbUuid &&
                r.dbUuid == fence.dbUuid,
            'transition_ownership_lost',
          );
          final current = await fence.readAuthority(tx);
          _require(
            current == null || current.dbUuid == fence.dbUuid,
            'db_replaced',
          );
          if (current?.row['last_completed_op_id'] == r.operationId) {
            _require(
              current!.row['last_completed_descriptor'] == r.target.descriptor,
              'operation_reused',
            );
            if (current.phase != AuthPhase.transitioning &&
                current.generation ==
                    current.row['last_completed_generation']) {
              return AuthTransitionResult(
                AuthTransitionStatus.alreadyCompleted,
                current,
              );
            }
            return AuthTransitionResult(AuthTransitionStatus.unknown, current);
          }
          if (r.expectedAbsent) {
            _require(current == null, 'auth_bootstrap_conflict');
          }
          if (current?.phase == AuthPhase.transitioning) {
            if (current!.pendingOpId == r.operationId) {
              _require(
                current.row['target_descriptor'] == r.target.descriptor,
                'operation_reused',
              );
              return AuthTransitionResult(
                AuthTransitionStatus.pending,
                current,
              );
            }
            _require(
              r.recovery && r.expected?.stamp == current.stamp,
              'transition_pending',
            );
          } else {
            _require(
              !r.recovery && current?.stamp == r.expected?.stamp,
              'stale_transition_base',
            );
          }
          if (current == null) {
            _require(r.bootstrap, 'auth_bootstrap_required');
            await tx.execute(AuthCommitFence.schema);
          }
          _require(
            current == null || current.dbUuid == fence.dbUuid,
            'db_replaced',
          );
          final previous = current?.generation;
          if (previous == authGenerationMax) throw const AuthCapacityWait();
          final g = previous == null ? 1 : previous + 1;
          if (r.target.kind == AuthTransitionKind.login &&
              current?.loginInstance != null) {
            _require(
              r.target.loginInstance != current!.loginInstance,
              'login_instance_reused',
            );
          }
          if (r.target.kind == AuthTransitionKind.officialScope) {
            _require(
              current?.phase == AuthPhase.stable &&
                  r.target.ownerId == current?.ownerId &&
                  r.target.loginInstance == current?.loginInstance,
              'scope_transition_identity_changed',
            );
          }
          final row = <String, Object?>{
            'id': 1,
            'format_version': 1,
            'db_incarnation': fence.dbUuid,
            'auth_generation': g,
            'phase': 'transitioning',
            'owner_id': current?.ownerId,
            'login_instance': current?.loginInstance,
            'pending_op_id': r.operationId,
            'transition_kind': r.target.kind.name,
            'target_descriptor': r.target.descriptor,
            'last_completed_op_id': current?.row['last_completed_op_id'],
            'last_completed_descriptor':
                current?.row['last_completed_descriptor'],
            'last_completed_generation':
                current?.row['last_completed_generation'],
            'last_completed_phase': current?.row['last_completed_phase'],
          };
          if (current == null) {
            await tx.insert('auth_authority', row);
          } else {
            _require(
              await tx.update(
                    'auth_authority',
                    row,
                    where: 'id=1 AND auth_generation=? AND phase=?',
                    whereArgs: [
                      current.generation,
                      authPhaseName(current.phase),
                    ],
                  ) ==
                  1,
              'stale_transition_base',
            );
          }
          return AuthTransitionCapability._(this, r, g, admission, grant);
        }, zoneValues: {AuthCommitFence._sqlZone: true}),
        exclusive: true,
      );
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthStorageWait();
    }
  }

  Future<AuthTransitionResult> _finish(AuthTransitionCapability c) async {
    try {
      return await fence.store.db.transaction(
        (tx) async => runZoned(() async {
          await c.requireInTx(tx);
          final target = c.request.target;
          final changed = await tx.update(
            'auth_authority',
            {
              'phase': authPhaseName(target.phase),
              'owner_id': target.phase == AuthPhase.loggedOut
                  ? null
                  : target.ownerId,
              'login_instance': target.phase == AuthPhase.loggedOut
                  ? null
                  : target.loginInstance,
              'pending_op_id': null,
              'transition_kind': null,
              'target_descriptor': null,
              'last_completed_op_id': c.request.operationId,
              'last_completed_descriptor': target.descriptor,
              'last_completed_generation': c.generation,
              'last_completed_phase': authPhaseName(target.phase),
            },
            where: 'id=1 AND auth_generation=? AND pending_op_id=? AND phase=?',
            whereArgs: [c.generation, c.request.operationId, 'transitioning'],
          );
          _require(changed == 1, 'stale_transition');
          return AuthTransitionResult(
            AuthTransitionStatus.completed,
            await fence.readAuthority(tx),
          );
        }, zoneValues: {AuthCommitFence._sqlZone: true}),
        exclusive: true,
      );
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      throw const AuthStorageWait();
    }
  }

  /// Explicit same-op finalization only: caller verifies already-applied
  /// credential/preparation results under the latch; it is not an effect replay.
  Future<AuthTransitionResult> finishObservedPending(
    AuthTransitionRequest r, {
    required Future<ExternalAuthSession?> Function() readSession,
    required Future<void> Function(AuthTransitionCapability) verifyPreparation,
    Future<void> Function(AuthTransitionCapability)? prepareReconfirmed,
  }) {
    final source = protection;
    if (source == null) {
      return Future.error(
        const AuthFenceWait('transition_protection_unavailable'),
      );
    }
    return source.runOwnedSource(
      () => _finishOwnedObservedPending(
        r,
        readSession: readSession,
        verifyPreparation: verifyPreparation,
        prepareReconfirmed: prepareReconfirmed,
      ),
    );
  }

  Future<AuthTransitionResult> _finishOwnedObservedPending(
    AuthTransitionRequest r, {
    required Future<ExternalAuthSession?> Function() readSession,
    required Future<void> Function(AuthTransitionCapability) verifyPreparation,
    Future<void> Function(AuthTransitionCapability)? prepareReconfirmed,
  }) async {
    AuthCommitFence.requireOutsideSql();
    _require(
      !SyncOperationAdmission.hasOwner && AuthExecutionContext.current == null,
      'transition_admission_busy',
    );
    final result =
        await SyncOperationAdmission.runAccountChange<AuthTransitionResult?>(
          (guard) async {
            final admission = SyncOperationAdmission.transitionAdmission(
              fence.store,
            );
            _require(
              admission != null && protection != null,
              'transition_protection_unavailable',
            );
            final kind = r.target.kind == AuthTransitionKind.officialScope
                ? AuthProtectionKind.personalDestructive
                : AuthProtectionKind.communityPrepare;
            final grant = await protection!.enterProtection(
              fence.dbUuid,
              kind,
              fence.newId(),
            );
            _require(
              grant.grant == AuthNativeGrant.firstExecution &&
                  !grant.replayed &&
                  grant.dbUuid == fence.dbUuid &&
                  grant.kind == kind &&
                  [
                    grant.permitId,
                    grant.ledgerEpoch,
                    grant.processEpoch,
                    grant.engineId,
                    grant.ownerId,
                    grant.barrierId,
                  ].every(_text) &&
                  grant.barrierGeneration > 0 &&
                  (kind == AuthProtectionKind.communityPrepare ||
                      grant.drain == AuthDrainEvidence.drained),
              'protected_observation_only',
            );
            try {
              return await protection!.runActual(
                grant,
                () => sessionLatch.run(() async {
                  final row = await fence.readAuthority();
                  _require(
                    row?.phase == AuthPhase.transitioning &&
                        row?.pendingOpId == r.operationId &&
                        row?.row['target_descriptor'] == r.target.descriptor,
                    'stale_transition',
                  );
                  final c = AuthTransitionCapability._(
                    this,
                    r,
                    row!.generation,
                    admission!,
                    grant,
                  );
                  try {
                    if (prepareReconfirmed != null) {
                      final approval = ReconfirmationExecution.current;
                      _require(
                        approval != null && approval.fresh &&
                            approval.record.confirmationId == r.operationId &&
                            r.target.kind == AuthTransitionKind.login,
                        'reconfirmation_changed',
                      );
                      await prepareReconfirmed(c);
                    }
                    _require(
                      _sessionMatches(r.target, await readSession()),
                      'auth_session_mismatch',
                    );
                    await verifyPreparation(c);
                    _diagnose(
                      r,
                      RuntimeDiagStage.sessionVerified,
                      generation: c.generation,
                    );
                    final result = await _finish(c);
                    _diagnose(
                      r,
                      RuntimeDiagStage.finishCommitted,
                      code: result.status.name,
                      generation: c.generation,
                      phase: authPhaseName(r.target.phase),
                    );
                    return result;
                  } finally {
                    c._open = false;
                  }
                }),
              );
            } finally {
              await protection!.actualProtectedEnd(grant);
              await protection!.releaseBarrier(grant);
            }
          },
          null,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => fence.store,
        );
    if (result == null) throw const AuthFenceWait('transition_admission_busy');
    return result;
  }
}
