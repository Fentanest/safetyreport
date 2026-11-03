// Explicit standalone algorithm fixture. Every SQL callback gets a genuine core
// tx/WC on the SAME database. It does not model a whole product unit's lifetime
// or replace the prepared-unit/product integration tests.
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import '../community/auth/auth_fence_fixture.dart' show WritePort;

class _Reader implements AuthSessionReader {
  const _Reader([
    this.owner = 'algorithm-owner',
    this.login = 'algorithm-login',
  ]);
  final String owner, login;
  @override
  Future<AuthSessionIdentity?> readIdentity() async =>
      AuthSessionIdentity(owner: owner, loginInstance: login);
}

final _seeded = Expando<Future<CommunityStore>>();
Future<CommunityStore> _seed(
  Database db, {
  String owner = 'algorithm-owner',
}) async {
  final store = CommunityStore.attached(db);
  await db.execute(
    'CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT)',
  );
  await db.execute(
    'CREATE TABLE IF NOT EXISTS context(id INTEGER PRIMARY KEY,state TEXT,dataset_key TEXT,contributor_fingerprint TEXT,connection_id TEXT,consent_grant_id TEXT,writer_epoch INTEGER,policy_version TEXT,consent_text_sha256 TEXT,source_app TEXT,source_mode TEXT,verified_at TEXT,inactive_reason TEXT)',
  );
  final local = await store.meta('local_dataset_id');
  if (local == null) await store.setMeta('local_dataset_id', 'algorithm-local');
  final uuid = await store.meta('db_incarnation');
  if (uuid == null) await store.setMeta('db_incarnation', 'algorithm-db');
  await db.execute(core.AuthCommitFence.schema);
  await db.insert('auth_authority', {
    'id': 1,
    'format_version': 1,
    'db_incarnation': await store.meta('db_incarnation'),
    'auth_generation': 1,
    'phase': 'stable',
    'owner_id': owner,
    'login_instance': 'algorithm-login',
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  return store;
}

UnitSqlRunner algorithmSqlRunner(DatabaseExecutor executor) =>
    <T>(action) async {
      if (executor is! Database) {
        throw ArgumentError('algorithm runner needs a root database');
      }
      if (UnitAuthSession.current != null ||
          core.AuthWriteContext.current != null) {
        throw StateError('algorithm fixture cannot replace a product writer');
      }
      final CommunityStore store;
      try {
        store = await (_seeded[executor] ??= _seed(executor));
      } catch (_) {
        _seeded[executor] = null;
        rethrow;
      }
      final uuid = (await store.meta('db_incarnation'))!;
      final authority = ProductAuthFence(store, uuid);
      final native = WritePort(uuid: uuid);
      return core.AuthExecutionContext.run<T>(native, (execution) async {
        final ticket = await authority.captureTicket(
          const _Reader(),
          execution: execution,
          scope: const {},
        );
        return UnitAuthSession.run<T>(
          authority: authority,
          ticket: ticket,
          execution: execution,
          children: [],
          body: (session) => session.write<T>(action),
        );
      });
    };

/// Standalone lane algorithm fixture. The whole orchestration stays in one
/// real product/core execution; each SQL stage uses its original session.
Future<T> algorithmUnitBody<T>({
  required Database db,
  required String owner,
  required Future<T> Function(UnitAuthSession) body,
}) async {
  final store = await (_seeded[db] ??= _seed(db, owner: owner));
  final row = (await db.query('auth_authority', where: 'id=1')).single;
  final uuid = (await store.meta('db_incarnation'))!;
  final authority = ProductAuthFence(store, uuid);
  return core.AuthExecutionContext.run<T>(WritePort(uuid: uuid), (
    execution,
  ) async {
    final ticket = await authority.captureTicket(
      _Reader(row['owner_id'] as String, row['login_instance'] as String),
      execution: execution,
      scope: const {},
    );
    return UnitAuthSession.run<T>(
      authority: authority,
      ticket: ticket,
      execution: execution,
      children: [],
      body: body,
    );
  });
}
