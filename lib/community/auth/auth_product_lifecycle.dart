part of 'auth_commit_fence.dart';

/// M1f supplies these only after the SAME community DB incarnation has been
/// bootstrapped/verified and actual native unit/protected adapters are ready.
/// This is installation configuration, never another auth authority or grant.
class AuthProductResources {
  const AuthProductResources({
    required this.store,
    required this.dbUuid,
    required this.protection,
    required this.businessUnits,
    AuthBusinessUnitProvider? preparationUnits,
  }) : _preparationUnits = preparationUnits;
  final CommunityStore store;
  final String dbUuid;
  final AuthTransitionProtectionPort protection;
  final AuthBusinessUnitProvider businessUnits;
  final AuthBusinessUnitProvider? _preparationUnits;
}

enum AuthStartupRecovery { none, unavailable, pending, completed }

/// Presentation notification after the real DB verification and adapter install.
/// It is never a credential, execution grant or substitute for startup recovery.
class AuthProductInstallation {
  AuthProductInstallation._(this.dbUuid, this.revision, this.producer);
  final String dbUuid;
  final int revision;
  final AuthSessionTransitions producer;
  bool get isCurrent =>
      revision == AuthProductLifecycle._revision &&
      identical(AuthCommitFenceBindings.sessionTransitions, producer);
}

/// The real service load/reset entry points call this lifecycle. A release must
/// include the M1f bootstrap registration; absence is an explicit integration
/// gate, not permission to mutate an active credential without protection.
class AuthProductLifecycle {
  static final _installed =
      StreamController<AuthProductInstallation>.broadcast();
  static Stream<AuthProductInstallation> get installations => _installed.stream;
  static int _revision = 0;

  static Future<void>? _installing;
  static Future<void> ensureInstalled() async {
    AuthCommitFence.requireOutsideSql();
    if (Zone.current[AuthCommitFenceBindings._workerUnits] != null) {
      throw const AuthFenceWait('transition_provider_unavailable');
    }
    if (AuthCommitFenceBindings.sessionTransitions != null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.result,
        code: 'already_installed',
      );
      return;
    }
    final bootstrap = AuthCommitFenceBindings.productBootstrap;
    if (bootstrap == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.result,
        code: 'transition_provider_unavailable',
      );
      return;
    }
    final running = _installing;
    if (running != null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.observed,
        code: 'install_join',
      );
      return running;
    }
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authInstall,
      RuntimeDiagStage.start,
    );
    final actual = () async {
      final resources = await bootstrap();
      final fence = AuthCommitFence(
        store: resources.store,
        dbUuid: resources.dbUuid,
      );
      await RuntimeDiagnostics.scope(
        () => (resources._preparationUnits ?? resources.businessUnits)
            .withUnit<void>(resources.dbUuid, (_) async {
              _require(
                await fence.readDbUuid(resources.store.db) == resources.dbUuid,
                'db_replaced',
              );
            }),
        trigger: 'install',
      );
      final producer = ControllerSessionTransitions(
        AuthTransitionController(
          fence: fence,
          protection: resources.protection,
        ),
      );
      AuthCommitFenceBindings.businessUnits = resources.businessUnits;
      AuthCommitFenceBindings.sessionTransitions = producer;
      // Broadcast asynchronously and only on the actual transition. Already-
      // installed observations must not cause install -> load -> install loops.
      _installed.add(
        AuthProductInstallation._(resources.dbUuid, ++_revision, producer),
      );
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        RuntimeDiagStage.result,
        code: 'installed',
        db: resources.dbUuid,
      );
    }();
    _installing = actual;
    try {
      await actual;
    } catch (e) {
      final expectedWait =
          e is AuthFenceWait &&
          (RuntimeDiagnostics.isExpectedInstallWait(e.code) ||
              // The foreground start asks before FLOW binds its service. That
              // missing binding is a startup wait only inside [start]'s scope;
              // every other caller (background isolate, worker zone) keeps the
              // uninitialized error.
              (e.code == 'sharing_status_unavailable' &&
                  AuthCommitFenceBindings.initialBindWaiting));
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.authInstall,
        expectedWait ? RuntimeDiagStage.observed : RuntimeDiagStage.error,
        code: e is AuthFenceWait ? e.code : null,
        error: expectedWait ? null : e,
      );
      rethrow;
    } finally {
      if (identical(_installing, actual)) _installing = null;
    }
  }

  static final _startupSessionKey = Object();

  /// D221 (RECOVERY-PLAN v2 §1.2-5, Sol §5.1): the session reader of the [start] that is installing now. Only
  /// the control-only recovery continuation reads it, to finish the ORIGINAL auth pending inside the recovery
  /// gate exactly as [ControllerSessionTransitions.recoverAtStartup] would after installation. Null when the
  /// installation was not entered through [start] (no reader is invented).
  static Future<ExternalAuthSession?> Function()? get recoverySessionReader =>
      Zone.current[_startupSessionKey] as Future<ExternalAuthSession?> Function()?;

  static Future<AuthStartupRecovery> start({
    required Future<ExternalAuthSession?> Function() readSession,
    AuthSessionTransitions? transitions,
    Future<void> Function(AuthTransitionTarget, ReconfirmationExecution)?
      prepareReconfirmedLogin,
  }) async {
    try {
      await runZoned(
        () => AuthCommitFenceBindings.withInitialBindWait(ensureInstalled),
        zoneValues: {_startupSessionKey: readSession},
      );
    } on AuthFenceWait {
      rethrow;
    } catch (_) {
      // Installation can fail before a typed adapter exists (for example a
      // SQLite read/open failure). Startup must remain retryable without
      // interrupting the app's load join or changing credentials. Direct
      // ensureInstalled/business calls retain their original failure semantics.
      throw const AuthStorageWait();
    }
    final producer = transitions ?? AuthCommitFenceBindings.sessionTransitions;
    if (producer is ControllerSessionTransitions) {
      return producer.recoverAtStartup(
        readSession: readSession, prepareReconfirmedLogin: prepareReconfirmedLogin,
      );
    }
    final result = producer == null
        ? AuthStartupRecovery.unavailable
        : AuthStartupRecovery.none;
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authRecovery,
      RuntimeDiagStage.result,
      code: result.name,
    );
    return result;
  }
}

const _preparationSchema =
    '''CREATE TABLE IF NOT EXISTS auth_transition_preparation(
  id INTEGER PRIMARY KEY CHECK(id=1),producer_version INTEGER NOT NULL,
  db_incarnation TEXT NOT NULL,auth_generation INTEGER NOT NULL,
  operation_id TEXT NOT NULL,descriptor TEXT NOT NULL)''';
