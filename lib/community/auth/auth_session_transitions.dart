part of 'auth_commit_fence.dart';

/// Retain this intent for retries. A reply loss must not become a fresh op/tag.
class AuthSessionChange {
  AuthSessionChange(this.target, {String? operationId})
    : operationId = operationId ?? newUuidV4();
  final AuthTransitionTarget target;
  final String operationId;
  AuthTransitionRequest? _prepared;
}

/// Product installation supplies the common controller, never a bool authority.
/// Protocol-only tests may inject a storage adapter; it cannot mint AuthTickets.
abstract interface class AuthSessionTransitions {
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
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
    );
    final result = await controller.run(
      request,
      effect: (cap) async {
        // The old active binding cannot be inherited by a fresh login. No journal,
        // outbox, or historical owner evidence is deleted or inferred here.
        await cap.writeSql(
          (tx) => controller.fence.store.deactivateContext(
            'auth_identity_transition',
            executor: tx,
          ),
        );
        await effect();
      },
      readSession: readSession,
    );
    if (!result.complete) {
      throw AuthFenceWait('auth_transition_${result.status.name}');
    }
  }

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
