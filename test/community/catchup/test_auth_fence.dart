// Scenario setup/observation only. Business authority is the real ProductAuthFence
// used by the harness; this helper neither mints tickets nor validates writes.
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor, ConflictAlgorithm;

class AuthSnapshot {
  AuthSnapshot({
    required this.dbUuid,
    required this.generation,
    required this.phase,
    required this.ownerId,
    required this.loginInstance,
    required this.pendingOpId,
    required this.lastCompletedOpId,
    required this.lastCompletedDescriptor,
  });
  final String dbUuid, phase;
  final int generation;
  final String? ownerId,
      loginInstance,
      pendingOpId,
      lastCompletedOpId,
      lastCompletedDescriptor;
}

class FixtureAuthState {
  FixtureAuthState(this.store, {this.maxGeneration = 0x7fffffffffffffff});
  final CommunityStore store;
  final int maxGeneration;
  Future<AuthSnapshot?> readSnapshot(DatabaseExecutor ex) async {
    try {
      final uuid = await store.meta('db_incarnation', ex);
      if (uuid == null || uuid.isEmpty) return null;
      final row = await core.AuthCommitFence(
        store: store,
        dbUuid: uuid,
      ).readAuthority(ex);
      if (row == null) return null;
      return AuthSnapshot(
        dbUuid: row.dbUuid,
        generation: row.generation,
        phase: core.authPhaseName(row.phase),
        ownerId: row.ownerId,
        loginInstance: row.loginInstance,
        pendingOpId: row.pendingOpId,
        lastCompletedOpId: row.row['last_completed_op_id'] as String?,
        lastCompletedDescriptor:
            row.row['last_completed_descriptor'] as String?,
      );
    } on core.AuthFenceWait {
      return null;
    }
  }

  Future<Map<String, Object?>?> currentScope(DatabaseExecutor ex) async {
    final c = await store.activeContext(ex);
    if (c == null) return null;
    return {
      'fingerprint': c['contributor_fingerprint'],
      'dataset': c['dataset_key'],
      'local': await store.localDatasetId(ex),
      'connection': c['connection_id'],
      'epoch': c['writer_epoch'],
      'grant': c['consent_grant_id'],
    };
  }

  Future<void> initializeStable({
    required String owner,
    required String loginInstance,
    DatabaseExecutor? executor,
  }) async {
    final ex = executor ?? store.db;
    await ex.execute(core.AuthCommitFence.schema);
    await ex.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': await store.meta('db_incarnation', ex),
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': owner,
      'login_instance': loginInstance,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<int> beginTransition({
    required String opId,
    required String kind,
    required String descriptor,
    int? expectedGeneration,
  }) => store.transaction((tx) async {
    final s = await readSnapshot(tx);
    if (s == null) throw const AuthUnavailable('auth_fence_unavailable');
    if (s.pendingOpId == opId) return s.generation;
    if (s.pendingOpId != null) {
      throw const AuthUnavailable('transition_pending');
    }
    if (expectedGeneration != null && expectedGeneration != s.generation) {
      throw const AuthUnavailable('stale_auth');
    }
    if (s.generation >= maxGeneration) {
      throw const AuthUnavailable('capacity_wait');
    }
    await tx.update('auth_authority', {
      'auth_generation': s.generation + 1,
      'phase': 'transitioning',
      'pending_op_id': opId,
      'transition_kind': kind,
      'target_descriptor': descriptor,
    }, where: 'id=1');
    return s.generation + 1;
  });
  Future<int> finishTransition({
    required String opId,
    required String descriptor,
    String phase = AuthPhase.stable,
    String? owner,
    String? loginInstance,
  }) => store.transaction((tx) async {
    final s = await readSnapshot(tx);
    if (s == null) throw const AuthUnavailable('auth_fence_unavailable');
    if (s.lastCompletedOpId == opId && s.pendingOpId == null) {
      return s.generation;
    }
    if (s.pendingOpId != opId || s.phase != 'transitioning') {
      throw const AuthUnavailable('stale_auth');
    }
    if (phase == 'stable' &&
        ((owner ?? '').isEmpty || (loginInstance ?? '').isEmpty)) {
      throw const AuthUnavailable('auth_fence_unavailable');
    }
    await tx.update('auth_authority', {
      'phase': phase,
      'owner_id': phase == 'logged_out' ? null : owner,
      'login_instance': phase == 'logged_out' ? null : loginInstance,
      'pending_op_id': null,
      'transition_kind': null,
      'target_descriptor': null,
      'last_completed_op_id': opId,
      'last_completed_descriptor': descriptor,
      'last_completed_generation': s.generation,
      'last_completed_phase': phase,
    }, where: 'id=1');
    return s.generation;
  });
}

// Deliberately invalid-provider view for G4/DB-mismatch negative controls only.
// ProductAuthFence never accepts this class for SQL authority.
class TestAuthTicket implements AuthTicket {
  const TestAuthTicket({
    required this.dbUuid,
    required this.authGeneration,
    required this.ownerId,
    required this.loginInstance,
    this.scope = const {},
  });
  @override
  final String dbUuid, ownerId, loginInstance;
  @override
  final int authGeneration;
  @override
  final Map<String, Object?> scope;
}
