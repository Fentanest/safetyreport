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
  });

  final CampaignRunKey key;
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
  CampaignStore(this.db);

  final Database db;

  Future<void> init([DatabaseExecutor? ex]) async {
    final target = ex ?? db;
    await target.execute(_schema);
    await target.execute(_scopeIndex);
  }

  Future<T> transaction<T>(Future<T> Function(Transaction tx) action) =>
      db.transaction(action, exclusive: true);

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
  );

  Future<CampaignSignalOutcome> _observe(CampaignRunKey key, DateTime now, DatabaseExecutor ex) async {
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
    DatabaseExecutor? executor,
  }) async {
    if (executor != null) return _observe(key, now, executor);
    return transaction((tx) => _observe(key, now, tx));
  }

  Future<CampaignRunRecord?> loadRun(CampaignRunKey key, [DatabaseExecutor? ex]) async {
    final rows = await (ex ?? db).query(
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
    final rows = await (ex ?? db).query(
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
  }) async {
    return ex.update(
      'campaign_runs',
      values,
      where: _writeFence(states),
      whereArgs: [key.stableId, key.generation, owner],
    );
  }

  Future<bool> _guarded(
    CampaignRunKey key,
    String owner,
    Map<String, Object?> values,
    DateTime now,
    DatabaseExecutor? executor, {
    String states = "IN ('${CampaignStates.scheduled}','${CampaignStates.active}')",
  }) async {
    final stamped = {
      ...values,
      'updated_at_ms': now.toUtc().millisecondsSinceEpoch,
    };
    if (executor != null) {
      return (await _guardedUpdate(key, owner, stamped, executor, states: states)) > 0;
    }
    return transaction(
      (tx) async => (await _guardedUpdate(key, owner, stamped, tx, states: states)) > 0,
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
    );
  }

  /// Fenced like [writeCheckpoint]; false when the run is gone or foreign.
  Future<bool> setNextRetry(
    CampaignRunKey key,
    DateTime? at, {
    required String owner,
    required DateTime now,
    DatabaseExecutor? executor,
  }) =>
      _guarded(
        key,
        owner,
        {'next_retry_ms': at?.toUtc().millisecondsSinceEpoch},
        now,
        executor,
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
    return transaction(apply);
  }

  Future<void> releaseLease(
    CampaignRunKey key,
    String owner, {
    required DateTime now,
    DatabaseExecutor? executor,
  }) async {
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
