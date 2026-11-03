// Campaign run durable store (A2-1, stage 1).
//
// Persists the campaign state machine, NOT the run_id value itself (B2:
// run_id source is W4; see run_key.dart). All read/write helpers accept an
// optional [DatabaseExecutor] so callers inside a sqflite transaction pass
// the transaction executor instead of opening a nested transaction (R9).
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'run_key.dart';
import '../auth/auth_commit_fence.dart' as core;
import '../auth/authorized_sql.dart' as auth;
import '../auth/product_auth_fence.dart' show authorizedV3StateRoot;
import '../v3/persistence.dart' show V3WriteExecutor;

/// Durable campaign states. `complete` is only reachable through
/// [CampaignStore.markCompleteCertified] with a verified server certificate;
/// time passing (including >= 7 days) never completes a run.
class CampaignStates {
  static const scheduled = 'scheduled';
  static const active = 'active';
  static const superseded = 'superseded';
  static const complete = 'complete';

  static const all = [scheduled, active, superseded, complete];
}

/// Outcome of [CampaignStore.observeSignal] for one incoming signal.
enum CampaignSignalOutcome {
  /// New run row created in `scheduled` state.
  acceptedNew,

  /// Same key already stored; row untouched (idempotent).
  duplicateIgnored,

  /// Incoming generation is older than the stored one for the same
  /// account/dataset/local scope; ignored.
  staleIgnored,

  /// Newer generation replaced older rows (marked `superseded`, unmet
  /// goals carried over) and a new `scheduled` row was created.
  supersededPrevious,
}

class CampaignAttemptReasons {
  static const first = 'first';
  static const rollover = 'rollover';
  static const contentChange = 'content_change';
  static const staleTarget = 'stale_target';
  static const rollReasons = [rollover, contentChange, staleTarget];
}

enum CampaignRollOutcome { rolled, staleAttempt, runTerminal, notFound }

enum FreezeOutcome { frozen, replayed, changedRejected, notOpenRejected }

class CampaignAttemptRecord {
  CampaignAttemptRecord({
    required this.runKey,
    required this.seq,
    required this.binding,
    required this.reason,
    required this.open,
    required this.closedReason,
    required this.archivedCheckpoint,
  });
  final String runKey;
  final int seq;
  final Map<String, Object?> binding;
  final String reason;
  final bool open;
  final String? closedReason;
  final Map<String, Object?>? archivedCheckpoint;
}

class CampaignRunRecord {
  CampaignRunRecord({
    required this.key,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
    required this.checkpoint,
    required this.leaseOwner,
    required this.leaseUntil,
    required this.nextRetryAt,
    required this.unmet,
    required this.manifestVersion,
    this.attemptSeq = 1,
  });

  final CampaignRunKey key;
  final int attemptSeq;
  final String state;
  final DateTime createdAt;
  final DateTime updatedAt;
  final Map<String, Object?> checkpoint;
  final String? leaseOwner;
  final DateTime? leaseUntil;
  final DateTime? nextRetryAt;
  final List<String> unmet;
  final String? manifestVersion;

  Map<String, Object?> toJson() => {
    'key': key.keyString,
    'state': state,
    'created_at': createdAt.toUtc().toIso8601String(),
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'checkpoint': checkpoint,
    'lease_owner': leaseOwner,
    'lease_until': leaseUntil?.toUtc().toIso8601String(),
    'next_retry_at': nextRetryAt?.toUtc().toIso8601String(),
    'unmet': unmet,
    'manifest_version': manifestVersion,
  };
}

const _schema = '''
CREATE TABLE IF NOT EXISTS campaign_runs(
  run_key TEXT PRIMARY KEY,
  account_id TEXT NOT NULL,
  dataset_key TEXT NOT NULL,
  local_dataset_id TEXT NOT NULL,
  generation INTEGER NOT NULL,
  state TEXT NOT NULL,
  created_at_ms INTEGER NOT NULL,
  updated_at_ms INTEGER NOT NULL,
  checkpoint_json TEXT NOT NULL DEFAULT '{}',
  lease_owner TEXT,
  lease_until_ms INTEGER,
  next_retry_ms INTEGER,
  unmet_json TEXT NOT NULL DEFAULT '[]',
  manifest_version TEXT
);
''';

const _attemptSchemas = [
  '''
CREATE TABLE IF NOT EXISTS campaign_attempts(
  run_key TEXT NOT NULL,
  attempt_seq INTEGER NOT NULL,
  binding_json TEXT NOT NULL DEFAULT '{}',
  reason TEXT NOT NULL,
  state TEXT NOT NULL,
  closed_reason TEXT,
  archived_checkpoint_json TEXT,
  created_at_ms INTEGER NOT NULL,
  closed_at_ms INTEGER,
  PRIMARY KEY(run_key, attempt_seq)
)''',
  '''
CREATE TABLE IF NOT EXISTS campaign_attempt_items(
  run_key TEXT NOT NULL,
  attempt_seq INTEGER NOT NULL,
  page_idx INTEGER NOT NULL,
  items_json TEXT NOT NULL,
  PRIMARY KEY(run_key, attempt_seq, page_idx)
)''',
  '''
CREATE TABLE IF NOT EXISTS campaign_attempt_source(
  run_key TEXT NOT NULL,
  attempt_seq INTEGER NOT NULL,
  source_key TEXT NOT NULL,
  content_revision INTEGER NOT NULL,
  raw_sha TEXT,
  supp_sha TEXT,
  state TEXT NOT NULL,
  PRIMARY KEY(run_key, attempt_seq, source_key)
)''',
];

const _scopeIndex = '''
CREATE INDEX IF NOT EXISTS campaign_runs_scope
ON campaign_runs(account_id, dataset_key, local_dataset_id, generation)
''';

/// Durable store for the A2-1 state machine. Wraps a sqflite [Database]
/// opened by the caller (ffi in tests, app database on device).
///
/// WARNING (P3-3): every mutating method opens its own exclusive
/// `db.transaction` when [executor] is omitted. Inside an outer transaction
/// always pass the transaction executor (`executor: tx`); opening a nested
/// transaction on the same database deadlocks (I2 R2 P1 precedent,
/// `reviews/mobile-7f82a1b6.md`). Reads combined with writes in one
/// transaction must use the same executor throughout.
class CampaignStore {
  CampaignStore(this.db, {this.writeRunner})
    : _sql = null, _authTicket = null, _authContext = null, _fixtureSql = null;

  /// Explicit standalone algorithm/seed fixture. It cannot be used from an
  /// ordinary unit or common writer zone; product roots use writeRunner.
  CampaignStore.sqlFixture(this.db, {required V3WriteExecutor transaction})
    : writeRunner = null, _fixtureSql = transaction,
      _sql = null, _authTicket = null, _authContext = null;

  /// SQL-only view inside the common writer's original transaction. Creating
  /// this view never opens another transaction or acquires another permit.
  CampaignStore.inWrite(
    this.db, {
    required Transaction executor,
    required auth.AuthTicket ticket,
    required core.AuthWriteContext writeContext,
  }) : writeRunner = null, _fixtureSql = null, _sql = executor,
       _authTicket = ticket,
       _authContext = writeContext {
    final unit = _unit();
    if (!identical(unit.ticket, ticket) ||
        !identical(core.AuthWriteContext.current, writeContext) ||
        !identical(writeContext.executor, executor)) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('write_context_required'));
    }
  }

  final Database db;
  final auth.UnitSqlRunner? writeRunner;
  final V3WriteExecutor? _fixtureSql;

  void _requireFixture() {
    if (auth.UnitAuthSession.current != null || core.AuthWriteContext.current != null) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('sql_fixture_in_product'));
    }
  }

  auth.UnitAuthSession _unit() {
    final session = auth.UnitAuthSession.current;
    if (session == null) {
      auth.AuthSqlInvocation.deny(const auth.AuthUnavailable('unit_writer_required'));
    }
    if (core.AuthWriteContext.current == null) {
      // The issuing bridge checks the opaque ticket's actual Database without
      // exposing/unwrapping it here. This creates no SQL or permission.
      authorizedV3StateRoot(database: db, ticket: session.ticket,
          write: session.write, scope: '__campaign_binding');
    }
    // Inside SQL, explicit helpers use ONLY the supplied tx. requireInTx below
    // verifies that tx/WC against the original ticket; no root DB is opened.
    return session;
  }

  Future<void> _requireWrite(DatabaseExecutor? executor) async {
    if (_sql != null) {
      final target = _executor(executor);
      await _unit().requireInTx(target, _authContext!);
      return;
    }
    if (_fixtureSql != null) {
      final wc = core.AuthWriteContext.current;
      if (executor is Transaction && wc != null && auth.UnitAuthSession.current != null) {
        await _unit().requireInTx(executor, wc); return;
      }
      _requireFixture(); return;
    }
    if (executor != null) {
      final wc = core.AuthWriteContext.current;
      if (executor is! Transaction || wc == null) {
        auth.AuthSqlInvocation.deny(const auth.AuthStale('write_context_required'));
      }
      await _unit().requireInTx(executor, wc);
    } else if (writeRunner == null) {
      auth.AuthSqlInvocation.deny(const auth.AuthUnavailable('write_runner_required'));
    }
  }
  final Transaction? _sql;
  final auth.AuthTicket? _authTicket;
  final core.AuthWriteContext? _authContext;

  DatabaseExecutor _executor([DatabaseExecutor? requested]) {
    final target = requested ?? _sql ?? db;
    final context = _authContext;
    if (context != null &&
        (!identical(core.AuthWriteContext.current, context) ||
         !identical(context.executor, target) ||
         !identical(_unit().ticket, _authTicket))) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('write_context_required'));
    }
    return target;
  }

  Future<void> init([DatabaseExecutor? ex]) async {
    if (ex == null && _sql == null) {
      return transaction<void>((tx) => init(tx));
    }
    await _requireWrite(ex);
    final target = _executor(ex);
    await target.execute(_schema);
    await target.execute(_scopeIndex);
    final cols = await target.rawQuery('PRAGMA table_info(campaign_runs)');
    if (!cols.any((c) => c['name'] == 'attempt_seq')) {
      await target.execute(
          'ALTER TABLE campaign_runs ADD COLUMN attempt_seq INTEGER NOT NULL DEFAULT 1');
    }
    for (final ddl in _attemptSchemas) {
      await target.execute(ddl);
    }
    // 항상 open attempt 1개: attempt 행이 없는 기존 run은 attempt 1을 보충한다.
    final orphans = await target.rawQuery(
        'SELECT run_key, created_at_ms FROM campaign_runs WHERE run_key NOT IN '
        '(SELECT run_key FROM campaign_attempts)');
    for (final row in orphans) {
      await target.insert('campaign_attempts', {
        'run_key': row['run_key'],
        'attempt_seq': 1,
        'binding_json': '{}',
        'reason': CampaignAttemptReasons.first,
        'state': 'open',
        'created_at_ms': row['created_at_ms'],
      });
      await target.update('campaign_runs', {'attempt_seq': 1},
          where: 'run_key=?', whereArgs: [row['run_key']]);
    }
  }

  Future<T> transaction<T>(Future<T> Function(Transaction tx) action) async {
    final tx = _sql;
    if (tx != null) {
      await _requireWrite(tx);
      return action(tx);
    }
    final fixture = _fixtureSql;
    if (fixture != null) { _requireFixture(); return fixture<T>(action); }
    final runner = writeRunner;
    if (runner == null) {
      auth.AuthSqlInvocation.deny(const auth.AuthUnavailable('write_runner_required'));
    }
    final unit = _unit();
    return runner<T>((tx, wc) async {
      await unit.requireInTx(tx, wc);
      return action(tx);
    });
  }

  Future<bool> _booleanTransaction(Future<bool> Function(Transaction) action) async {
    try { return await transaction<bool>(action); }
    on auth.AuthBusinessWriteDeclined { return false; }
  }

  Map<String, Object?> _rowOf(CampaignRunKey key, {required String state, required DateTime now, List<String> unmet = const [], String? manifestVersion}) =>
      {
        'run_key': key.stableId,
        'account_id': key.accountId,
        'dataset_key': key.datasetKey,
        'local_dataset_id': key.localDatasetId,
        'generation': key.generation,
        'state': state,
        'created_at_ms': now.toUtc().millisecondsSinceEpoch,
        'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
        'checkpoint_json': jsonEncode({}),
        'lease_owner': null,
        'lease_until_ms': null,
        'next_retry_ms': null,
        'unmet_json': jsonEncode(unmet),
        'manifest_version': manifestVersion,
      };

  CampaignRunRecord _parse(Map<String, Object?> row) => CampaignRunRecord(
    key: CampaignRunKey(
      accountId: row['account_id'] as String,
      datasetKey: row['dataset_key'] as String,
      localDatasetId: row['local_dataset_id'] as String,
      generation: (row['generation'] as num).toInt(),
    ),
    state: row['state'] as String,
    createdAt: DateTime.fromMillisecondsSinceEpoch(
      (row['created_at_ms'] as num).toInt(),
      isUtc: true,
    ),
    updatedAt: DateTime.fromMillisecondsSinceEpoch(
      (row['updated_at_ms'] as num).toInt(),
      isUtc: true,
    ),
    checkpoint: ((row['checkpoint_json'] == null || (row['checkpoint_json'] as String).isEmpty)
        ? <String, Object?>{}
        : (jsonDecode(row['checkpoint_json'] as String) as Map).cast<String, Object?>()),
    leaseOwner: row['lease_owner'] as String?,
    leaseUntil: row['lease_until_ms'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            (row['lease_until_ms'] as num).toInt(),
            isUtc: true,
          ),
    nextRetryAt: row['next_retry_ms'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            (row['next_retry_ms'] as num).toInt(),
            isUtc: true,
          ),
    unmet: ((row['unmet_json'] == null || (row['unmet_json'] as String).isEmpty)
        ? <String>[]
        : (jsonDecode(row['unmet_json'] as String) as List).map((e) => '$e').toList()),
    manifestVersion: row['manifest_version'] as String?,
    attemptSeq: (row['attempt_seq'] as num?)?.toInt() ?? 1,
  );

  Future<CampaignSignalOutcome> _observe(CampaignRunKey key, DateTime now, DatabaseExecutor ex,
      Map<String, Object?> binding) async {
    final existing = await ex.query(
      'campaign_runs',
      where: 'run_key=?',
      whereArgs: [key.stableId],
    );
    if (existing.isNotEmpty) {
      return CampaignSignalOutcome.duplicateIgnored;
    }
    final siblings = await ex.query(
      'campaign_runs',
      where: 'account_id=? AND dataset_key=? AND local_dataset_id=?',
      whereArgs: [key.accountId, key.datasetKey, key.localDatasetId],
    );
    var maxGeneration = 0;
    for (final row in siblings) {
      final generation = (row['generation'] as num).toInt();
      if (generation > maxGeneration) maxGeneration = generation;
    }
    if (key.generation <= maxGeneration) {
      return CampaignSignalOutcome.staleIgnored;
    }
    // Newer generation: supersede older unfinished rows and carry unmet.
    final carried = <String>{};
    var supersededAny = false;
    for (final row in siblings) {
      if (row['state'] == CampaignStates.complete) continue;
      carried.addAll(_unmetOf(row));
      await _terminate(row['run_key'] as String, now, ex);
      supersededAny = true;
    }
    if (siblings.isEmpty) {
      // Soft reset: same account+dataset under a previous local identity.
      // Carry its unmet goals over and terminate the old run so that
      // `needs_source_device` guidance is not lost (P3-1).
      final previous = await ex.query(
        'campaign_runs',
        where: 'account_id=? AND dataset_key=? AND local_dataset_id!=? AND state IN (?,?)',
        whereArgs: [key.accountId, key.datasetKey, key.localDatasetId, CampaignStates.scheduled, CampaignStates.active],
      );
      for (final row in previous) {
        carried.addAll(_unmetOf(row));
        await _terminate(row['run_key'] as String, now, ex);
        supersededAny = true;
      }
    }
    await ex.insert('campaign_runs', _rowOf(key, state: CampaignStates.scheduled, now: now, unmet: carried.toList()));
    await ex.insert('campaign_attempts', {
      'run_key': key.stableId,
      'attempt_seq': 1,
      'binding_json': jsonEncode(binding),
      'reason': CampaignAttemptReasons.first,
      'state': 'open',
      'created_at_ms': now.toUtc().millisecondsSinceEpoch,
    });
    return supersededAny
        ? CampaignSignalOutcome.supersededPrevious
        : CampaignSignalOutcome.acceptedNew;
  }

  static List<String> _unmetOf(Map<String, Object?> row) {
    final raw = row['unmet_json'];
    if (raw == null || (raw as String).isEmpty) return <String>[];
    return (jsonDecode(raw) as List).map((e) => '$e').toList();
  }

  Future<void> _terminate(String runKey, DateTime now, DatabaseExecutor ex) async {
    final cp = await ex.query('campaign_runs',
        columns: ['checkpoint_json'], where: 'run_key=?', whereArgs: [runKey]);
    await ex.update(
      'campaign_attempts',
      {
        'state': 'closed',
        'closed_reason': 'run_terminal',
        'archived_checkpoint_json':
            cp.isEmpty ? '{}' : (cp.first['checkpoint_json'] as String? ?? '{}'),
        'closed_at_ms': now.toUtc().millisecondsSinceEpoch,
      },
      where: 'run_key=? AND state=?',
      whereArgs: [runKey, 'open'],
    );
    await ex.update(
      'campaign_runs',
      {
        'state': CampaignStates.superseded,
        'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
      },
      where: 'run_key=?',
      whereArgs: [runKey],
    );
  }

  /// Records one incoming campaign signal. Idempotent for duplicates,
  /// ignores stale (older) generations, and supersedes older unfinished
  /// rows when a newer generation arrives (carrying unmet goals).
  Future<CampaignSignalOutcome> observeSignal(
    CampaignRunKey key, {
    required DateTime now,
    Map<String, Object?> binding = const {},
    DatabaseExecutor? executor,
  }) async {
    await _requireWrite(executor);
    if (executor != null) return _observe(key, now, executor, binding);
    return transaction((tx) => _observe(key, now, tx, binding));
  }

  /// 현재 open attempt를 닫고 새 attempt를 연다(한 tx). 옛 attempt의
  /// checkpoint는 archived에 보존되고 아무것도 삭제하지 않는다. 기대 seq가
  /// 다르면 [CampaignRollOutcome.staleAttempt], 종결 run이면 runTerminal.
  Future<CampaignRollOutcome> rollAttempt(
    CampaignRunKey key, {
    required String reason,
    required int expectedSeq,
    required DateTime now,
    Map<String, Object?> binding = const {},
    DatabaseExecutor? executor,
  }) async {
    await _requireWrite(executor);
    if (!CampaignAttemptReasons.rollReasons.contains(reason)) {
      throw ArgumentError('unknown attempt reason $reason');
    }
    Future<CampaignRollOutcome> apply(DatabaseExecutor ex) async {
      final rows = await ex.query('campaign_runs',
          where: 'run_key=?', whereArgs: [key.stableId]);
      if (rows.isEmpty) return CampaignRollOutcome.notFound;
      final row = rows.single;
      final state = row['state'];
      if (state != CampaignStates.scheduled && state != CampaignStates.active) {
        return CampaignRollOutcome.runTerminal;
      }
      final current = (row['attempt_seq'] as num).toInt();
      if (current != expectedSeq) return CampaignRollOutcome.staleAttempt;
      final ms = now.toUtc().millisecondsSinceEpoch;
      final closed = await ex.update(
        'campaign_attempts',
        {
          'state': 'closed',
          'closed_reason': reason,
          'archived_checkpoint_json': (row['checkpoint_json'] as String?) ?? '{}',
          'closed_at_ms': ms,
        },
        where: 'run_key=? AND attempt_seq=? AND state=?',
        whereArgs: [key.stableId, current, 'open'],
      );
      if (closed != 1) return CampaignRollOutcome.staleAttempt;
      await ex.insert('campaign_attempts', {
        'run_key': key.stableId,
        'attempt_seq': current + 1,
        'binding_json': jsonEncode(binding),
        'reason': reason,
        'state': 'open',
        'created_at_ms': ms,
      });
      await ex.update(
        'campaign_runs',
        {
          'checkpoint_json': '{}',
          'attempt_seq': current + 1,
          'updated_at_ms': ms,
        },
        where: 'run_key=? AND attempt_seq=?',
        whereArgs: [key.stableId, current],
      );
      return CampaignRollOutcome.rolled;
    }

    if (executor != null) return apply(executor);
    return transaction(apply);
  }

  /// run 행이 없는 key에 남은 **이력**(attempt 행 또는 동결 items/색인)이 있는가.
  /// 있으면 최초 생성(attempt 1)이 아니라 복구로 다뤄야 한다.
  Future<bool> hasRunHistory(CampaignRunKey key, DatabaseExecutor ex) async {
    for (final t in const [
      'campaign_attempts',
      'campaign_attempt_items',
      'campaign_attempt_source',
    ]) {
      final r = await ex.rawQuery(
          'SELECT 1 FROM $t WHERE run_key=? LIMIT 1', [key.stableId]);
      if (r.isNotEmpty) return true;
    }
    return false;
  }

  /// 그 seq가 동결 이력으로 점유됐는가: items **또는** source 색인 중 하나라도 있으면 점유다
  /// (한쪽이 소실돼도 남은 쪽은 그 판의 역사이며 미동결로 오인해 재사용하지 않는다).
  Future<bool> _hasFrozen(CampaignRunKey key, int seq, DatabaseExecutor ex) async {
    for (final t in const ['campaign_attempt_items', 'campaign_attempt_source']) {
      final r = await ex.rawQuery(
          'SELECT 1 FROM $t WHERE run_key=? AND attempt_seq=? LIMIT 1',
          [key.stableId, seq]);
      if (r.isNotEmpty) return true;
    }
    return false;
  }

  static bool _sameBinding(Map<String, Object?> a, Map<String, Object?> b) {
    const keys = [
      'connection_id',
      'consent_grant_id',
      'writer_epoch',
      'contributor_fingerprint',
    ];
    if (a.isEmpty || b.isEmpty) return false;
    return keys.every((k) => a[k] != null && '${a[k]}' == '${b[k]}');
  }

  /// run 행만 소실된 경우의 복구 (M2 G11). 이력은 삭제하지 않고 seq는 **남은 모든
  /// 근거(attempt 행·동결 items/색인)의 최댓값보다 크게** 시작하며 점유된 namespace를
  /// 재사용하지 않는다. 남은 open attempt는 ① 현재 binding과 같고 ② 동결이 없을 때만
  /// 그대로 쓴다(체크포인트를 잃었으므로 동결이 있으면 같은 manifest를 이을 수 없고,
  /// binding이 다르면 이전 binding의 attempt를 덮어쓰지 않고 새 seq로 넘긴다).
  /// 더 높은 세대 sibling이 있으면 null(stale). 반환: 현재 open attempt seq.
  Future<int?> recoverMissingRun(
    CampaignRunKey key, {
    required DateTime now,
    required Map<String, Object?> binding,
    required DatabaseExecutor executor,
  }) async {
    await _requireWrite(executor);
    final siblings = await executor.query('campaign_runs',
        where: 'account_id=? AND dataset_key=? AND local_dataset_id=?',
        whereArgs: [key.accountId, key.datasetKey, key.localDatasetId]);
    if (siblings.any((r) => (r['generation'] as num).toInt() > key.generation)) {
      return null;
    }
    final attempts = await executor.query('campaign_attempts',
        where: 'run_key=?', whereArgs: [key.stableId], orderBy: 'attempt_seq ASC');
    var maxSeq = attempts.isEmpty ? 0 : (attempts.last['attempt_seq'] as num).toInt();
    for (final t in const ['campaign_attempt_items', 'campaign_attempt_source']) {
      final r = await executor.rawQuery(
          'SELECT MAX(attempt_seq) m FROM $t WHERE run_key=?', [key.stableId]);
      final m = (r.first['m'] as num?)?.toInt() ?? 0;
      if (m > maxSeq) maxSeq = m;
    }
    final ms = now.toUtc().millisecondsSinceEpoch;
    Map<String, Object?>? open;
    for (final a in attempts) {
      if (a['state'] == 'open') open = a;
    }
    await executor.insert('campaign_runs', _rowOf(key, state: CampaignStates.scheduled, now: now));
    int seq;
    if (maxSeq == 0) {
      seq = 1;
      await executor.insert('campaign_attempts', {
        'run_key': key.stableId,
        'attempt_seq': 1,
        'binding_json': jsonEncode(binding),
        'reason': CampaignAttemptReasons.first,
        'state': 'open',
        'created_at_ms': ms,
      });
    } else {
      var reuse = false;
      if (open != null) {
        final openSeq = (open['attempt_seq'] as num).toInt();
        final frozen = await _hasFrozen(key, openSeq, executor);
        final openBinding = (jsonDecode(open['binding_json'] as String) as Map)
            .cast<String, Object?>();
        reuse = !frozen && _sameBinding(openBinding, binding) && openSeq == maxSeq;
        if (!reuse) {
          await executor.update(
            'campaign_attempts',
            {
              'state': 'closed',
              'closed_reason': frozen ? 'run_lost' : 'rolled_over',
              'archived_checkpoint_json': '{}',
              'closed_at_ms': ms,
            },
            where: 'run_key=? AND attempt_seq=?',
            whereArgs: [key.stableId, openSeq],
          );
        }
      }
      if (reuse) {
        seq = (open!['attempt_seq'] as num).toInt();
      } else {
        seq = maxSeq + 1;
        await executor.insert('campaign_attempts', {
          'run_key': key.stableId,
          'attempt_seq': seq,
          'binding_json': jsonEncode(binding),
          'reason': CampaignAttemptReasons.rollover,
          'state': 'open',
          'created_at_ms': ms,
        });
      }
    }
    await executor.update('campaign_runs', {'attempt_seq': seq},
        where: 'run_key=?', whereArgs: [key.stableId]);
    return seq;
  }

  CampaignAttemptRecord _attemptOf(Map<String, Object?> r) =>
      CampaignAttemptRecord(
        runKey: r['run_key'] as String,
        seq: (r['attempt_seq'] as num).toInt(),
        binding: (jsonDecode(r['binding_json'] as String) as Map)
            .cast<String, Object?>(),
        reason: r['reason'] as String,
        open: r['state'] == 'open',
        closedReason: r['closed_reason'] as String?,
        archivedCheckpoint: r['archived_checkpoint_json'] == null
            ? null
            : (jsonDecode(r['archived_checkpoint_json'] as String) as Map)
                .cast<String, Object?>(),
      );

  Future<List<CampaignAttemptRecord>> listAttempts(CampaignRunKey key,
      [DatabaseExecutor? ex]) async {
    if (_sql != null) await _requireWrite(ex);
    final rows = await (_executor(ex)).query('campaign_attempts',
        where: 'run_key=?', whereArgs: [key.stableId], orderBy: 'attempt_seq ASC');
    return rows.map(_attemptOf).toList();
  }

  Future<CampaignAttemptRecord?> openAttempt(CampaignRunKey key,
      [DatabaseExecutor? ex]) async {
    if (_sql != null) await _requireWrite(ex);
    final rows = await (_executor(ex)).query('campaign_attempts',
        where: 'run_key=? AND state=?', whereArgs: [key.stableId, 'open']);
    return rows.isEmpty ? null : _attemptOf(rows.single);
  }

  /// 동결 판(items + 항목별 색인)을 저장한다. 호출자는 checkpoint 쓰기와
  /// 같은 tx executor를 넘긴다.
  ///
  /// 불변식: ① 그 attempt가 run의 현재 open attempt일 때만 ② 최초 1회만
  /// 저장하고 이후는 **전체 내용이 같은 멱등 재생**만 허용(달라진 집합은
  /// [FreezeOutcome.changedRejected], 변경 0) ③ source 색인은 실제로 저장하는
  /// 같은 pages에서만 도출 ④ 닫힌 attempt는 새 동결 행을 얻지 못한다.
  Future<FreezeOutcome> freezeAttemptBoard(
    CampaignRunKey key,
    int attemptSeq, {
    required List<List<Map<String, Object?>>> pages,
    required DatabaseExecutor executor,
  }) async {
    await _requireWrite(executor);
    final run = await executor.query('campaign_runs',
        columns: ['attempt_seq'],
        where: 'run_key=?',
        whereArgs: [key.stableId]);
    final attempt = await executor.query('campaign_attempts',
        columns: ['state'],
        where: 'run_key=? AND attempt_seq=?',
        whereArgs: [key.stableId, attemptSeq]);
    if (run.isEmpty ||
        (run.single['attempt_seq'] as num).toInt() != attemptSeq ||
        attempt.isEmpty ||
        attempt.single['state'] != 'open') {
      return FreezeOutcome.notOpenRejected;
    }
    final existing = await loadFrozenPages(key, attemptSeq, executor);
    if (existing.isNotEmpty) {
      return jsonEncode(existing) == jsonEncode(pages)
          ? FreezeOutcome.replayed
          : FreezeOutcome.changedRejected;
    }
    for (var i = 0; i < pages.length; i++) {
      await executor.insert('campaign_attempt_items', {
        'run_key': key.stableId,
        'attempt_seq': attemptSeq,
        'page_idx': i,
        'items_json': jsonEncode(pages[i]),
      });
      for (final item in pages[i]) {
        await executor.insert('campaign_attempt_source', {
          'run_key': key.stableId,
          'attempt_seq': attemptSeq,
          'source_key': item['source_report_key'],
          'content_revision': item['content_revision'],
          'raw_sha': item['raw_sha256'],
          'supp_sha': item['supplement_sha256'],
          'state': item['state'],
        });
      }
    }
    return FreezeOutcome.frozen;
  }

  Future<List<List<Map<String, Object?>>>> loadFrozenPages(
      CampaignRunKey key, int attemptSeq,
      [DatabaseExecutor? ex]) async {
    if (_sql != null) await _requireWrite(ex);
    final rows = await (_executor(ex)).query('campaign_attempt_items',
        where: 'run_key=? AND attempt_seq=?',
        whereArgs: [key.stableId, attemptSeq],
        orderBy: 'page_idx ASC');
    return [
      for (final r in rows)
        [
          for (final e in jsonDecode(r['items_json'] as String) as List)
            (e as Map).cast<String, Object?>()
        ]
    ];
  }

  Future<CampaignRunRecord?> loadRun(CampaignRunKey key, [DatabaseExecutor? ex]) async {
    if (_sql != null) await _requireWrite(ex);
    final rows = await (_executor(ex)).query(
      'campaign_runs',
      where: 'run_key=?',
      whereArgs: [key.stableId],
    );
    if (rows.isEmpty) return null;
    return _parse(rows.first);
  }

  Future<List<CampaignRunRecord>> listScopeRuns(
    String accountId,
    String datasetKey,
    String localDatasetId, [
    DatabaseExecutor? ex,
  ]) async {
    if (_sql != null) await _requireWrite(ex);
    final rows = await (_executor(ex)).query(
      'campaign_runs',
      where: 'account_id=? AND dataset_key=? AND local_dataset_id=?',
      whereArgs: [accountId, datasetKey, localDatasetId],
      orderBy: 'generation ASC',
    );
    return rows.map(_parse).toList();
  }

  /// Fence shared by checkpoint/retry/complete writes (P2-1): the row must
  /// still be non-terminal, still be the same generation, and still be held
  /// by [owner]. Returns the number of affected rows (0 = lost race:
  /// superseded, completed, wrong generation, or foreign lease).
  static String _writeFence(String extraState) =>
      'run_key=? AND generation=? AND state $extraState AND lease_owner=?';

  Future<int> _guardedUpdate(
    CampaignRunKey key,
    String owner,
    Map<String, Object?> values,
    DatabaseExecutor ex, {
    String states = "IN ('${CampaignStates.scheduled}','${CampaignStates.active}')",
    int? expectedAttemptSeq,
  }) async {
    return ex.update(
      'campaign_runs',
      values,
      where: _writeFence(states) +
          (expectedAttemptSeq == null ? '' : ' AND attempt_seq=?'),
      whereArgs: [
        key.stableId,
        key.generation,
        owner,
        ?expectedAttemptSeq,
      ],
    );
  }

  Future<bool> _guarded(
    CampaignRunKey key,
    String owner,
    Map<String, Object?> values,
    DateTime now,
    DatabaseExecutor? executor, {
    String states = "IN ('${CampaignStates.scheduled}','${CampaignStates.active}')",
    int? expectedAttemptSeq,
  }) async {
    await _requireWrite(executor);
    final stamped = {
      ...values,
      'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
    };
    if (executor != null) {
      return (await _guardedUpdate(key, owner, stamped, executor,
              states: states, expectedAttemptSeq: expectedAttemptSeq)) >
          0;
    }
    return _booleanTransaction(
      (tx) async => (await _guardedUpdate(key, owner, stamped, tx,
              states: states, expectedAttemptSeq: expectedAttemptSeq)) >
          0,
    );
  }

  /// State transitions go through dedicated methods only (P2-1):
  /// `scheduled -> active` on slice claim, `active -> scheduled` on retry.
  /// `superseded` and `complete` are terminal and never left.
  /// Returns false when the fence no longer holds (0 rows affected).
  Future<bool> activateRun(
    CampaignRunKey key, {
    required String owner,
    required DateTime now,
    DatabaseExecutor? executor,
  }) =>
      _guarded(
        key,
        owner,
        {'state': CampaignStates.active},
        now,
        executor,
        states: "='${CampaignStates.scheduled}'",
      );

  /// Retry path back to `scheduled`. Terminal states never leave.
  Future<bool> rescheduleRun(
    CampaignRunKey key, {
    required String owner,
    required DateTime now,
    DatabaseExecutor? executor,
  }) =>
      _guarded(
        key,
        owner,
        {'state': CampaignStates.scheduled},
        now,
        executor,
        states: "='${CampaignStates.active}'",
      );

  /// Durable progress marker. Never touches `state`: pass a checkpoint
  /// without a `state` key (throws otherwise); state changes go through
  /// [activateRun]/[rescheduleRun]/[markCompleteCertified] only.
  /// Fenced by run key + generation + non-terminal state + lease owner;
  /// returns false when the writer already lost the run (P2-1).
  Future<bool> writeCheckpoint(
    CampaignRunKey key,
    Map<String, Object?> checkpoint, {
    required String owner,
    required DateTime now,
    int? expectedAttemptSeq,
    DatabaseExecutor? executor,
  }) async {
    if (checkpoint.containsKey('state')) {
      throw ArgumentError('checkpoint cannot carry state; use activateRun/rescheduleRun/markCompleteCertified');
    }
    return _guarded(
      key,
      owner,
      {'checkpoint_json': jsonEncode(checkpoint)},
      now,
      executor,
      expectedAttemptSeq: expectedAttemptSeq,
    );
  }

  /// Fenced like [writeCheckpoint]; false when the run is gone or foreign.
  Future<bool> setNextRetry(
    CampaignRunKey key,
    DateTime? at, {
    required String owner,
    required DateTime now,
    int? expectedAttemptSeq,
    DatabaseExecutor? executor,
  }) =>
      _guarded(
        key,
        owner,
        {'next_retry_ms': at?.toUtc().millisecondsSinceEpoch},
        now,
        executor,
        expectedAttemptSeq: expectedAttemptSeq,
      );

  /// Time passing never completes a run (7-day rule): returns false always.
  /// Kept as an explicit gate so reviewers see the rule is enforced.
  // ignore: avoid_positional_boolean_parameters
  static bool autoCompleteAllowed(DateTime createdAt, DateTime now) => false;

  /// Certified completion only: requires a non-empty verified certificate id.
  /// Fenced like [writeCheckpoint]; false when the run is gone or foreign,
  /// so a certified completion can never be rolled back by a stale write
  /// (and no write can roll back a completion either: terminal states fail
  /// every fence).
  Future<bool> markCompleteCertified(
    CampaignRunKey key, {
    required String certificateId,
    required bool certificateVerified,
    required String owner,
    required DateTime now,
    int? expectedAttemptSeq,
    DatabaseExecutor? executor,
  }) async {
    if (certificateId.isEmpty || !certificateVerified) {
      throw ArgumentError('completion requires a verified server certificate');
    }
    return _guarded(
      key,
      owner,
      {'state': CampaignStates.complete},
      now,
      executor,
      expectedAttemptSeq: expectedAttemptSeq,
    );
  }

  /// Exclusive run lease. Same owner may re-acquire; another owner is
  /// rejected while the lease is still valid.
  Future<bool> acquireLease(
    CampaignRunKey key,
    String owner,
    Duration duration, {
    required DateTime now,
    DatabaseExecutor? executor,
  }) async {
    await _requireWrite(executor);
    Future<bool> apply(DatabaseExecutor ex) async {
      final rows = await ex.query(
        'campaign_runs',
        columns: ['lease_owner', 'lease_until_ms'],
        where: 'run_key=?',
        whereArgs: [key.stableId],
      );
      if (rows.isEmpty) return false;
      final currentOwner = rows.first['lease_owner'] as String?;
      final untilMs = rows.first['lease_until_ms'] as num?;
      final until = untilMs == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(untilMs.toInt(), isUtc: true);
      if (currentOwner != null &&
          currentOwner != owner &&
          until != null &&
          until.isAfter(now.toUtc())) {
        return false;
      }
      await ex.update(
        'campaign_runs',
        {
          'lease_owner': owner,
          'lease_until_ms': now.toUtc().add(duration).millisecondsSinceEpoch,
          'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
        },
        where: 'run_key=?',
        whereArgs: [key.stableId],
      );
      return true;
    }

    if (executor != null) return apply(executor);
    return _booleanTransaction(apply);
  }

  Future<void> releaseLease(
    CampaignRunKey key,
    String owner, {
    required DateTime now,
    DatabaseExecutor? executor,
  }) async {
    await _requireWrite(executor);
    Future<void> apply(DatabaseExecutor ex) async {
      await ex.update(
        'campaign_runs',
        {
          'lease_owner': null,
          'lease_until_ms': null,
          'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
        },
        where: 'run_key=? AND lease_owner=?',
        whereArgs: [key.stableId, owner],
      );
    }

    if (executor != null) return apply(executor);
    return transaction(apply);
  }
}
