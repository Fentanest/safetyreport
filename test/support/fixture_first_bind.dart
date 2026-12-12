// First bind for tests whose subject is the native control protocol (bootstrap, ownership, mailbox, recovery
// races), not creation provenance. It runs the REAL CONTROL path — ActivationFirstBind (native status first:
// Same bound D = ExistingVerified, other D refused, never-bound = activation) and activateThenFirstBind ordering
// (ACTIVATING → SQL activated → external ACTIVATED → verify) — over an in-memory OWNER record that is PUBLISHED
// for the D this bootstrap binds. It does NOT test the on-disk OWNER record, the D/record agreement or the file
// guard: those are covered by test/community/auth/bootstrap_first_bind_test.dart (another D refused) and
// test/community/auth/creation_first_bind_host_test.dart (actual reader and port on a real host).
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';

const _fixtureOperation = 'f1f1f1f1-0000-4000-8000-00000000f1f1';
const _fixtureStore = 'fixture-community.db';

final class FixtureFirstBind implements BootstrapFirstBind {
  FixtureFirstBind();
  _MemoryOwner? _owner;

  /// Transitions the in-memory record went through (for tests that want to see the activation order).
  List<String> get log => _owner?.log ?? const [];

  @override
  Future<T> bind<T>({
    required String capability,
    required String dbUuid,
    required Future<Map<String, Object?>> Function() nativeStatus,
    required Future<T> Function() verify,
  }) {
    // One record per fixture and D: a re-entry (lost bind reply, retry) continues the same record forward.
    final owner = _owner?.dbUuid == dbUuid
        ? _owner!
        : (_owner = _MemoryOwner(dbUuid));
    return ActivationFirstBind(
      owner: owner,
      identity: _MemoryReader(dbUuid),
    ).bind<T>(
      capability: capability,
      dbUuid: dbUuid,
      nativeStatus: nativeStatus,
      verify: verify,
    );
  }
}

final class _MemoryReader implements CreationIdentityReader {
  const _MemoryReader(this.dbUuid);
  final String dbUuid;
  @override
  Future<CreationIdentityRead> readCurrent() async => CreationIdentityPresent(
    logicalStore: _fixtureStore,
    creationOperationId: _fixtureOperation,
    dbUuid: dbUuid,
  );
}

final class _MemoryOwner implements CreationActivationPort, OwnerCreationGuard {
  _MemoryOwner(this.dbUuid);
  final String dbUuid;
  final log = <String>[];
  CreationRecordPhase phase = CreationRecordPhase.published;
  CreationSqlPhase sql = CreationSqlPhase.beforeActivated;
  CreationActivationBinding? binding;
  bool held = false;

  CreationRecordObservation _seen() => CreationRecordObservation(
    phase: phase,
    sqlPhase: sql,
    binding: binding,
    creationOperationId: _fixtureOperation,
    dbUuid: dbUuid,
  );

  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async {
    if (held) throw const CreationActivationRefused('creation_lock_busy');
    held = true;
    log.add('acquire');
    return this;
  }

  @override
  Future<CreationRecordObservation> observe() async => _seen();

  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding value,
  ) async {
    log.add('pinActivating');
    phase = CreationRecordPhase.activating;
    binding = value;
    return _seen();
  }

  @override
  Future<CreationRecordObservation> commitSqlActivated() async {
    log.add('commitSqlActivated');
    sql = CreationSqlPhase.activated;
    return _seen();
  }

  @override
  Future<CreationRecordObservation> persistExternalActivated() async {
    log.add('persistExternalActivated');
    phase = CreationRecordPhase.activated;
    return _seen();
  }

  @override
  Future<void> release() async {
    log.add('release');
    held = false;
  }
}
