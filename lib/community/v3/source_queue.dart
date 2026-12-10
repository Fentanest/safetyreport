import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../capture/raw_capture_source.dart';
import '../community_store.dart' show newUuidV4;
import 'wire.dart';
import 'persistence.dart';
import 'settlement.dart';
import 'ownership_pending.dart';

/// Queue observation namespace, separate from the stable grant job identity.
/// Authentication session refresh changes neither; connection/epoch changes
/// isolate queue identities without rewriting the old evidence.
String v3NormalQueueScope({
  required String namespace,
  required String owner,
  required String local,
  required Map<String, Object?> context,
}) {
  final keys = ['dataset_key', 'consent_grant_id', 'connection_id'];
  if (namespace.isEmpty ||
      owner.isEmpty ||
      local.isEmpty ||
      keys.any(
        (key) => context[key] is! String || (context[key] as String).isEmpty,
      ) ||
      context['writer_epoch'] is! int ||
      (context['writer_epoch'] as int) < 1) {
    throw ArgumentError('normal_queue_scope_invalid');
  }
  return 'v2:${v3Hash({
    'namespace': namespace,
    'owner': owner,
    'local': local,
    for (final key in [...keys, 'writer_epoch']) key: context[key],
  })}';
}

String v3SourceIdentity({
  required String sourceId,
  required String state,
  Object? rawSha256,
  Object? supplementSha256,
}) => v3Hash({
  'source_report_id': sourceId,
  'state': state,
  'raw_sha256': rawSha256,
  'supplement_sha256': supplementSha256,
});

/// Durable provenance for a queue row that [V3SourceQueue.requeueForReupload]
/// enqueued. The maintenance queue judgement uses this key to explain a pending
/// item left in an earlier writer scope (issue 176). Written in the same
/// transaction as the queue row.
String v3ReuploadSourceKey(String queueScope, String itemId) =>
    'reupload_source:$queueScope:$itemId';

const String v3ReuploadSourcePrefix = 'reupload_source:';

/// Ready snapshot → upload input. Discovery와 전송 시점이 같은 모양을 쓴다.
Map<String, Object?> v3ReadyInput(
  String id,
  Map<String, Object?> snapshot,
  DateTime now,
) {
  final raw = snapshot['raw'] as Map;
  return {
    'event_type': 'completed_observation',
    'source_system': 'safetyreport',
    'source_report_id': id,
    'captured_at': now.toUtc().toIso8601String(),
    ...snapshot,
    'supplement_sha256': v3Hash(snapshot['supplement']),
    'metadata': {
      'collection_purpose': 'stored_backfill',
      'freshly_fetched': false,
      'original_client_version': null,
      'collected_at': raw['fetched_at'],
    },
  };
}

/// 비대상이 확정된 상태: 같은 identity를 다시 넣지 않는다.
const v3FinalSourceStates = {
  'missing',
  'corrupt',
  'unsupported',
  'raw_too_large',
};

class V3SourceItem {
  const V3SourceItem(this.sourceId, this.state, this.input);
  final String sourceId, state;
  final Map<String, Object?>? input;
  String get identity => v3SourceIdentity(
    sourceId: sourceId,
    state: state,
    rawSha256: (input?['raw'] as Map?)?['sha256'],
    supplementSha256: input?['supplement_sha256'],
  );
}

class V3SourcePage {
  const V3SourcePage(this.items, this.after, this.upper, this.complete);
  final List<V3SourceItem> items;
  final String after, upper;
  final bool complete;
}

/// Stored-raw adapter only: never fetches an official list or starts collection.
/// An upper ID bounds this pass; a later pass observes inserts/changes behind it.
/// Campaign immutable manifests are a separate snapshot protocol.
class V3StoredSource {
  V3StoredSource({
    required this.db,
    required this.current,
    Future<RawSnapshotLoad> Function(String)? load,
    DateTime Function()? now,
  }) : load = load ?? ((id) => loadStoredRawSnapshot(id)),
       now = now ?? DateTime.now;
  final DatabaseExecutor db;
  final Future<bool> Function() current;
  final Future<RawSnapshotLoad> Function(String) load;
  final DateTime Function() now;
  Future<void> _fence() async {
    if (!await current()) throw StateError('v3_source_scope_changed');
  }

  Future<V3SourcePage> page({
    String after = '',
    String? upper,
    int limit = 20,
  }) async {
    if (limit < 1 || limit > 20) throw ArgumentError.value(limit, 'limit');
    await _fence();
    upper ??=
        (await db.rawQuery(
              'SELECT MAX(ID COLLATE BINARY) id FROM reports',
            )).single['id']
            as String? ??
        '';
    final ids = await db.rawQuery(
      'SELECT ID FROM reports WHERE ID COLLATE BINARY>? AND ID COLLATE BINARY<=? ORDER BY ID COLLATE BINARY LIMIT ?',
      [after, upper, limit],
    );
    final items = <V3SourceItem>[];
    for (final row in ids) {
      await _fence();
      final id = row['ID'] as String;
      RawSnapshotLoad loaded;
      try {
        loaded = await load(id);
      } catch (_) {
        loaded = const RawSnapshotLoad(RawSnapshotState.unavailable);
      }
      final snapshot = loaded.snapshot;
      if (loaded.state != RawSnapshotState.ready || snapshot == null) {
        items.add(
          V3SourceItem(
            id,
            loaded.state == RawSnapshotState.ready
                ? 'unavailable'
                : loaded.state.name,
            null,
          ),
        );
        continue;
      }
      final raw = snapshot['raw'];
      if (raw is! Map || raw['size'] is! int) {
        items.add(V3SourceItem(id, 'corrupt', null));
        continue;
      }
      if ((raw['size'] as int) > 1024 * 1024) {
        items.add(V3SourceItem(id, 'raw_too_large', null));
        continue;
      }
      items.add(V3SourceItem(id, 'ready', v3ReadyInput(id, snapshot, now())));
    }
    await _fence();
    final next = ids.isEmpty ? after : ids.last['ID'] as String;
    return V3SourcePage(
      items,
      next,
      upper,
      ids.length < limit || next == upper,
    );
  }
}

/// Original settlement correlation checks, without acknowledgement, pruning,
/// schema/cursor work or a caller-supplied success flag. 'ready' is a local
/// structural result only; it grants no native/recovery/HTTP authority.
Future<String> inspectV3QueueSettlementReadOnly({
  required DatabaseExecutor db,
  required SqlV3State state,
  required String queueScope,
  required V3Settlement item,
}) async {
  if (item.scope != queueScope || !item.durable) {
    return 'not_durable';
  }
  final saved = await state.read(
    'settlement:${v3Hash(queueScope)}:${item.itemId}',
  );
  if (saved == null || jsonEncode(saved) != jsonEncode(item.toJson())) {
    return 'not_durable';
  }
  if (item.observation.state == 'ready') {
    final link = await state.read(
      'intent_item:${v3Hash(queueScope)}:${item.itemId}',
    );
    if (link?['event_id'] != item.eventId ||
        link?['identity'] != item.identity) {
      return 'not_durable';
    }
  }
  if (item.kind == 'serverSuperseded' &&
      !await matchesV3ServerSupersededSettlement(state, item)) {
    return 'not_durable';
  }
  final rows = await db.query(
    'v3_source_queue',
    where: 'scope=? AND item_id=?',
    whereArgs: [queueScope, item.itemId],
  );
  if (rows.isEmpty) {
    return 'missing';
  }
  final row = rows.single;
  if (row['identity'] != item.identity ||
      row['source_id'] != item.observation.sourceId ||
      (item.kind == 'serverSuperseded' && row['source_state'] != 'ready')) {
    return 'observation_changed';
  }
  if (row['delivery'] != 'pending') {
    return row['delivery'] == 'delivered' ? 'already_settled' : 'superseded';
  }
  return 'ready';
}

/// Durable capture queue. This is local discovery, never a server ACK/certificate.
/// The caller scopes it to owner/dataset/local identity/binding and holds a lease.
/// Its transaction fence must read context using the supplied executor —
/// reading the same database outside the transaction deadlocks sqflite.
/// Queue rows keep source_id+identity only; the raw snapshot is reloaded at
/// send time (report_detail_raw already holds the zlib bytes), so a stalled
/// upload never duplicates multi-MiB payloads in community.db.
class V3SourceQueue {
  V3SourceQueue(
    this.db,
    this.scope, {
    required this.current,
    this.writeExecutor,
    this.ownershipStateScope,
  });
  final String? ownershipStateScope;
  String get _actionableOwnership => ownershipStateScope == null
      ? ''
      : v3OwnershipQueueFilter('v3_source_queue');
  List<String> get _ownershipArgs => ownershipStateScope == null
      ? const []
      : v3OwnershipQueueArgs(ownershipStateScope!, scope);
  final V3WriteExecutor? writeExecutor;
  Future<T> _atomic<T>(Future<T> Function(Transaction) action) {
    Future<T> apply(Transaction tx) async {
      if (!await current(tx)) throw StateError('v3_source_scope_changed');
      final result = await action(tx);
      if (!await current(tx)) throw StateError('v3_source_scope_changed');
      return result;
    }

    return writeExecutor == null
        ? db.transaction(apply)
        : writeExecutor!<T>(apply);
  }

  final Database db;
  final String scope;
  final Future<bool> Function(DatabaseExecutor) current;
  Future<void> initialize({DatabaseExecutor? executor}) async {
    if (executor == null && writeExecutor != null) {
      return _atomic((tx) => initialize(executor: tx));
    }
    final ex = executor ?? db;
    // Issue 176: provenance for `requeueForReupload` lives in `meta`. A queue
    // DB used alone (tests/tools) may not have the community `meta` table yet.
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS v3_source_cursor(scope TEXT PRIMARY KEY, after_id TEXT NOT NULL, upper_id TEXT NOT NULL, complete INTEGER NOT NULL)',
    );
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS v3_source_queue(position INTEGER PRIMARY KEY AUTOINCREMENT, scope TEXT NOT NULL, item_id TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, identity TEXT NOT NULL, source_state TEXT NOT NULL, input_json TEXT, supersedes_id TEXT, delivery TEXT NOT NULL DEFAULT \'pending\', retry_count INTEGER NOT NULL DEFAULT 0, next_retry_ms INTEGER)',
    );
    for (final column in ['retry_count', 'next_retry_ms', 'priority']) {
      final info = await ex.rawQuery('PRAGMA table_info(v3_source_queue)');
      if (!info.any((c) => c['name'] == column)) {
        await ex.execute(
          'ALTER TABLE v3_source_queue ADD COLUMN $column ${column != 'next_retry_ms' ? 'INTEGER NOT NULL DEFAULT 0' : 'INTEGER'}',
        );
      }
    }
    await ex.execute(
      'CREATE INDEX IF NOT EXISTS v3_source_queue_priority ON v3_source_queue(scope,delivery,priority DESC,position)',
    );
    await ex.execute(
      'CREATE INDEX IF NOT EXISTS v3_source_queue_head ON v3_source_queue(scope,source_id,position DESC)',
    );
    await ex.execute(
      'CREATE INDEX IF NOT EXISTS v3_source_queue_pending ON v3_source_queue(scope,delivery,position)',
    );
  }

  Future<Map<String, Object?>?> cursor([DatabaseExecutor? executor]) async {
    final tx = executor ?? db;
    final rows = await tx.query(
      'v3_source_cursor',
      where: 'scope=?',
      whereArgs: [scope],
    );
    return rows.isEmpty ? null : rows.single;
  }

  /// Stored discovery only. Production normal capture uses `discoverStored:
  /// false` and never calls this (see `app_runtime.dart:1248`). Issue 176: this
  /// path writes no `capture_link`/handoff, so if it becomes a production
  /// enqueue path it must also write provenance in the same transaction.
  Future<int> captureNext(V3StoredSource source, {int limit = 20}) async {
    final before = await cursor(db);
    if (before?['complete'] == 1) return 0;
    final page = await source.page(
      after: before?['after_id'] as String? ?? '',
      upper: before?['upper_id'] as String?,
      limit: limit,
    );
    return _atomic((tx) async {
      if (!await current(tx)) throw StateError('v3_source_scope_changed');
      if (jsonEncode(await cursor(tx)) != jsonEncode(before)) {
        throw StateError('v3_source_cursor_changed');
      }
      var inserted = 0;
      for (final item in page.items) {
        if ((await enqueueIn(tx, item)).inserted) inserted++;
      }
      await tx.insert('v3_source_cursor', {
        'scope': scope,
        'after_id': page.after,
        'upper_id': page.upper,
        'complete': page.complete ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return inserted;
    });
  }

  /// The original common writer owns [tx]. Does not create a writer/transaction.
  /// The bridge commits this row and its capture link in this same transaction.
  Future<({String itemId, bool inserted})> enqueueIn(
    Transaction tx,
    V3SourceItem item, {
    int priority = 0,
    bool retryDelivered = false,
    bool replacePending = false,
  }) async {
    if (!await current(tx)) throw StateError('v3_source_scope_changed');
    final rows = await tx.query(
      'v3_source_queue',
      where: "scope=? AND source_id=? AND delivery IN ('pending','delivered')",
      whereArgs: [scope, item.sourceId],
      orderBy: 'position DESC',
      limit: 1,
    );
    final head = rows.isEmpty ? null : rows.single;
    if (!replacePending &&
        head?['identity'] == item.identity &&
        (head?['delivery'] == 'pending' || !retryDelivered)) {
      if (priority > (head!['priority'] as int)) {
        await tx.update(
          'v3_source_queue',
          {'priority': priority},
          where: 'scope=? AND item_id=?',
          whereArgs: [scope, head['item_id']],
        );
      }
      // Identity promotion must preserve failure/backoff history.
      return (itemId: head['item_id'] as String, inserted: false);
    }
    final itemId = newUuidV4();
    await tx.insert('v3_source_queue', {
      'scope': scope,
      'item_id': itemId,
      'source_id': item.sourceId,
      'identity': item.identity,
      'source_state': item.state,
      'input_json': null,
      'supersedes_id': head?['item_id'],
      'priority': priority,
    });
    await tx.update(
      'v3_source_queue',
      {'delivery': 'superseded'},
      where: "scope=? AND source_id=? AND delivery='pending' AND item_id<>?",
      whereArgs: [scope, item.sourceId, itemId],
    );
    return (itemId: itemId, inserted: true);
  }

  Future<void> beginNextPass() => _atomic((tx) async {
    final before = await cursor(tx);
    if (before != null && before['complete'] != 1) {
      throw StateError('v3_source_pass_incomplete');
    }
    await tx.delete('v3_source_cursor', where: 'scope=?', whereArgs: [scope]);
  });

  /// Freeze the selection before defer/supersede changes the actionable window.
  /// Reserve one historical slot, or the oldest fresh slot if history is empty.
  Future<List<Map<String, Object?>>> selectionWindow(
    int nowMs, {
    int limit = 20,
  }) async {
    Future<List<Map<String, Object?>>> rows(
      String kind,
      String order,
    ) => db.query(
      'v3_source_queue',
      where:
          "scope=? AND delivery='pending' AND $kind AND (next_retry_ms IS NULL OR next_retry_ms<=?)$_actionableOwnership",
      whereArgs: [scope, nowMs, ..._ownershipArgs],
      orderBy: order,
      limit: 100,
    );
    final fresh = await rows('priority>0', 'priority DESC,position');
    final history = await rows('priority=0', 'position');
    if (fresh.isEmpty) return history;
    final first = fresh.take(limit > 1 ? limit - 1 : 1).toList();
    if (history.isNotEmpty && limit > 1) {
      first.add(history.first);
    } else if (fresh.length >= limit && limit > 1) {
      final oldest = (await rows('priority>0', 'position')).first;
      if (!first.any((r) => r['item_id'] == oldest['item_id'])) {
        first.add(oldest);
      }
    }
    final selected = {for (final row in first) row['item_id']};
    return [
      ...first,
      ...fresh.where((r) => !selected.contains(r['item_id'])),
      ...history.where((r) => !selected.contains(r['item_id'])),
    ].take(100).toList();
  }

  Future<int> historicalActionableCount(int nowMs) async =>
      (await db.rawQuery(
            "SELECT COUNT(*) n FROM v3_source_queue WHERE scope=? AND priority=0 AND delivery='pending' AND (next_retry_ms IS NULL OR next_retry_ms<=?)$_actionableOwnership",
            [scope, nowMs, ..._ownershipArgs],
          )).single['n']
          as int;

  Future<List<Map<String, Object?>>> pending({
    int limit = 20,
    int offset = 0,
    int? actionableNowMs,
  }) {
    if (limit < 1 || limit > 20) throw ArgumentError.value(limit, 'limit');
    if (offset < 0) throw ArgumentError.value(offset, 'offset');
    // P2-C·P3-2: backoff 중인 행은 창에서 뺀다. 소진 행도 next_retry_ms가
    // 지나야 다시 보인다(1일 간격 재시도).
    final extra = actionableNowMs == null
        ? ''
        : ' AND (next_retry_ms IS NULL OR next_retry_ms<=?)$_actionableOwnership';
    return db.query(
      'v3_source_queue',
      where: "scope=? AND delivery='pending'$extra",
      whereArgs: [
        scope,
        if (actionableNowMs != null) ...[actionableNowMs, ..._ownershipArgs],
      ],
      orderBy: 'priority DESC,position',
      limit: limit,
      offset: offset,
    );
  }

  Future<int> pendingCount() async {
    final rows = await db.rawQuery(
      "SELECT COUNT(*) n FROM v3_source_queue WHERE scope=? AND delivery='pending'",
      [scope],
    );
    return (rows.single['n'] as int?) ?? 0;
  }

  /// Pending rows that can be worked now: backoff-waiting rows
  /// (`next_retry_ms` in the future) are excluded from pass and cap decisions.
  /// 소진 행은 backoff가 끝나면 다시 포함된다(1일 간격 재시도, P2-C).
  Future<int> pendingActionableCount(int nowMs) async {
    final rows = await db.rawQuery(
      "SELECT COUNT(*) n FROM v3_source_queue WHERE scope=? AND delivery='pending'"
      ' AND (next_retry_ms IS NULL OR next_retry_ms<=?)$_actionableOwnership',
      [scope, nowMs, ..._ownershipArgs],
    );
    return (rows.single['n'] as int?) ?? 0;
  }

  /// Push a transient failure back with a retry time. The row stays pending
  /// (so the next passes retry it) but no longer stalls passes or capture.
  Future<void> defer(
    String itemId, {
    required int retryCount,
    required int nextRetryMs,
  }) => _atomic(
    (tx) => tx.update(
      'v3_source_queue',
      {'retry_count': retryCount, 'next_retry_ms': nextRetryMs},
      where: 'scope=? AND item_id=?',
      whereArgs: [scope, itemId],
    ),
  );

  /// Close a row that kept failing transiently: it stays pending (so future
  /// content changes still rediscover it) but is excluded from pass, cap and
  /// drain decisions. The caller writes a diagnostic row to the v3 lane.
  Future<void> markExhausted(
    String itemId, {
    required int retryCount,
    required int nextRetryMs,
  }) => _atomic(
    (tx) => tx.update(
      'v3_source_queue',
      {
        'source_state': 'unavailable_exhausted',
        'retry_count': retryCount,
        'next_retry_ms': nextRetryMs,
      },
      where: 'scope=? AND item_id=?',
      whereArgs: [scope, itemId],
    ),
  );

  /// Refresh a queued row's identity (and optionally state): used when the
  /// send-time reload recovers (unavailable → ready, no requeue next pass)
  /// or when a missing row is finalized (P3-1: delivered with the missing
  /// identity, so capture rediscovers if the content returns).
  Future<void> setIdentity(String itemId, String identity, [String? state]) =>
      _atomic((tx) async {
        await tx.update(
          'v3_source_queue',
          {'identity': identity, if (state is String) 'source_state': state},
          where: 'scope=? AND item_id=?',
          whereArgs: [scope, itemId],
        );
        final key = v3ReuploadSourceKey(scope, itemId);
        final rows = await tx.query(
          'meta',
          columns: ['value'],
          where: 'key=?',
          whereArgs: [key],
          limit: 1,
        );
        if (rows.isEmpty) return;
        final decoded = jsonDecode(rows.single['value'] as String);
        if (decoded is! Map) return;
        await tx.insert('meta', {
          'key': key,
          'value': jsonEncode({...decoded, 'resolved_identity': identity}),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });

  /// Mark rows delivered (never delete): the head identity stays so an
  /// unchanged source is not requeued in the next pass. Older terminal rows
  /// behind the newest row of the same source are pruned.
  /// Transient states (`unavailable`) are NOT delivered here — the caller
  /// defers them with `defer` so the next passes retry them.
  Future<int> acknowledge(Iterable<String> itemIds) => _atomic((tx) async {
    final ids = itemIds.toList();
    if (ids.isEmpty) return 0;
    var marked = 0;
    for (var i = 0; i < ids.length; i += 100) {
      final chunk = ids.sublist(i, (i + 100).clamp(0, ids.length));
      marked += await tx.update(
        'v3_source_queue',
        {'delivery': 'delivered'},
        where:
            'scope=? AND delivery=\'pending\' AND item_id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: [scope, ...chunk],
      );
    }
    await _pruneTerminal(tx);
    return marked;
  });

  /// Compare the exact identity and durable producer result, inside the same
  /// database transaction as the scope/lease check. Zero-row outcomes are explicit.
  Future<Map<String, String>> acknowledgeSettlements(
    Iterable<V3Settlement> settlements, {
    required SqlV3State state,
    SqlV3State Function(Transaction)? stateIn,
  }) => _atomic((tx) async {
    if (!await current(tx)) throw StateError('v3_source_scope_changed');
    final durable = stateIn?.call(tx) ?? state.inExecutor(tx);
    final outcomes = <String, String>{};
    for (final item in settlements) {
      final inspection = await inspectV3QueueSettlementReadOnly(
        db: tx,
        state: durable,
        queueScope: scope,
        item: item,
      );
      if (inspection != 'ready') {
        outcomes[item.itemId] = inspection;
        continue;
      }
      final changed = await tx.update(
        'v3_source_queue',
        {'delivery': 'delivered'},
        where: "scope=? AND item_id=? AND identity=? AND delivery='pending'",
        whereArgs: [scope, item.itemId, item.identity],
      );
      outcomes[item.itemId] = changed == 1
          ? 'acknowledged'
          : 'observation_changed';
    }
    await _pruneTerminal(tx);
    return outcomes;
  });

  /// M1d consumes the durable handoff explicitly, even after queue pruning.
  /// The old event remains quarantined. A new item is reloaded before sending.
  /// Issue 176: no lib caller today; this path writes no `capture_link`. If it
  /// is called, it must also write provenance in the same transaction.
  Future<int> reawakenRepair(SqlV3State state, String eventId) => _atomic((
    tx,
  ) async {
    if (!await current(tx)) throw StateError('v3_source_scope_changed');
    final durable = state.inExecutor(tx);
    if (await durable.read('repair:$eventId') == null) return 0;
    var inserted = 0;
    for (final handoff in (await durable.entries('handoff:$eventId:')).values) {
      if (handoff['scope'] != scope) continue;
      final key = 'repair_handoff:$eventId:${handoff['item_id']}';
      if (await durable.read(key) != null) continue;
      final id = newUuidV4();
      await tx.insert('v3_source_queue', {
        'scope': scope,
        'item_id': id,
        'source_id': handoff['source_id'],
        'identity': handoff['identity'],
        'source_state': handoff['state'],
        'supersedes_id': handoff['item_id'],
      });
      await durable.write(key, {'item_id': id});
      inserted++;
    }
    return inserted;
  });

  /// Queue an owed re-read of [sourceId] through the NORMAL source path: the
  /// row is `unavailable`, so the drain reloads the stored raw snapshot and
  /// settles its identity before sending. [also] runs in the same transaction
  /// (idempotency bookkeeping). Returns false when a live pending row of this
  /// source already exists (it will be re-read anyway; nothing duplicated).
  ///
  /// Issue 176: a queue row that is left behind after the writer changes must
  /// be explainable. The durable `reupload_source:` provenance is written in
  /// this same transaction. If this path expands, keep that invariant.
  Future<bool> requeueForReupload(
    String sourceId,
    String marker,
    Future<void> Function(DatabaseExecutor tx) also, {
    required Map<String, Object?> attribution,
  }) => _atomic((tx) async {
    if (!await current(tx)) throw StateError('v3_source_scope_changed');
    final head = await tx.query(
      'v3_source_queue',
      where: "scope=? AND source_id=? AND delivery='pending'",
      whereArgs: [scope, sourceId],
      limit: 1,
    );
    await also(tx);
    if (head.isNotEmpty) return false;
    final last = await tx.query(
      'v3_source_queue',
      where: "scope=? AND source_id=? AND delivery IN ('pending','delivered')",
      whereArgs: [scope, sourceId],
      orderBy: 'position DESC',
      limit: 1,
    );
    final itemId = newUuidV4();
    await tx.insert('v3_source_queue', {
      'scope': scope,
      'item_id': itemId,
      'source_id': sourceId,
      'identity': marker,
      'source_state': 'unavailable',
      'supersedes_id': last.isEmpty ? null : last.single['item_id'],
    });
    await tx.insert('meta', {
      'key': v3ReuploadSourceKey(scope, itemId),
      'value': jsonEncode({
        'source_id': sourceId,
        'initial_identity': marker,
        'resolved_identity': null,
        ...attribution,
      }),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return true;
  });

  /// Mark stale observations superseded (terminal like delivered): the next
  /// pass rediscovers the current state instead of retrying bytes that no
  /// longer match. Used when the send-time reload or identity differs.
  Future<int> markSuperseded(Iterable<String> itemIds) => _atomic((tx) async {
    final ids = itemIds.toList();
    if (ids.isEmpty) return 0;
    var marked = 0;
    for (var i = 0; i < ids.length; i += 100) {
      final chunk = ids.sublist(i, (i + 100).clamp(0, ids.length));
      marked += await tx.update(
        'v3_source_queue',
        {'delivery': 'superseded'},
        where:
            'scope=? AND delivery=\'pending\' AND item_id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: [scope, ...chunk],
      );
    }
    await _pruneTerminal(tx);
    return marked;
  });

  Future<void> _pruneTerminal([DatabaseExecutor? executor]) =>
      (executor ?? db).execute(
        '''
      DELETE FROM v3_source_queue
      WHERE scope = ? AND delivery IN ('delivered','superseded') AND position < (
        SELECT MAX(p2.position) FROM v3_source_queue p2
        WHERE p2.scope = ? AND p2.source_id = v3_source_queue.source_id
      )''',
        [scope, scope],
      );
}

/// Drain result for the reload-at-send protocol (queue rows carry no payload).
class V3OutboxDrain {
  const V3OutboxDrain({
    required this.inputs,
    required this.deliveredIds,
    this.exhausted = const [],
    this.observations = const [],
  });
  final List<V3QueueObservation> observations;
  final List<Map<String, Object?>> inputs;

  /// Verified ready rows plus observations whose non-delivery is final.
  /// The caller marks them delivered only after a successful upload.
  final List<String> deliveredIds;

  /// Rows closed as `unavailable_exhausted` during this drain. The caller
  /// writes a diagnostic row per source to the v3 lane.
  final List<ExhaustedRow> exhausted;
}

class ExhaustedRow {
  const ExhaustedRow({
    required this.itemId,
    required this.sourceId,
    required this.retries,
  });
  final String itemId;
  final String sourceId;
  final int retries;
}

/// Retries before a transient row is closed as `unavailable_exhausted`.
const v3MaxDeferRetries = 10;

/// Backoff for transient send-time failures: 15m, 30m, 1h, 2h, then 2h.
Duration v3DeferDelay(int retryCount) {
  final shift = retryCount.clamp(0, 3);
  return Duration(minutes: 15 * (1 << shift));
}
