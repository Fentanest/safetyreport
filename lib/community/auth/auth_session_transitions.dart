part of 'auth_commit_fence.dart';

/// Retain this intent for retries. A reply loss must not become a fresh op/tag.
class AuthSessionChange {
  AuthSessionChange(
    this.target, {
    String? operationId,
    this.explicitRecovery = false,
    this.beforeLegacyBegin,
    this.reconfirmation,
    this.resetAccount,
  }) : operationId = operationId ?? newUuidV4();
  final AuthTransitionTarget target;
  final String operationId;
  final bool explicitRecovery;

  /// Only startup migration uses the expected-absent CAS and this in-latch check.
  final Future<bool> Function()? beforeLegacyBegin;
  final ReconfirmationExecution? reconfirmation;
  // A resumed reset can retire its login while another account still owns
  // the stored sharing context.
  final String? resetAccount;
  AuthTransitionRequest? _prepared;
}

/// Product installation supplies the common controller, never a bool authority.
/// Protocol-only tests may inject a storage adapter; it cannot mint AuthTickets.
abstract interface class AuthSessionTransitions {
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,

    /// Runs after the account-change admission is owned and BEFORE the
    /// transition row is written. Returning false (or throwing) leaves no
    /// pending transition behind; the change then ends as an [AuthFenceWait].
    Future<bool> Function()? beforeBegin,
  });
  Future<T> officialScope<T>(
    AccountChangeGuard guard,
    String digest, {
    required Future<T> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
  });
}

class ControllerSessionTransitions implements AuthSessionTransitions {
  ControllerSessionTransitions(this.controller);
  final AuthTransitionController controller;
  @override
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
  }) async {
    AuthCommitFence.requireOutsideSql();
    final before = await controller.fence.readAuthority();
    final target = change.target;
    // Explicit producer migration, never captureTicket bootstrap. A legacy
    // identity is freshly bound by confirmed login or explicitly logged out.
    final actualTarget = before == null && target.phase == AuthPhase.loggedOut
        ? AuthTransitionTarget.logout(bootstrap: true)
        : target;
    final request = change._prepared ??= await controller.prepare(
      actualTarget,
      operationId: change.operationId,
      bootstrap: before == null,
      expectedAbsent: change.beforeLegacyBegin != null,
      recoverPending:
          before?.phase == AuthPhase.transitioning && change.explicitRecovery
          ? before
          : null,
    );
    final result = await controller.run(
      request,
      effect: (cap) async {
        // An ordinary fresh login deactivates the old binding. Reconfirmation
        // rechecks the sealed binding here and verifies access separately.
        await cap.writeSql((tx) async {
          final approved = change.reconfirmation;
          if (approved != null && change.beforeLegacyBegin != null) {
            await approved.requireOriginalContext(tx);
          } else {
            final resetAccount = change.resetAccount;
            if (resetAccount != null) {
              final context = await controller.fence.store.context(tx);
              if (context?['contributor_fingerprint'] != resetAccount) return;
            }
            await controller.fence.store.deactivateContext(
              'auth_identity_transition', executor: tx,
            );
          }
        });
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authPreparation,
          RuntimeDiagStage.effectStart,
          operation: request.operationId,
          db: request.dbUuid,
          generation: cap.generation,
          target: actualTarget.kind.name,
        );
        await effect();
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authPreparation,
          RuntimeDiagStage.effectDone,
          operation: request.operationId,
          db: request.dbUuid,
          generation: cap.generation,
          target: actualTarget.kind.name,
        );
        _require(
          controller._sessionMatches(actualTarget, await readSession()),
          'auth_session_mismatch',
        );
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authPreparation,
          RuntimeDiagStage.sessionVerified,
          operation: request.operationId,
          db: request.dbUuid,
          generation: cap.generation,
          target: actualTarget.kind.name,
        );
        await cap.writeSql((tx) async {
          await tx.execute(_preparationSchema);
          await tx.insert('auth_transition_preparation', {
            'id': 1,
            'producer_version': 1,
            'db_incarnation': request.dbUuid,
            'auth_generation': cap.generation,
            'operation_id': request.operationId,
            'descriptor': request.target.descriptor,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        });
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authPreparation,
          RuntimeDiagStage.receiptCommitted,
          operation: request.operationId,
          db: request.dbUuid,
          generation: cap.generation,
          target: actualTarget.kind.name,
        );
      },
      readSession: readSession,
      beforeBegin: beforeBegin,
      beforeLegacyBegin: change.beforeLegacyBegin,
    );
    if (!result.complete) {
      throw AuthFenceWait('auth_transition_${result.status.name}');
    }
  }

  /// Startup is an observer unless the common producer durably certified all
  /// external preparation. A session merely existing never reopens pending.
  Future<AuthStartupRecovery> recoverAtStartup({
    required Future<ExternalAuthSession?> Function() readSession,
    Future<void> Function(AuthTransitionTarget, ReconfirmationExecution)?
      prepareReconfirmedLogin,
  }) async {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authRecovery,
      RuntimeDiagStage.start,
    );
    try {
      final row = await controller.fence.readAuthority();
      AuthStartupRecovery done(AuthStartupRecovery result, {AuthPhase? phase}) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.authRecovery,
          RuntimeDiagStage.result,
          code: result.name,
          db: controller.fence.dbUuid,
          operation: row?.pendingOpId,
          generation: row?.generation,
          phase: phase != null
              ? authPhaseName(phase)
              : (row == null ? null : authPhaseName(row.phase)),
        );
        return result;
      }

      if (row?.phase != AuthPhase.transitioning) {
        return done(AuthStartupRecovery.none);
      }
      final request = controller.observedPending(row!);
      if (request.target.kind == AuthTransitionKind.officialScope) {
        return done(AuthStartupRecovery.pending);
      }
      final retained = await retainedReconfirmation(controller.fence.store);
      if (retained?.confirmationId == row.pendingOpId && retained != null) {
        final approved = ReconfirmationExecution.current;
        final owner = request.target.ownerId;
        if (approved == null || approved.record.encoded != retained.encoded ||
            !approved.fresh || owner == null || prepareReconfirmedLogin == null ||
            reconfirmationPendingTag(row, retained, owner) != request.target.loginInstance) {
          return done(AuthStartupRecovery.pending);
        }
        final result = await controller.finishObservedPending(
          request, readSession: readSession,
          prepareReconfirmed: (cap) async {
            await prepareReconfirmedLogin(request.target, approved);
            await cap.writeSql((tx) async {
              await approved.requireOriginalContext(tx);
              await tx.execute(_preparationSchema);
              await tx.insert('auth_transition_preparation', {
                'id': 1, 'producer_version': 1, 'db_incarnation': request.dbUuid,
                'auth_generation': cap.generation, 'operation_id': request.operationId,
                'descriptor': request.target.descriptor,
              }, conflictAlgorithm: ConflictAlgorithm.replace);
            });
          },
          verifyPreparation: (cap) => cap.writeSql(approved.requireOriginalContext),
        );
        return done(result.complete ? AuthStartupRecovery.completed : AuthStartupRecovery.pending);
      }
      final db = controller.fence.store.db;
      if ((await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_transition_preparation'",
      )).isEmpty) {
        return done(AuthStartupRecovery.pending);
      }
      final proofs = await db.query(
        'auth_transition_preparation',
        where: 'id=1',
      );
      if (proofs.length != 1 ||
          !_preparationMatches(proofs.single, request, row.generation)) {
        return done(AuthStartupRecovery.pending);
      }
      try {
        final result = await controller.finishObservedPending(
          request,
          readSession: readSession,
          verifyPreparation: (cap) => cap.writeSql((tx) async {
            final proof = await tx.query(
              'auth_transition_preparation',
              where: 'id=1',
            );
            _require(
              proof.length == 1 &&
                  _preparationMatches(proof.single, request, cap.generation),
              'preparation_unverified',
            );
            final context = await tx.query('context', where: 'id=1');
            _require(
              context.isEmpty || context.single['state'] == 'inactive',
              'preparation_unverified',
            );
          }),
        );
        return done(
          result.complete
              ? AuthStartupRecovery.completed
              : AuthStartupRecovery.pending,
          phase: result.authority?.phase,
        );
      } on AuthFenceWait catch (e) {
        if (e is AuthStorageWait) rethrow;
        return done(AuthStartupRecovery.pending);
      }
    } catch (e) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authRecovery,
        RuntimeDiagStage.error,
        db: controller.fence.dbUuid,
        code: e is AuthFenceWait ? e.code : null,
        error: e,
      );
      rethrow;
    }
  }

  bool _preparationMatches(
    Map<String, Object?> proof,
    AuthTransitionRequest r,
    int generation,
  ) =>
      proof['producer_version'] == 1 &&
      proof['db_incarnation'] == r.dbUuid &&
      proof['auth_generation'] == generation &&
      proof['operation_id'] == r.operationId &&
      proof['descriptor'] == r.target.descriptor;

  @override
  Future<T> officialScope<T>(
    AccountChangeGuard guard,
    String digest, {
    required Future<T> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
  }) async {
    final session = await readSession();
    _require(
      session != null &&
          session.usable &&
          _text(session.ownerId) &&
          _text(session.loginInstance),
      'auth_session_unavailable',
    );
    final request = await controller.prepare(
      AuthTransitionTarget.officialScope(
        session!.ownerId!,
        session.loginInstance!,
        digest,
      ),
      operationId: guard.operationId,
    );
    late T value;
    final result = await controller.runWithAccountChangeGuard(
      guard,
      request,
      effect: (_) async {
        value = await effect();
      },
      readSession: readSession,
    );
    if (result.status != AuthTransitionStatus.completed) {
      throw AuthFenceWait('auth_transition_${result.status.name}');
    }
    return value;
  }
}
