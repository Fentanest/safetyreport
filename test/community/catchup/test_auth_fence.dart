// 시험 전용 AuthFencePort 구현 (공통 서비스 sol-m3a `feat/2.7.0-authfence` 병합 전의 대역).
// 제품 코드가 아니다: community.db의 auth_authority 행을 계약 §2.1 모양으로 흉내 내어
// tx 안 SQL 검증과 T_begin/T_finish 순서를 실제 SQLite로 시험한다.
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm, DatabaseExecutor;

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
  final String dbUuid;
  final int generation;
  final String phase;
  final String? ownerId;
  final String? loginInstance;
  final String? pendingOpId;
  final String? lastCompletedOpId;
  final String? lastCompletedDescriptor;
}

const _ddl = '''
CREATE TABLE IF NOT EXISTS auth_authority(
 id INTEGER PRIMARY KEY CHECK(id=1),
 format_version INTEGER NOT NULL,
 auth_generation INTEGER NOT NULL CHECK(auth_generation>0),
 phase TEXT NOT NULL,
 owner_id TEXT, login_instance TEXT,
 pending_op_id TEXT, transition_kind TEXT, target_descriptor TEXT,
 last_completed_op_id TEXT, last_completed_descriptor TEXT)''';

class TestAuthFence implements AuthFencePort {
  TestAuthFence(this.store, {this.maxGeneration = 0x7fffffffffffffff});
  final CommunityStore store;
  final int maxGeneration;

  // ---------------------------------------------------------------- 읽기 (SQL만)

  /// `db_incarnation`은 M1f가 요구하는 같은 업무 DB의 정본 UUID다 (별도 auth DB UUID 없음).
  Future<String?> _dbUuid(DatabaseExecutor ex) => store.meta('db_incarnation', ex);

  /// SQL만 사용한다. 행/표/형식 이상은 null(=unavailable)로 돌려 기본값·0세대를 만들지 않는다.
  Future<AuthSnapshot?> readSnapshot(DatabaseExecutor ex) async {
    try {
      final db = await _dbUuid(ex);
      if (db == null || db.isEmpty) return null;
      final rows = await ex.query('auth_authority', where: 'id=1');
      if (rows.length != 1) return null;
      final r = rows.single;
      final g = r['auth_generation'];
      final phase = r['phase'];
      if (r['format_version'] != 1 || g is! int || g < 1 || phase is! String) return null;
      return AuthSnapshot(
        dbUuid: db,
        generation: g,
        phase: phase,
        ownerId: r['owner_id'] as String?,
        loginInstance: r['login_instance'] as String?,
        pendingOpId: r['pending_op_id'] as String?,
        lastCompletedOpId: r['last_completed_op_id'] as String?,
        lastCompletedDescriptor: r['last_completed_descriptor'] as String?,
      );
    } catch (_) {
      return null; // 표 없음·손상: 기본 허용 0
    }
  }

  // ---------------------------------------------------------------- scope (정확 일치)

  /// 현재 DB의 M2 scope (SQL만). context가 active가 아니면 null.
  Future<Map<String, Object?>?> currentScope(DatabaseExecutor ex) async {
    final c = await store.activeContext(ex);
    if (c == null) return null;
    return {
      'fingerprint': c['contributor_fingerprint'],
      'dataset': c['dataset_key'],
      'local': await store.localDatasetId(ex),
      'connection': c['connection_id'],
      'epoch': (c['writer_epoch'] as num?)?.toInt(),
      'grant': c['consent_grant_id'],
    };
  }

  static bool sameScope(Map<String, Object?> want, Map<String, Object?>? cur) {
    if (cur == null) return false;
    for (final e in want.entries) {
      if ('${cur[e.key]}' != '${e.value}') return false;
    }
    return true;
  }

  // ---------------------------------------------------------------- ticket

  /// tx 밖: 외부 세션을 한 번 읽고(단일 snapshot) 별도 짧은 DB 읽기와 대조한다.
  /// owner와 login_instance를 **한 번에** 고정한다 (별도 provider 조합 금지).
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    Map<String, Object?> scope = const {},
  }) async {
    AuthSessionIdentity? session;
    try {
      session = await reader.readIdentity();
    } catch (_) {
      throw const AuthUnavailable('auth_fence_unavailable');
    }
    if (session == null || session.owner.isEmpty || session.loginInstance.isEmpty) {
      throw const AuthUnavailable('owner_unknown');
    }
    if (!session.usable) throw const AuthUnavailable('auth_session_unusable');
    final snap = await readSnapshot(store.db);
    if (snap == null) throw const AuthUnavailable('auth_fence_unavailable');
    if (snap.phase != AuthPhase.stable || snap.pendingOpId != null) {
      throw const AuthUnavailable('stale_auth');
    }
    final owner = snap.ownerId, login = snap.loginInstance;
    if (owner == null || owner.isEmpty || login == null || login.isEmpty) {
      throw const AuthUnavailable('auth_fence_unavailable');
    }
    if (owner != session.owner || login != session.loginInstance) {
      throw const AuthUnavailable('auth_session_mismatch');
    }
    if (scope.isNotEmpty && !sameScope(scope, await currentScope(store.db))) {
      throw const AuthUnavailable('stale_auth'); // 요청 scope != 현재 DB snapshot
    }
    return AuthTicket(
      dbUuid: snap.dbUuid,
      authGeneration: snap.generation,
      ownerId: owner,
      loginInstance: login,
      scope: Map.unmodifiable(scope),
    );
  }

  /// sqlOnly. 같은 executor의 SQL만 쓴다 (secure storage·HTTP·MethodChannel 호출 금지).
  /// 실패는 [AuthStale]로 던져 호출 tx를 **전체 rollback**한다.
  Future<void> requireAuthInTx(DatabaseExecutor tx, AuthTicket t) async {
    final snap = await readSnapshot(tx);
    if (snap == null) throw const AuthStale('auth_fence_unavailable');
    if (snap.dbUuid != t.dbUuid) throw const AuthStale('db_incarnation');
    if (snap.phase != AuthPhase.stable || snap.pendingOpId != null) {
      throw const AuthStale('transitioning');
    }
    if (snap.generation != t.authGeneration) throw const AuthStale('generation');
    if (snap.ownerId != t.ownerId || snap.loginInstance != t.loginInstance) {
      throw const AuthStale('identity');
    }
    if (t.scope.isNotEmpty && !sameScope(t.scope, await currentScope(tx))) {
      throw const AuthStale('scope');
    }
  }

  /// null = 통과, 아니면 사유 코드 (호출 쪽이 rollback/반환을 결정).
  @override
  Future<String?> checkInTx(DatabaseExecutor tx, AuthTicket t) async {
    try {
      await requireAuthInTx(tx, t);
      return null;
    } on AuthStale catch (e) {
      return e.reason;
    }
  }

  // ---------------------------------------------------------------- 전환 SQL 계층 (producer/시험용)

  /// 명시적 bootstrap/migration: 새 로그인 결합 또는 logged_out 초기화. 정상 업무 입구가
  /// 호출하지 않는다. DB incarnation이 없으면 만들지 않는다 (M1f 소유).
  Future<void> initializeStable({
    required String owner,
    required String loginInstance,
    DatabaseExecutor? executor,
  }) async {
    final ex = executor ?? store.db;
    await ex.execute(_ddl);
    await ex.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'auth_generation': 1,
      'phase': AuthPhase.stable,
      'owner_id': owner,
      'login_instance': loginInstance,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// T_begin: `auth_generation=g+1, phase=transitioning, pending_op_id=op`를 원자 저장.
  /// 이 commit이 옛 인증 권한 폐쇄의 선형화 지점이다. 같은 op 재호출은 기존 결과를 재발견한다.
  /// 이미 다른 pending이 있으면 Wait(throw).
  Future<int> beginTransition({
    required String opId,
    required String kind,
    required String descriptor,
    int? expectedGeneration,
  }) {
    return store.transaction<int>((tx) async {
      final snap = await readSnapshot(tx);
      if (snap == null) throw const AuthUnavailable('auth_fence_unavailable');
      if (snap.pendingOpId == opId) return snap.generation; // 동일 op 재발견
      if (snap.pendingOpId != null) throw const AuthUnavailable('transition_pending');
      if (expectedGeneration != null && snap.generation != expectedGeneration) {
        throw const AuthUnavailable('stale_auth');
      }
      if (snap.generation >= maxGeneration) throw const AuthUnavailable('capacity_wait');
      final g = snap.generation + 1;
      await tx.update('auth_authority', {
        'auth_generation': g,
        'phase': AuthPhase.transitioning,
        'pending_op_id': opId,
        'transition_kind': kind,
        'target_descriptor': descriptor,
      }, where: 'id=1');
      return g;
    });
  }

  /// T_finish: `(dbUuid, g+1, op, transitioning)`를 CAS해 새 업무 권한을 개방한다.
  /// 같은 generation을 유지한다. 응답 유실 뒤 같은 op 재호출은 완료 receipt를 재발견한다.
  Future<int> finishTransition({
    required String opId,
    required String descriptor,
    String phase = AuthPhase.stable,
    String? owner,
    String? loginInstance,
  }) {
    return store.transaction<int>((tx) async {
      final snap = await readSnapshot(tx);
      if (snap == null) throw const AuthUnavailable('auth_fence_unavailable');
      if (snap.lastCompletedOpId == opId && snap.pendingOpId == null) {
        return snap.generation; // 완료 receipt 재발견
      }
      if (snap.pendingOpId != opId || snap.phase != AuthPhase.transitioning) {
        throw const AuthUnavailable('stale_auth'); // 다른 op의 pending을 지울 수 없다
      }
      if (phase == AuthPhase.stable &&
          ((owner ?? '').isEmpty || (loginInstance ?? '').isEmpty)) {
        throw const AuthUnavailable('auth_fence_unavailable');
      }
      await tx.update('auth_authority', {
        'phase': phase,
        'owner_id': phase == AuthPhase.loggedOut ? null : owner,
        'login_instance': phase == AuthPhase.loggedOut ? null : loginInstance,
        'pending_op_id': null,
        'transition_kind': null,
        'target_descriptor': null,
        'last_completed_op_id': opId,
        'last_completed_descriptor': descriptor,
      }, where: 'id=1');
      return snap.generation;
    });
  }
}
