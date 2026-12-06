import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart';
import '../capture/raw_capture_source.dart';
import 'client.dart';
import 'metadata.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'wire.dart';

/// Original legacy JSON/format decoder, without migration, discard or writes.
Map<String, Object?> decodeLegacyMetadata(Object? value) =>
    (jsonDecode(value as String) as Map).cast<String, Object?>();

Map<String, Object?> readLegacyOwnedMetadata(Object? value) {
  final decoded = decodeLegacyMetadata(value);
  if (decoded['format_version'] != 1) {
    throw const V3Failure('legacy_format_unavailable', retryable: true);
  }
  return decoded;
}

/// Original H metadata predicate shared by reservation selection and readonly
/// history inspection. A known stage is not a grant or an adoption operation.
Map<String, Object?> readLegacyHandoffMetadata(
  Object? raw, {
  required String expectedStorageScope,
  required Iterable<String> itemIds,
}) {
  final value = readLegacyOwnedMetadata(raw);
  if (value['storage_scope'] != expectedStorageScope ||
      !itemIds.contains(value['item_id']) ||
      !['reserved', 'event_bound', 'sealed_history'].contains(value['stage'])) {
    throw const V3Failure('legacy_format_unavailable', retryable: true);
  }
  return value;
}

/// Original bindSelected H/observation/event correlation. Readonly history
/// uses the original H reference, not a current queue alias or a new grant.
bool legacyHandoffObservationMatches({
  required Map? observation,
  required Map event,
  required Map proof,
}) =>
    !(observation == null ||
        observation['journal_event_id'] != proof['journal_event_id'] ||
        observation['journal_revision'] != proof['journal_revision'] ||
        event['source_report_id'] != proof['source_report_id'] ||
        (event['raw'] as Map?)?['sha256'] != proof['raw_sha256'] ||
        event['supplement_sha256'] != proof['supplement_sha256'] ||
        observation['binding'] is! Map ||
        ![
          'connection_id',
          'consent_grant_id',
          'writer_epoch',
        ].every((k) => (observation['binding'] as Map)[k] == proof[k]));

/// Original full/compact raw content check. No owner inference, queue/adoption,
/// signed request manufacture, or mutation of the original journal is made.
Map<String, Object?>? readLegacyContentEvidence(Map row) {
  try {
    final raw = decodeLegacyMetadata(row['raw_event_json']);
    if (raw['client_observation'] != null ||
        raw['client_observation_sha256'] != null) {
      return null; // no v3 representation proof for legacy-only semantics
    }
    final r = raw['raw'];
    if (r is! Map ||
        r['sha256'] is! String ||
        raw['supplement_sha256'] is! String) {
      return null;
    }
    if (raw['compact'] != true) {
      if (r['body'] is! String || raw['supplement'] is! Map) return null;
      final bytes = utf8.encode(r['body'] as String);
      if (bytes.length != r['size'] ||
          sha256.convert(bytes).toString() != r['sha256'] ||
          v3Hash(raw['supplement']) != raw['supplement_sha256']) {
        return null;
      }
    }
    return {
      'raw_sha256': r['sha256'],
      'supplement_sha256': raw['supplement_sha256'],
    };
  } catch (_) {
    return null;
  }
}

/// Original historical owner/grant/journal/content identity, never an inference
/// from current login. These pure results alone grant no recovery or upload.
String legacyOriginalOriginKey(Map proof) => v3Hash({
  for (final k in [
    'owner',
    'dataset_key',
    'local_dataset_id',
    'contributor_fingerprint',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'journal_event_id',
    'journal_revision',
    'source_report_id',
    'raw_sha256',
    'supplement_sha256',
  ])
    k: proof[k],
});

bool legacyOriginalProofMatches({
  required String owner,
  required Map row,
  required Map proof,
  required Map content,
}) =>
    proof['owner'] == owner &&
    proof['dataset_key'] == row['dataset_key'] &&
    proof['local_dataset_id'] == row['local_dataset_id'] &&
    proof['contributor_fingerprint'] == row['contributor_fingerprint'] &&
    proof['journal_event_id'] == row['event_id'] &&
    proof['journal_revision'] == row['source_revision'] &&
    proof['source_report_id'] == row['source_report_id'] &&
    proof['witness_ref'] is String &&
    (proof['witness_ref'] as String).isNotEmpty &&
    [
      'connection_id',
      'consent_grant_id',
      'writer_epoch',
    ].every((k) => row[k] != null && proof[k] == row[k]) &&
    content.keys.every((k) => proof[k] == content[k]);

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest event) {
    value = event;
  }

  @override
  void close() {}
}

/// M3: evidence supplied by a historical-owner verifier, never by current login.
/// The verifier runs on the supplied executor and must preserve the original
/// journal/owner/binding association. Missing verification is a normal seal.
typedef LegacyOriginVerifier =
    Future<Map<String, Object?>?> Function(
      DatabaseExecutor tx,
      Map<String, Object?> journal,
    );

class LegacyScope {
  LegacyScope({
    required this.owner,
    required this.dataset,
    required this.local,
    required this.fingerprint,
    required this.binding,
  }) {
    if (binding.length != 3 ||
        ![
          'connection_id',
          'consent_grant_id',
          'writer_epoch',
        ].every((k) => binding[k] != null)) {
      throw ArgumentError('complete original binding required');
    }
  }
  final String owner, dataset, local, fingerprint;
  final Map<String, Object?> binding;
  String get stateScope =>
      v3StateScope(owner: owner, dataset: dataset, local: local);
  String get queueScope => '$owner/$dataset/$local';
}

/// Original target/crosswalk/ACK validation using the SAME existing read view.
/// No initialize, migration, queue adoption, checkpoint, SQL write, or HTTP.
/// Null means original correlation is not proven; never fabricate a new target.
Future<Map<String, Object?>?> inspectLegacyOriginalTargetReadOnly({
  required DatabaseExecutor tx,
  required LegacyScope scope,
  required SqlV3State state,
  required Map row,
  required Map content,
  required String id,
  Map? proof,
}) async {
  if (!identical(state.executor, tx) ||
      state.scope !=
          v3StateScope(
            owner: scope.owner,
            dataset: row['dataset_key'],
            local: '${row['local_dataset_id']}',
          )) {
    throw ArgumentError('legacy_original_read_scope_mismatch');
  }

  final observation = await state.read('observation:$id');
  if (observation == null ||
      observation['journal_event_id'] != row['event_id'] ||
      observation['journal_revision'] != row['source_revision'] ||
      observation['source_report_id'] != row['source_report_id'] ||
      !content.keys.every((k) => observation[k] == content[k]) ||
      observation['binding'] is! Map ||
      !scope.binding.keys.every(
        (k) => (observation['binding'] as Map)[k] == row[k],
      )) {
    return null;
  }
  final tracking = await state.read('tracking:$id');
  final body = await state.read('batch:$id') ?? await state.read('qbatch:$id');
  final origin =
      body ??
      tracking ??
      (proof == null
          ? null
          : {
              'account_id': proof['owner'],
              'dataset_key': proof['dataset_key'],
              'binding': {
                for (final k in [
                  'connection_id',
                  'consent_grant_id',
                  'writer_epoch',
                ])
                  k: proof[k],
              },
            });
  if (origin == null ||
      origin['account_id'] != scope.owner ||
      origin['dataset_key'] != row['dataset_key']) {
    return null;
  }
  final binding = origin['binding'] is Map ? origin['binding'] as Map : origin;
  if (!scope.binding.keys.every((k) => binding[k] == row[k])) return null;
  Map? event;
  if (body != null &&
      body['events'] is List &&
      (body['events'] as List).length == 1) {
    event = (body['events'] as List).single as Map;
  }
  event ??= tracking?['event'] as Map?;
  if (event == null && proof != null) {
    final head = await state.read('head:${row['source_report_id']}');
    if ((head?['event'] as Map?)?['event_id'] == id) {
      event = head!['event'] as Map;
    }
  }
  if (event == null ||
      event['event_id'] != id ||
      event['source_report_id'] != row['source_report_id'] ||
      (event['raw'] as Map?)?['sha256'] != content['raw_sha256'] ||
      event['supplement_sha256'] != content['supplement_sha256'] ||
      event['source_revision'] != observation['source_revision']) {
    return null;
  }
  if (event['raw'] is Map && (event['raw'] as Map)['body'] != null) {
    final raw = event['raw'] as Map;
    if (raw['body'] is! String) return null;
    final bytes = utf8.encode(raw['body'] as String);
    if (bytes.length != raw['size'] ||
        sha256.convert(bytes).toString() != raw['sha256']) {
      return null;
    }
  }
  final queueScope =
      '${scope.owner}/${row['dataset_key']}/${row['local_dataset_id']}';
  final identity = v3SourceIdentity(
    sourceId: '${row['source_report_id']}',
    state: 'ready',
    rawSha256: content['raw_sha256'],
    supplementSha256: content['supplement_sha256'],
  );
  final items = await tx.query(
    'v3_source_queue',
    where: 'scope=? AND source_id=? AND identity=?',
    whereArgs: [queueScope, row['source_report_id'], identity],
  );
  String? item;
  for (final q in items) {
    final link = await state.read(
      'intent_item:${v3Hash(queueScope)}:${q['item_id']}',
    );
    if (link?['event_id'] == id &&
        link?['identity'] == identity &&
        link?['scope'] == queueScope &&
        link?['item_id'] == q['item_id'] &&
        link?['source_id'] == row['source_report_id'] &&
        link?['state'] == 'ready') {
      item = q['item_id'] as String;
      break;
    }
  }
  if (item == null) {
    final prefix = 'handoff:$id:';
    final rows = await tx.rawQuery(
      "SELECT value FROM v3_client_state WHERE scope=? AND substr(key,1,?)=? AND CASE WHEN json_valid(value) THEN json_extract(value,'\$.scope') END=? AND CASE WHEN json_valid(value) THEN json_extract(value,'\$.identity') END=? ORDER BY key LIMIT 20",
      [state.scope, prefix.length, prefix, queueScope, identity],
    );
    for (final row in rows) {
      final retained = decodeLegacyMetadata(row['value']);
      final candidate = retained['item_id'];
      if (candidate is! String ||
          retained['source_id'] != event['source_report_id'] ||
          retained['event_id'] != id ||
          retained['state'] != 'ready') {
        continue;
      }
      final link = await state.read(
        'intent_item:${v3Hash(queueScope)}:$candidate',
      );
      if (link?['event_id'] == id &&
          link?['identity'] == identity &&
          link?['item_id'] == candidate &&
          link?['scope'] == queueScope &&
          link?['source_id'] == event['source_report_id']) {
        item = candidate;
        break;
      }
    }
  }
  if (item == null) return null; // missing history is never a new queue

  final inactive = await v3IsInactive(state, id);
  final guard = await state.read(
    quarantineGuardKey(
      sourceReportId: '${row['source_report_id']}',
      rawSha256: content['raw_sha256'],
      supplementSha256: content['supplement_sha256'],
      connectionId: row['connection_id'],
      consentGrantId: row['consent_grant_id'],
      writerEpoch: row['writer_epoch'],
    ),
  );
  final ack = await state.read('ack:$id') ?? await state.read('qack:$id');
  bool stored = false, unknown = false;
  if (ack != null) {
    try {
      final request =
          body ??
          {
            'request_id': tracking?['request_id'],
            'events': [event],
          };
      final digest = body != null
          ? v3HashForRequest(body)
          : tracking?['request_digest'];
      if (digest is! String) return null;
      validateV3Ack(ack, request, digest);
      if (tracking != null &&
          (tracking['request_digest'] != ack['request_digest'] ||
              tracking['request_id'] != ack['request_id'])) {
        return null;
      }
      final result = (ack['results'] as List).single as Map;
      stored =
          result['durable'] == true &&
          result['attested'] == true &&
          [
            'stored',
            'duplicate',
            'attestation_promoted',
          ].contains(result['status']);
    } on FormatException catch (e) {
      if (e.message == 'ack_unknown') {
        unknown = true;
      } else {
        return null;
      }
    }
  }
  return {
    'event_id': id,
    'item_id': item,
    'identity': identity,
    'queue_scope': queueScope,
    'storage_scope': state.scope,
    'inactive': inactive || guard != null,
    'stored': stored,
    'unknown': unknown,
    'verification_wait': ack != null && !stored && !unknown,
  };
}

class LegacySummary {
  const LegacySummary({
    this.sealed = 0,
    this.waiting = 0,
    this.transferred = 0,
    this.closedStored = 0,
    this.closedUnsent = 0,
    this.unknown = 0,
  });
  final int sealed, waiting, transferred, closedStored, closedUnsent, unknown;
  List<String> get lines => [
    if (sealed > 0)
      '이전 버전에서 보낸 기록 $sealed건은 그대로 두었어요. 신고는 휴대폰에 저장된 내용으로 다시 확인해서 올려요.',
    if (waiting > 0) '이전 버전에서 보낸 기록 $waiting건은 서버 확인을 기다리고 있어요.',
    if (transferred > 0) '이전 버전에서 보낸 기록 $transferred건을 새 방식으로 이어서 올리고 있어요.',
    if (closedStored > 0) '이전 버전에서 보낸 기록 $closedStored건은 서버에 저장된 것을 확인했어요.',
    if (closedUnsent > 0) '이전 버전에서 보낸 기록 $closedUnsent건은 더 올리지 않기로 했어요.',
    if (unknown > 0)
      '이전 버전에서 보낸 기록 $unknown건은 어느 계정의 것인지 확인하지 못해 그대로 두었어요. 신고는 휴대폰에 저장된 내용으로 다시 확인해서 올려요.',
  ];
}

class _MetadataOverflow implements Exception {}

class _Stale implements Exception {}

/// Same community.db, no HTTP, no legacy writes, no automatic GC.
/// [current] is an executor-aware local/auth/lease fence. In particular, callers
/// may not substitute a pre-transaction secure-storage read for the auth fence.
/// Until an auth-transition authority is available, production leaves this
/// consumer waiting. Tests use real SQLite and an explicit synthetic authority.
class LegacyOutbox {
  LegacyOutbox({
    required this.db,
    required this.scope,
    required this.current,
    required this.sqlState,
    this.writeExecutor,
    this.verifyOrigin,
    this.load,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final Database db;
  final SqlV3State Function(Transaction tx, String scope) sqlState;
  final V3WriteExecutor? writeExecutor;
  final LegacyScope scope;
  final Future<bool> Function(DatabaseExecutor) current;
  final LegacyOriginVerifier? verifyOrigin;
  final Future<RawSnapshotLoad> Function(String)? load;
  final DateTime Function() now;
  static const _columns = [
    'event_id',
    'project_namespace',
    'local_dataset_id',
    'dataset_key',
    'source_report_id',
    'source_revision',
    'event_type',
    'contributor_fingerprint',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'payload_sha256',
    'raw_event_json',
    'blocked_reason',
    'eligible',
    'personal_save_state',
  ];

  /// D124: the DDL + state initialization is idempotent and was re-run (a write transaction) on EVERY call, twice
  /// per upload run. Once per process and database connection is enough: the tables only ever appear.
  static final Expando<Set<String>> _initialized = Expando<Set<String>>();

  /// For tests: how many times the initialization transaction really ran.
  static int initializeRuns = 0;

  /// D124: read-only pre-check — is a scan worth opening a driver, unit and write for? False when there are no
  /// outbox rows, or the scan of this scope is complete, no row is newer than it, and no deferred row / waiting
  /// disposition is due. [force] (a run that stored something, a manual run) asks for a re-evaluation anyway.
  /// Any doubt (missing table, unreadable row) answers true: the scan itself stays the source of truth.
  static Future<bool> scanNeeded(
    DatabaseExecutor db,
    LegacyScope scope, {
    bool force = false,
    DateTime? now,
  }) async {
    try {
      final tables = {
        for (final r in await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('outbox','legacy_outbox_scan','legacy_outbox_disposition','legacy_outbox_deferred_scan')",
        ))
          r['name'],
      };
      if (!tables.contains('outbox')) return false;
      final maxRow = (await db.rawQuery(
        'SELECT COALESCE(MAX(rowid),0) n FROM outbox',
      )).single['n'] as int;
      if (maxRow == 0) return false;
      if (!tables.contains('legacy_outbox_scan')) return true;
      final scan = await db.query(
        'legacy_outbox_scan',
        where: 'scope=?',
        whereArgs: [scope.stateScope],
      );
      if (scan.isEmpty || scan.single['complete'] != 1) return true;
      if (maxRow > (scan.single['upper_id'] as int)) return true;
      final nowMs = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
      if (tables.contains('legacy_outbox_deferred_scan') &&
          (await db.rawQuery(
            'SELECT 1 FROM legacy_outbox_deferred_scan WHERE scope=? AND next_retry_ms<=? LIMIT 1',
            [scope.stateScope, nowMs],
          )).isNotEmpty) {
        return true;
      }
      if (tables.contains('legacy_outbox_disposition') &&
          (await db.rawQuery(
            // Same condition as the core `scan()` retry step: waiting AND transferred are both non-terminal
            // (a transferred row's retry re-verifies it), so a due retry of either needs the scan.
            "SELECT 1 FROM legacy_outbox_disposition WHERE scan_scope=? AND decision IN ('waiting','transferred') AND retry_ms IS NOT NULL AND retry_ms<=? LIMIT 1",
            [scope.stateScope, nowMs],
          )).isNotEmpty) {
        return true;
      }
      return force;
    } catch (_) {
      return true;
    }
  }

  static const _schemaObjects = [
    'legacy_outbox_disposition',
    'legacy_outbox_handoff',
    'legacy_outbox_history',
    'legacy_outbox_resolution',
    'legacy_outbox_scan',
    'legacy_outbox_deferred_scan',
    'legacy_outbox_handoff_items',
  ];

  static Future<bool> _schemaPresent(DatabaseExecutor db) async {
    try {
      final rows = await db.rawQuery(
        "SELECT COUNT(*) n FROM sqlite_master WHERE type='table' AND name IN (${_schemaObjects.map((_) => '?').join(',')})",
        _schemaObjects,
      );
      return rows.single['n'] == _schemaObjects.length;
    } catch (_) {
      return false;
    }
  }

  Future<void> initialize() async {
    final done = _initialized[db] ??= <String>{};
    // Cheap read-only guard: skip only while every table/index the initialization makes is still there (a schema
    // change from outside, e.g. a restore or a migration test, re-runs it).
    if (done.contains(scope.stateScope) && await _schemaPresent(db)) return;
    initializeRuns++;
    await _atomic((tx) async {
      await sqlState(tx, scope.stateScope).initialize();
      await V3SourceQueue(
        db,
        scope.queueScope,
        current: current,
      ).initialize(executor: tx);
      for (final sql in [
        'CREATE TABLE IF NOT EXISTS legacy_outbox_disposition(id TEXT PRIMARY KEY, physical_id INTEGER NOT NULL, fingerprint TEXT NOT NULL, scan_scope TEXT NOT NULL, audience TEXT, origin TEXT, decision TEXT NOT NULL, version INTEGER NOT NULL, retry_ms INTEGER, value TEXT NOT NULL)',
        'CREATE INDEX IF NOT EXISTS legacy_disposition_due ON legacy_outbox_disposition(scan_scope,retry_ms)',
        'CREATE INDEX IF NOT EXISTS legacy_disposition_audience ON legacy_outbox_disposition(audience,decision)',
        'CREATE TABLE IF NOT EXISTS legacy_outbox_handoff(origin TEXT PRIMARY KEY, value TEXT NOT NULL)',
        'CREATE TABLE IF NOT EXISTS legacy_outbox_history(id TEXT NOT NULL,version INTEGER NOT NULL,value TEXT NOT NULL,PRIMARY KEY(id,version))',
        'CREATE TABLE IF NOT EXISTS legacy_outbox_resolution(origin TEXT NOT NULL,seq INTEGER NOT NULL,id TEXT NOT NULL UNIQUE,digest TEXT NOT NULL,PRIMARY KEY(origin,seq))',
        'CREATE TABLE IF NOT EXISTS legacy_outbox_scan(scope TEXT PRIMARY KEY,cursor INTEGER NOT NULL,upper_id INTEGER NOT NULL,version INTEGER NOT NULL,complete INTEGER NOT NULL,sweep TEXT NOT NULL)',
        'CREATE TABLE IF NOT EXISTS legacy_outbox_deferred_scan(scope TEXT NOT NULL,physical_id INTEGER NOT NULL,fingerprint TEXT NOT NULL,reason INTEGER NOT NULL,next_retry_ms INTEGER NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,physical_id,fingerprint))',
      ]) {
        await tx.execute(sql);
      }
      await _ensureHandoffIndex(tx);
      if ((await tx.query(
        'meta',
        where: 'key=?',
        whereArgs: ['legacy_db_instance'],
      )).isEmpty) {
        await tx.insert('meta', {
          'key': 'legacy_db_instance',
          'value': newUuidV4(),
        });
      }
    });
    done.add(scope.stateScope);
  }

  Future<T> _atomic<T>(Future<T> Function(Transaction) body) async {
    try {
      Future<T> apply(Transaction tx) async {
        if (!await current(tx)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        final result = await body(tx);
        if (!await current(tx)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        return result;
      }

      return writeExecutor == null
          ? await db.transaction(apply, exclusive: true)
          : await writeExecutor!<T>(apply);
    } on _MetadataOverflow {
      rethrow;
    } on _Stale {
      throw const V3Failure('context_mismatch', retryable: false);
    } on V3Failure {
      rethrow;
    } catch (_) {
      throw const V3StorageWait();
    }
  }

  String _metadata(Map<String, Object?> value, {int max = v3MetadataMaxBytes}) {
    final json = jsonEncode({'format_version': 1, ...value});
    if (utf8.encode(json).length > max) throw _MetadataOverflow();
    return json;
  }

  Map<String, Object?> _decode(Object? v) => decodeLegacyMetadata(v);
  Map<String, Object?> _owned(Object? value) => readLegacyOwnedMetadata(value);

  Future<Map<String, Object?>?> _one(
    DatabaseExecutor ex,
    String table,
    String column,
    Object? id,
  ) async {
    final rows = await ex.query(table, where: '$column=?', whereArgs: [id]);
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> handoff(
    DatabaseExecutor ex,
    String origin,
  ) async {
    final row = await _one(ex, 'legacy_outbox_handoff', 'origin', origin);
    return row == null ? null : _owned(row['value']);
  }

  Future<Map<String, Object?>?> disposition(int physicalId) async {
    final rows = await db.query(
      'legacy_outbox_disposition',
      where: 'physical_id=?',
      whereArgs: [physicalId],
    );
    return rows.isEmpty ? null : _owned(rows.single['value']);
  }

  /// Hash exact original column bytes in chunks; rowid is only a locator.
  Future<String> _fingerprint(DatabaseExecutor ex, int physicalId) async {
    final fields = <String>[];
    for (final col in _columns.where(
      (k) => !['blocked_reason', 'eligible', 'personal_save_state'].contains(k),
    )) {
      final c = col == 'event_id' ? 'o.event_id' : 'j.$col';
      fields.add("typeof($c) AS ${col}_type");
      fields.add('length(CAST($c AS BLOB)) AS ${col}_length');
      fields.add(
        'CASE WHEN length(CAST($c AS BLOB))<=65536 THEN CAST($c AS BLOB) END AS ${col}_bytes',
      );
    }
    final rows = await ex.rawQuery(
      'SELECT j.rowid jid,${fields.join(',')} FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id WHERE o.rowid=?',
      [physicalId],
    );
    if (rows.isEmpty) throw _Stale();
    final row = rows.single;
    final digest = _DigestSink();
    final sink = sha256.startChunkedConversion(digest);
    for (final col in _columns.where(
      (k) => !['blocked_reason', 'eligible', 'personal_save_state'].contains(k),
    )) {
      final n = row['${col}_length'] as int?;
      sink.add(
        utf8.encode(
          jsonEncode([
            col,
            {'type': row['${col}_type'], 'n': n},
          ]),
        ),
      );
      if (n == null) continue;
      if (n <= 65536) {
        sink.add((row['${col}_bytes'] as List).cast<int>());
      } else {
        final table = col == 'event_id' ? 'outbox' : 'source_journal';
        final rid = col == 'event_id' ? physicalId : row['jid'];
        for (var at = 1; at <= n; at += 65536) {
          final part = await ex.rawQuery(
            'SELECT substr(CAST($col AS BLOB),?,65536) bytes FROM $table WHERE rowid=?',
            [at, rid],
          );
          sink.add((part.single['bytes'] as List).cast<int>());
        }
      }
    }
    sink.close();
    return digest.value!.toString();
  }

  Future<Map<String, Object?>?> _row(
    DatabaseExecutor ex,
    int physicalId,
  ) async {
    final fields = _columns
        .map(
          (k) =>
              "CASE WHEN length(CAST(j.$k AS BLOB))<=3145728 THEN j.$k END AS $k",
        )
        .join(',');
    final rows = await ex.rawQuery(
      'SELECT o.rowid physical_id,o.state outbox_state,o.last_error_code,o.attempt_count,o.lease_until,o.last_request_id,$fields FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id WHERE o.rowid=?',
      [physicalId],
    );
    if (rows.isEmpty) return null;
    final oversized = await ex.rawQuery(
      'SELECT 1 FROM source_journal j JOIN outbox o ON j.event_id=o.event_id WHERE o.rowid=? AND (${_columns.where((k) => k != 'raw_event_json').map((k) => 'length(CAST(j.$k AS BLOB))>16384').join(' OR ')})',
      [physicalId],
    );
    if (oversized.isNotEmpty) throw _MetadataOverflow();
    return rows.single;
  }

  /// 이관을 보류하는 행(target 이 이미 있는 행의 policy_wait 판정에만 쓴다).
  /// 2.6.4 의 schema_invalid dead_letter 는 보류하지 않는다. 다만 실제 2.5.0~2.6.4 raw 행은 모두
  /// client_observation 을 가져 [_content] 가 null → 이 함수에 닿기 전에 sealed/raw_evidence_missing 으로 봉인된다
  /// (D117). 그 신고의 회복은 이관기가 아니라 v3 저장 원문 탐색(V3StoredSource → V3SourceQueue.captureNext)이
  /// 개인 DB 의 원 raw 로 새 event 를 만들어 올리는 경로가 맡는다. 이 예외가 닿는 것은 client_observation 이
  /// 없는 합성 행뿐이다. 다른 사유의 dead_letter·blocked 와 blocked_reason 이 있는 행은 그대로 보류한다.
  bool _parked(Map row) {
    if (row['blocked_reason'] != null) return true;
    final state = row['outbox_state'];
    if (state == 'blocked') return true;
    return state == 'dead_letter' && row['last_error_code'] != 'schema_invalid';
  }

  Future<bool> _eligible(DatabaseExecutor tx, Map row) async {
    if (row['dataset_key'] == null ||
        (row['contributor_fingerprint'] != null &&
            row['contributor_fingerprint'] != scope.fingerprint)) {
      return false;
    }
    final marks = await tx.rawQuery(
      "SELECT key,value FROM meta WHERE substr(key,1,14)='v3_activation:'",
    );
    for (final mark in marks) {
      final key = mark['key'] as String;
      final slash = key.indexOf('/', 'v3_activation:'.length);
      if (slash < 0 || key.substring(slash + 1) != row['dataset_key']) continue;
      Object? fp;
      try {
        fp = _decode(mark['value'])['contributor_fingerprint'];
      } catch (_) {
        /* old dataset-wide seal */
      }
      if (fp == null || fp == row['contributor_fingerprint']) return true;
    }
    return false;
  }

  Map<String, Object?> _descriptor(Map row) => {
    for (final k in _columns.where((k) => k != 'raw_event_json')) k: row[k],
  };
  Map<String, Object?>? _content(Map row) => readLegacyContentEvidence(row);

  String _originKey(Map proof) => legacyOriginalOriginKey(proof);
  bool _proofMatches(Map row, Map proof, Map content) =>
      legacyOriginalProofMatches(
        owner: scope.owner,
        row: row,
        proof: proof,
        content: content,
      );

  /// Default historical-owner verifier: original journal crosswalk plus preserved
  /// v3 body/tracking account, not activation/current-session inference.
  Future<Map<String, Object?>?> existingOrigin(
    DatabaseExecutor tx,
    Map<String, Object?> row,
  ) async {
    final content = _content(row);
    if (content == null) return null;
    final ids = await _candidateIds(tx, row);
    Map<String, Object?>? proof;
    for (final id in ids) {
      final target = await _target(tx, row, content, id);
      if (target == null) continue;
      final next = {
        ..._descriptor(row),
        ...content,
        'owner': scope.owner,
        'journal_event_id': row['event_id'],
        'journal_revision': row['source_revision'],
        'witness_ref': 'observation:$id',
      };
      if (proof != null && _originKey(proof) != _originKey(next)) {
        return null;
      }
      proof = next;
    }
    return proof;
  }

  Future<List<String>> _candidateIds(DatabaseExecutor tx, Map row) async {
    final stateScope = v3StateScope(
      owner: scope.owner,
      dataset: row['dataset_key'],
      local: '${row['local_dataset_id']}',
    );
    final rows = await tx.rawQuery(
      "SELECT key FROM v3_client_state WHERE scope=? AND substr(key,1,12)='observation:' AND CASE WHEN json_valid(value) THEN json_extract(value,'\$.journal_event_id') END=? ORDER BY key LIMIT 3",
      [stateScope, row['event_id']],
    );
    return rows.map((r) => (r['key'] as String).substring(12)).toList();
  }

  Future<Map<String, Object?>?> _target(
    DatabaseExecutor tx,
    Map row,
    Map content,
    String id, {
    Map? proof,
  }) async {
    try {
      return await _decodeTarget(tx, row, content, id, proof: proof);
    } on TypeError {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<Map<String, Object?>?> _decodeTarget(
    DatabaseExecutor tx,
    Map row,
    Map content,
    String id, {
    Map? proof,
  }) async {
    final state = SqlV3State.readOnly(
      tx,
      v3StateScope(
        owner: scope.owner,
        dataset: row['dataset_key'],
        local: '${row['local_dataset_id']}',
      ),
    );
    return inspectLegacyOriginalTargetReadOnly(
      tx: tx,
      scope: scope,
      state: state,
      row: row,
      content: content,
      id: id,
      proof: proof,
    );
  }

  Future<void> _writeDisposition(
    Transaction tx,
    Map<String, Object?> next,
    Map<String, Object?>? before,
  ) async {
    final encoded = _metadata(next);
    final old = await _one(tx, 'legacy_outbox_disposition', 'id', next['id']);
    if (old?['version'] != before?['version']) throw _Stale();
    if (old != null && before != null) {
      final sameOld = {...before}
        ..remove('version')
        ..remove('retry_ms');
      final sameNew = {'format_version': 1, ...next}
        ..remove('version')
        ..remove('retry_ms');
      if (v3Hash(sameOld) == v3Hash(sameNew)) {
        final value = {...before, 'retry_ms': next['retry_ms']};
        await tx.update(
          'legacy_outbox_disposition',
          {'value': _metadata(value), 'retry_ms': next['retry_ms']},
          where: 'id=? AND version=?',
          whereArgs: [old['id'], old['version']],
        );
        return;
      }
    }
    if (old != null) {
      await tx.insert('legacy_outbox_history', {
        'id': old['id'],
        'version': old['version'],
        'value': old['value'],
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    final values = {
      'id': next['id'],
      'physical_id': next['physical_id'],
      'fingerprint': next['fingerprint'],
      'scan_scope': scope.stateScope,
      'audience': next['audience'],
      'origin': next['origin'],
      'decision': next['decision'],
      'version': next['version'],
      'retry_ms': next['retry_ms'],
      'value': encoded,
    };
    if (old == null) {
      await tx.insert('legacy_outbox_disposition', values);
    } else {
      if (await tx.update(
            'legacy_outbox_disposition',
            values,
            where: 'id=? AND version=?',
            whereArgs: [next['id'], old['version']],
          ) !=
          1) {
        throw _Stale();
      }
    }
  }

  Future<void> _writeH(
    Transaction tx,
    Map<String, Object?> next,
    Map<String, Object?>? before,
  ) async {
    final value = _metadata(next);
    final live = await handoff(tx, next['origin'] as String);
    if (v3Hash(live) != v3Hash(before)) throw _Stale();
    if (before == null) {
      await tx.insert('legacy_outbox_handoff', {
        'origin': next['origin'],
        'value': value,
      });
    } else {
      await tx.update(
        'legacy_outbox_handoff',
        {'value': value},
        where: 'origin=?',
        whereArgs: [next['origin']],
      );
    }
    await _indexH(tx, next);
  }

  Future<String> process(int physicalId, {bool checkpoint = false}) async {
    try {
      return await _atomic(
        (tx) => _process(tx, physicalId, checkpoint: checkpoint),
      );
    } on _MetadataOverflow {
      throw const V3StorageWait();
    }
  }

  Future<String> _process(
    Transaction tx,
    int physicalId, {
    bool checkpoint = false,
    String? scanId,
  }) async {
    if (checkpoint &&
        (await _one(
              tx,
              'legacy_outbox_scan',
              'scope',
              scope.stateScope,
            ))?['sweep'] !=
            scanId) {
      throw _Stale();
    }
    final row = await _row(tx, physicalId);
    if (row == null || !await _eligible(tx, row)) {
      if (checkpoint) await _advance(tx, physicalId, scanId: scanId);
      return 'outside';
    }
    final fp = await _fingerprint(tx, physicalId);
    final instance = (await _one(
      tx,
      'meta',
      'key',
      'legacy_db_instance',
    ))!['value'];
    final id = v3Hash([instance, row['event_id']]);
    final saved = await _one(tx, 'legacy_outbox_disposition', 'id', id);
    final before = saved == null ? null : _owned(saved['value']);
    if (before?['decision'] == 'sealed') {
      if (checkpoint) await _advance(tx, physicalId, scanId: scanId);
      return 'sealed';
    }
    if (before != null && before['fingerprint'] != fp) {
      await _writeDisposition(tx, {
        ...before,
        'decision': 'sealed',
        'reason': 'original_row_changed',
        'observed_fingerprint': fp,
        'version': (before['version'] as int) + 1,
        'retry_ms': null,
      }, before);
      if (checkpoint) await _advance(tx, physicalId, scanId: scanId);
      return 'sealed';
    }
    var decision = 'sealed', reason = 'origin_evidence_missing';
    Map<String, Object?>? proof, content = _content(row), h, target;
    final uncertainLegacy =
        row['outbox_state'] == 'in_flight' &&
        (row['attempt_count'] as int? ?? 0) > 0;
    if (row['outbox_state'] == 'in_flight' &&
        (row['lease_until'] is String &&
            (row['lease_until'] as String).compareTo(
                  now().toUtc().toIso8601String(),
                ) >
                0)) {
      decision = 'waiting';
      reason = 'legacy_receipt_unknown';
    } else if (content == null) {
      reason = 'raw_evidence_missing';
    } else {
      proof = await (verifyOrigin?.call(tx, row) ?? existingOrigin(tx, row));
      if (proof != null && !_proofMatches(row, proof, content)) {
        proof = null;
        reason = 'origin_conflict';
      }
      if (proof != null) {
        final origin = _originKey(proof);
        h = await handoff(tx, origin);
        final ids = h?['event_id'] is String
            ? [h!['event_id'] as String]
            : await _candidateIds(tx, row);
        if (ids.length > 1) {
          reason = 'ambiguous_target';
        } else if (ids.isNotEmpty) {
          target = await _target(tx, row, content, ids.single, proof: proof);
          if (target == null) {
            reason = 'target_evidence_missing';
          } else if (target['inactive'] == true) {
            reason = 'target_quarantined';
          } else if (target['unknown'] == true) {
            decision = 'waiting';
            reason = 'protocol_wait';
          } else if (target['verification_wait'] == true) {
            decision = 'waiting';
            reason = 'server_verification_pending';
          } else if (target['stored'] == true) {
            decision = 'closed_stored';
            reason = 'verified_ack';
          } else if (uncertainLegacy) {
            decision = 'waiting';
            reason = 'legacy_receipt_unknown';
          } else if (row['blocked_reason'] != null || _parked(row)) {
            decision = 'waiting';
            reason = 'policy_wait';
          } else {
            decision = 'transferred';
            reason = h == null ? 'bind_existing_target' : 'adopt_target';
          }
        } else if (h != null) {
          if (h['stage'] == 'reserved' &&
              await _reservedValid(tx, row, proof, h)) {
            decision = 'transferred';
            reason = 'adopt_reserved';
          } else {
            reason = 'reservation_evidence_missing';
          }
        } else if (row['event_type'] != 'completed_observation' ||
            _decode(row['raw_event_json'])['compact'] == true) {
          reason = 'event_semantics_unsupported';
        } else if (load == null) {
          decision = 'waiting';
          reason = 'source_verifier_unavailable';
        } else {
          decision = 'waiting';
          reason = 'source_snapshot_required';
        }
        proof = {...proof, 'origin': origin};
      }
      if (proof == null && uncertainLegacy) {
        decision = 'waiting';
        reason = 'legacy_receipt_unknown';
      }
    }
    final next = <String, Object?>{
      'id': id,
      'physical_id': physicalId,
      'fingerprint': fp,
      'audience': proof == null
          ? null
          : v3StateScope(
              owner: scope.owner,
              dataset: row['dataset_key'],
              local: '${row['local_dataset_id']}',
            ),
      'origin': proof?['origin'],
      'decision': decision,
      'reason': reason,
      'version': (before?['version'] as int? ?? 0) + 1,
      'resolution_seq': before?['resolution_seq'] ?? 0,
      'descriptor': _descriptor(row),
      ...?content,
      if (target != null) 'event_id': target['event_id'],
      if (h != null) 'generation': h['generation'],
      'retry_ms': ['waiting', 'transferred'].contains(decision)
          ? now().millisecondsSinceEpoch + 60000
          : null,
    };
    if (proof != null &&
        target != null &&
        h == null &&
        (decision == 'transferred' || reason == 'target_quarantined')) {
      h = {
        'origin': proof['origin'],
        'id': newUuidV4(),
        'version': 1,
        'generation': 1,
        'stage': reason == 'target_quarantined'
            ? 'sealed_history'
            : 'event_bound',
        'event_id': target['event_id'],
        'item_id': target['item_id'],
        'identity': target['identity'],
        'queue_scope': target['queue_scope'],
        'storage_scope': target['storage_scope'],
        'proof': proof,
      };
      await _writeH(tx, h, null);
      next['generation'] = 1;
    } else if (h != null &&
        target != null &&
        target['inactive'] == true &&
        h['stage'] != 'sealed_history') {
      final sealed = {
        ...h,
        'stage': 'sealed_history',
        'version': (h['version'] as int) + 1,
      };
      await _writeH(tx, sealed, h);
    }
    await _writeDisposition(tx, next, before);
    if (checkpoint) await _advance(tx, physicalId, scanId: scanId);
    return decision;
  }

  Future<bool> _reservedValid(
    DatabaseExecutor tx,
    Map row,
    Map proof,
    Map h,
  ) async {
    if (h['origin'] != _originKey(proof) || h['event_id'] != null) {
      return false;
    }
    final q = await _one(tx, 'v3_source_queue', 'item_id', h['item_id']);
    return q != null &&
        q['scope'] == scope.queueScope &&
        q['identity'] == h['identity'] &&
        q['source_id'] == row['source_report_id'] &&
        q['delivery'] == 'pending';
  }

  /// R12: trusted historical origin is still required. Source loading occurs
  /// outside SQLite; exact identity is pinned and reloaded by the producer.
  Future<String> reserve(int physicalId) async {
    try {
      return await _reserve(physicalId);
    } on V3Failure {
      rethrow;
    } catch (_) {
      throw const V3StorageWait();
    }
  }

  Future<String> _reserve(int physicalId) async {
    if (load == null) return 'waiting';
    final beforeRow = await _row(db, physicalId);
    if (beforeRow == null) return 'outside';
    final fp = await _fingerprint(db, physicalId);
    final snapshot = await load!(beforeRow['source_report_id'] as String);
    if (snapshot.state != RawSnapshotState.ready || snapshot.snapshot == null) {
      return 'waiting';
    }
    try {
      return await _atomic((tx) async {
        if (fp != await _fingerprint(tx, physicalId)) throw _Stale();
        final row = (await _row(tx, physicalId))!;
        if (!await _eligible(tx, row)) return 'outside';
        final latest = await tx.query(
          'source_journal',
          columns: ['event_id'],
          where:
              'project_namespace=? AND local_dataset_id=? AND dataset_key=? AND source_report_id=? AND contributor_fingerprint=? AND connection_id=? AND consent_grant_id=? AND writer_epoch=?',
          whereArgs: [
            row['project_namespace'],
            row['local_dataset_id'],
            row['dataset_key'],
            row['source_report_id'],
            row['contributor_fingerprint'],
            row['connection_id'],
            row['consent_grant_id'],
            row['writer_epoch'],
          ],
          orderBy: 'source_revision DESC',
          limit: 1,
        );
        if (latest.isEmpty || latest.single['event_id'] != row['event_id']) {
          return 'waiting';
        }
        final content = _content(row);
        final proof = await verifyOrigin?.call(tx, row);
        if (content == null ||
            proof == null ||
            !_proofMatches(row, proof, content)) {
          return 'sealed';
        }
        if (row['local_dataset_id'] != scope.local ||
            row['dataset_key'] != scope.dataset ||
            !scope.binding.keys.every((k) => scope.binding[k] == row[k])) {
          return 'waiting';
        }
        // D528: 완료(eligible=1) 여부는 이관 차단 사유가 아니다. 옛 앱이 남긴
        // 비완료 백업 행도 원문 증거가 맞으면 V3 큐로 이관해 서버가 판정하게 한다.
        if (row['personal_save_state'] != 'saved' ||
            _parked(row) ||
            _decode(row['raw_event_json'])['compact'] == true) {
          return 'waiting';
        }
        if (row['event_type'] != 'completed_observation' ||
            _decode(row['raw_event_json'])['client_observation'] != null) {
          return 'sealed';
        }
        final input = v3ReadyInput(
          row['source_report_id'] as String,
          snapshot.snapshot!,
          now(),
        );
        if ((input['raw'] as Map)['sha256'] != content['raw_sha256'] ||
            input['supplement_sha256'] != content['supplement_sha256']) {
          return 'sealed';
        }
        final origin = _originKey(proof);
        final h = await handoff(tx, origin);
        if (h != null || (await _candidateIds(tx, row)).isNotEmpty) {
          return _process(tx, physicalId);
        }
        final state = SqlV3State.readOnly(tx, scope.stateScope);
        if (await state.read(
              quarantineGuardKey(
                sourceReportId: '${row['source_report_id']}',
                rawSha256: content['raw_sha256'],
                supplementSha256: content['supplement_sha256'],
                connectionId: row['connection_id'],
                consentGrantId: row['consent_grant_id'],
                writerEpoch: row['writer_epoch'],
              ),
            ) !=
            null) {
          return 'sealed';
        }
        final identity = v3SourceIdentity(
          sourceId: row['source_report_id'] as String,
          state: 'ready',
          rawSha256: content['raw_sha256'],
          supplementSha256: content['supplement_sha256'],
        );
        final existing = await tx.query(
          'v3_source_queue',
          where:
              "scope=? AND source_id=? AND identity=? AND delivery='pending'",
          whereArgs: [scope.queueScope, row['source_report_id'], identity],
        );
        if (existing.length > 1) return 'waiting';
        final item = existing.isEmpty
            ? newUuidV4()
            : existing.single['item_id'] as String;
        if (existing.isEmpty) {
          await tx.insert('v3_source_queue', {
            'scope': scope.queueScope,
            'item_id': item,
            'source_id': row['source_report_id'],
            'identity': identity,
            'source_state': 'ready',
          });
        }
        final completeProof = {...proof, 'origin': origin};
        await _writeH(tx, {
          'origin': origin,
          'id': newUuidV4(),
          'version': 1,
          'generation': 1,
          'stage': 'reserved',
          'event_id': null,
          'item_id': item,
          'identity': identity,
          'queue_scope': scope.queueScope,
          'storage_scope': scope.stateScope,
          'proof': completeProof,
        }, null);
        final instance = (await _one(
          tx,
          'meta',
          'key',
          'legacy_db_instance',
        ))!['value'];
        final id = v3Hash([instance, row['event_id']]);
        final saved = await _one(tx, 'legacy_outbox_disposition', 'id', id);
        final before = saved == null ? null : _owned(saved['value']);
        if (before?['decision'] == 'sealed') throw _Stale();
        await _writeDisposition(tx, {
          'id': id,
          'physical_id': physicalId,
          'fingerprint': fp,
          'audience': scope.stateScope,
          'origin': origin,
          'decision': 'transferred',
          'reason': 'reserved',
          'version': (before?['version'] as int? ?? 0) + 1,
          'generation': 1,
          'resolution_seq': 0,
          'descriptor': _descriptor(row),
        }, before);
        return 'transferred';
      });
    } on _MetadataOverflow {
      throw const V3StorageWait();
    }
  }

  /// M1d's verified resolution consumer. Requests alone never release a seal.
  /// The producer supplies the exact base disposition/H version, old/new event,
  /// explicit repair reference and monotonically increasing resolution sequence.
  Future<bool> consumeResolution(
    int physicalId,
    Map<String, Object?> resolution,
  ) async {
    try {
      return await _atomic((tx) async {
        final before = await dispositionIn(tx, physicalId);
        if (before == null) return false;
        final origin = before['origin'];
        if (origin is! String) return false;
        final h = await handoff(tx, origin);
        if (h == null) return false;
        final sequence = resolution['seq'];
        if (sequence is! int || sequence <= 0 || resolution['id'] is! String) {
          return false;
        }
        final consumed = await _one(
          tx,
          'legacy_outbox_resolution',
          'id',
          resolution['id'],
        );
        if (consumed != null) return consumed['digest'] == v3Hash(resolution);
        if (h['event_id'] is! String ||
            before['decision'] != 'sealed' ||
            resolution['policy_version'] != 1 ||
            resolution['origin'] != origin ||
            resolution['legacy_id'] != before['id'] ||
            resolution['base_version'] != before['version'] ||
            resolution['handoff_version'] != h['version'] ||
            resolution['generation'] != h['generation'] ||
            resolution['old_event'] != h['event_id'] ||
            sequence <= (before['resolution_seq'] as int? ?? 0) ||
            resolution['new_event'] is! String ||
            resolution['new_event'] == h['event_id']) {
          return false;
        }
        final row = await _row(tx, physicalId);
        if (row == null ||
            before['fingerprint'] != await _fingerprint(tx, physicalId)) {
          return false;
        }
        final state = SqlV3State.readOnly(
          tx,
          v3StateScope(
            owner: scope.owner,
            dataset: row['dataset_key'],
            local: '${row['local_dataset_id']}',
          ),
        );
        final repair = await state.read('repair:${h['event_id']}');
        if (repair?['requested'] != true ||
            resolution['repair_ref'] != 'repair:${h['event_id']}') {
          return false;
        }
        final content = _content(row);
        if (content == null ||
            h['proof'] is! Map ||
            !_proofMatches(row, h['proof'] as Map, content)) {
          return false;
        }
        final replacement = await _target(
          tx,
          row,
          content,
          resolution['new_event'] as String,
          proof: h['proof'] as Map,
        );
        if (replacement == null ||
            replacement['inactive'] == true ||
            replacement['unknown'] == true) {
          return false;
        }
        if (replacement['stored'] != true && _parked(row)) {
          return false;
        }
        final updated = {
          ...h,
          'stage': 'event_bound',
          'event_id': replacement['event_id'],
          'item_id': replacement['item_id'],
          'identity': replacement['identity'],
          'version': (h['version'] as int) + 1,
          'generation': (h['generation'] as int) + 1,
        };
        await _writeH(tx, updated, h);
        await tx.insert('legacy_outbox_resolution', {
          'origin': origin,
          'seq': sequence,
          'id': resolution['id'],
          'digest': v3Hash(resolution),
        });
        await _writeDisposition(tx, {
          ...before,
          'event_id': replacement['event_id'],
          'generation': updated['generation'],
          'resolution_seq': sequence,
          'version': (before['version'] as int) + 1,
          'decision': replacement['stored'] == true
              ? 'closed_stored'
              : replacement['verification_wait'] == true
              ? 'waiting'
              : 'transferred',
          'reason': 'explicit_resolution',
        }, before);
        return true;
      });
    } on _MetadataOverflow {
      throw const V3StorageWait();
    }
  }

  Future<Map<String, Object?>?> dispositionIn(
    DatabaseExecutor tx,
    int physicalId,
  ) async {
    final rows = await tx.query(
      'legacy_outbox_disposition',
      where: 'physical_id=?',
      whereArgs: [physicalId],
    );
    return rows.isEmpty ? null : _owned(rows.single['value']);
  }

  Future<void> _advance(Transaction tx, int cursor, {String? scanId}) async {
    if (scanId == null) return;
    final changed = await tx.rawUpdate(
      'UPDATE legacy_outbox_scan SET cursor=?,version=version+1 WHERE scope=? AND sweep=? AND cursor<?',
      [cursor, scope.stateScope, scanId, cursor],
    );
    if (changed == 0 &&
        (await _one(
              tx,
              'legacy_outbox_scan',
              'scope',
              scope.stateScope,
            ))?['sweep'] !=
            scanId) {
      throw _Stale();
    }
  }

  /// Normal pages run first. Oversize metadata creates a fixed-size scan hole
  /// in a SECOND transaction; a failed hole is global storage wait, not success.
  Future<int> scan({int limit = 20}) async {
    if (limit < 1 || limit > 20) throw ArgumentError.value(limit);
    await _atomic((tx) async {
      if ((await _one(
            tx,
            'legacy_outbox_scan',
            'scope',
            scope.stateScope,
          ))?['complete'] ==
          1) {
        await tx.delete(
          'legacy_outbox_scan',
          where: 'scope=?',
          whereArgs: [scope.stateScope],
        );
      }
      if (await _one(tx, 'legacy_outbox_scan', 'scope', scope.stateScope) ==
          null) {
        final upper = (await tx.rawQuery(
          'SELECT COALESCE(MAX(rowid),0) n FROM outbox',
        )).single['n'];
        await tx.insert('legacy_outbox_scan', {
          'scope': scope.stateScope,
          'cursor': 0,
          'upper_id': upper,
          'version': 1,
          'complete': 0,
          'sweep': newUuidV4(),
        });
      }
    });
    final scan = (await _one(
      db,
      'legacy_outbox_scan',
      'scope',
      scope.stateScope,
    ))!;
    final rows = await db.rawQuery(
      'SELECT rowid rid FROM outbox WHERE rowid>? AND rowid<=? ORDER BY rowid LIMIT ?',
      [scan['cursor'], scan['upper_id'], limit],
    );
    var index = 0;
    while (index < rows.length) {
      final failed = await _atomic<int?>((tx) async {
        while (index < rows.length) {
          final rid = rows[index]['rid'] as int;
          await tx.execute('SAVEPOINT legacy_item');
          try {
            final fp = await _fingerprint(tx, rid);
            final holes = await tx.query(
              'legacy_outbox_deferred_scan',
              where: 'scope=? AND physical_id=? AND fingerprint=?',
              whereArgs: [scope.stateScope, rid, fp],
            );
            if (holes.isNotEmpty) {
              await _advance(tx, rid, scanId: scan['sweep'] as String);
            } else {
              await _process(
                tx,
                rid,
                checkpoint: true,
                scanId: scan['sweep'] as String,
              );
            }
            await tx.execute('RELEASE SAVEPOINT legacy_item');
            index++;
          } on _MetadataOverflow {
            await tx.execute('ROLLBACK TO SAVEPOINT legacy_item');
            await tx.execute('RELEASE SAVEPOINT legacy_item');
            return rid; // prior rows+cursor commit, failing row does not
          }
        }
        return null;
      });
      if (failed != null) {
        await _atomic((tx) async {
          final fp = await _fingerprint(tx, failed);
          final instance = (await _one(
            tx,
            'meta',
            'key',
            'legacy_db_instance',
          ))!['value'];
          final value = _metadata({
            'instance': instance,
            'scope': scope.stateScope,
            'rowid': failed,
            'fingerprint': fp,
            'reason': 1,
            'version': 1,
          }, max: 1024);
          await tx.insert('legacy_outbox_deferred_scan', {
            'scope': scope.stateScope,
            'physical_id': failed,
            'fingerprint': fp,
            'reason': 1,
            'next_retry_ms': now().millisecondsSinceEpoch + 86400000,
            'value': value,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
          await _advance(tx, failed, scanId: scan['sweep'] as String);
        });
        index++;
      }
    }
    // Source loading and reservation are never performed inside the page tx.
    if (verifyOrigin != null && load != null) {
      for (final physical in rows) {
        final rid = physical['rid'] as int;
        if ((await disposition(rid))?['reason'] == 'source_snapshot_required') {
          await reserve(rid);
        }
      }
    }
    if (rows.length < limit || rows.last['rid'] == scan['upper_id']) {
      await _atomic((tx) async {
        await tx.update(
          'legacy_outbox_scan',
          {'complete': 1},
          where: 'scope=? AND sweep=?',
          whereArgs: [scope.stateScope, scan['sweep']],
        );
      });
    }
    final due = await db.query(
      'legacy_outbox_deferred_scan',
      where: 'scope=? AND next_retry_ms<=?',
      whereArgs: [scope.stateScope, now().millisecondsSinceEpoch],
      orderBy: 'physical_id',
      limit: 1,
    );
    if (due.isNotEmpty) {
      final hole = due.single;
      try {
        await _atomic((tx) async {
          final row = await _row(tx, hole['physical_id'] as int);
          if (row == null ||
              await _fingerprint(tx, hole['physical_id'] as int) !=
                  hole['fingerprint']) {
            await tx.update(
              'legacy_outbox_deferred_scan',
              {
                'reason': 2,
                'next_retry_ms': now().millisecondsSinceEpoch + 86400000,
              },
              where: 'scope=? AND physical_id=? AND fingerprint=?',
              whereArgs: [
                scope.stateScope,
                hole['physical_id'],
                hole['fingerprint'],
              ],
            );
            return;
          }
          await _process(tx, hole['physical_id'] as int);
          await tx.delete(
            'legacy_outbox_deferred_scan',
            where: 'scope=? AND physical_id=? AND fingerprint=?',
            whereArgs: [
              scope.stateScope,
              hole['physical_id'],
              hole['fingerprint'],
            ],
          );
        });
      } on _MetadataOverflow {
        await _atomic((tx) async {
          await tx.update(
            'legacy_outbox_deferred_scan',
            {'next_retry_ms': now().millisecondsSinceEpoch + 86400000},
            where: 'scope=? AND physical_id=? AND fingerprint=?',
            whereArgs: [
              scope.stateScope,
              hole['physical_id'],
              hole['fingerprint'],
            ],
          );
        });
      }
    }
    final pending = await db.query(
      'legacy_outbox_disposition',
      columns: ['physical_id'],
      where:
          "scan_scope=? AND decision IN ('waiting','transferred') AND retry_ms<=?",
      whereArgs: [scope.stateScope, now().millisecondsSinceEpoch],
      orderBy: 'retry_ms,physical_id',
      limit: 1,
    );
    if (pending.isNotEmpty) {
      final rid = pending.single['physical_id'] as int;
      final result = await process(rid);
      if (result == 'outside') {
        await _atomic((tx) async {
          await tx.update(
            'legacy_outbox_disposition',
            {'retry_ms': now().millisecondsSinceEpoch + 60000},
            where: 'scan_scope=? AND physical_id=?',
            whereArgs: [scope.stateScope, rid],
          );
        });
      }
    }
    return rows.length;
  }

  Future<void> beginSweep() => _atomic((tx) async {
    await tx.delete(
      'legacy_outbox_scan',
      where: 'scope=?',
      whereArgs: [scope.stateScope],
    );
  });

  /// Called only inside M1c's selection transaction, after exact queue linking.
  /// No H means no M3 writes: the original I1–I10 path stays unchanged.
  /// Index migration is one atomic initialization step. Legacy H metadata and
  /// evidence remain untouched. Future writes keep the derived index in tx.
  static Future<void> _ensureHandoffIndex(DatabaseExecutor ex) async {
    if ((await ex.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
    )).isNotEmpty) {
      return;
    }
    await ex.execute(
      'CREATE TABLE legacy_outbox_handoff_items(origin TEXT PRIMARY KEY,item_id TEXT NOT NULL,storage_scope TEXT,stage TEXT)',
    );
    await ex.execute(
      'CREATE INDEX legacy_handoff_item_lookup ON legacy_outbox_handoff_items(item_id,storage_scope,stage)',
    );
    await ex.execute(
      "INSERT INTO legacy_outbox_handoff_items(origin,item_id,storage_scope,stage) SELECT origin,json_extract(value,'\$.item_id'),json_extract(value,'\$.storage_scope'),json_extract(value,'\$.stage') FROM legacy_outbox_handoff WHERE CASE WHEN json_valid(value) THEN json_type(value,'\$.item_id')='text' ELSE 0 END",
    );
  }

  static Future<void> _indexH(DatabaseExecutor ex, Map h) async {
    await ex.insert('legacy_outbox_handoff_items', {
      'origin': h['origin'],
      'item_id': h['item_id'],
      'storage_scope': h['storage_scope'],
      'stage': h['stage'],
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// One indexed IN lookup per selection. Returned rows are immutable snapshots
  /// for bindSelected's compare-and-swap, never a new grant of origin evidence.
  static Future<Map<String, Map<String, Object?>>> reservationsFor(
    V3State state,
    Iterable<String> itemIds, {
    bool allowMigration = true,
  }) async {
    if (state is! SqlV3State) return {};
    if (state.db is Database) {
      return v3Atomic(
        state,
        (tx) => reservationsFor(tx, itemIds, allowMigration: allowMigration),
      );
    }
    final ids = itemIds.toSet().toList();
    if (ids.isEmpty) return {};
    if ((await state.db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff'",
    )).isEmpty) {
      return {};
    }
    final indexed = (await state.db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_handoff_items'",
    )).isNotEmpty;
    if (!indexed && allowMigration) await _ensureHandoffIndex(state.db);
    final useIndex = indexed || allowMigration;
    final found = <String, Map<String, Object?>>{};
    for (var offset = 0; offset < ids.length; offset += 100) {
      final chunk = ids.sublist(offset, (offset + 100).clamp(0, ids.length));
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await state.db.rawQuery(
        useIndex
            ? 'SELECT h.origin,h.value FROM legacy_outbox_handoff_items i JOIN legacy_outbox_handoff h ON h.origin=i.origin WHERE i.item_id IN ($placeholders) AND (i.storage_scope=? OR i.storage_scope IS NULL)'
            : "SELECT origin,CASE WHEN length(CAST(value AS BLOB))<=16384 THEN value END value FROM legacy_outbox_handoff WHERE CASE WHEN json_valid(value) THEN json_extract(value,'\$.item_id') IN ($placeholders) AND (json_extract(value,'\$.storage_scope')=? OR json_extract(value,'\$.storage_scope') IS NULL) ELSE 0 END",
        [...chunk, state.scope],
      );
      for (final row in rows) {
        if (row['value'] is! String) throw const V3StorageWait();
        final value = readLegacyHandoffMetadata(
          row['value'],
          expectedStorageScope: state.scope,
          itemIds: chunk,
        );
        if (value['stage'] == 'reserved') found[row['origin'] as String] = row;
      }
    }
    return found;
  }

  static Future<bool> hasReservation(
    V3State state,
    Iterable<String> itemIds,
  ) async => (await reservationsFor(state, itemIds)).isNotEmpty;

  static Future<void> bindSelected(
    V3State state,
    Map<String, Object?> event,
    Iterable<String> itemIds, {
    Map<String, Map<String, Object?>>? reservations,
  }) async {
    if (state is! SqlV3State) return;
    if (state.authTicket != null) {
      final context = state.authContext;
      if (context == null) {
        throw const V3Failure('legacy_write_context_required', retryable: true);
      }
      context.requireBoundExecutor(state.db, state.authTicket!);
    }
    final rows = reservations ?? await reservationsFor(state, itemIds);
    for (final row in rows.values) {
      final h = (jsonDecode(row['value'] as String) as Map)
          .cast<String, Object?>();
      if (!itemIds.contains(h['item_id'])) continue;
      if (h['storage_scope'] != state.scope ||
          h['stage'] != 'reserved' ||
          h['format_version'] != 1) {
        throw const V3Failure('legacy_reservation_changed', retryable: true);
      }
      final proof = h['proof'] as Map;
      final observation = await state.read('observation:${event['event_id']}');
      final proofMatches = legacyHandoffObservationMatches(
        observation: observation,
        event: event,
        proof: proof,
      );
      final updated = {
        ...h,
        'stage': proofMatches ? 'event_bound' : 'sealed_history',
        'event_id': proofMatches ? event['event_id'] : h['event_id'],
        'version': (h['version'] as int) + 1,
      };
      checkV3Metadata(updated);
      if (await state.db.update(
            'legacy_outbox_handoff',
            {'value': jsonEncode(updated)},
            where: 'origin=? AND value=?',
            whereArgs: [row['origin'], row['value']],
          ) !=
          1) {
        throw const V3StorageWait();
      }
      await _indexH(state.db, updated);
      final dispositions = await state.db.query(
        'legacy_outbox_disposition',
        where: 'origin=?',
        whereArgs: [row['origin']],
      );
      for (final old in dispositions) {
        final value = (jsonDecode(old['value'] as String) as Map)
            .cast<String, Object?>();
        // A terminal/waiting legacy disposition does not own normal v3 Q.
        // Preserve its decision, version and history; bind only the H/event.
        if (value['decision'] != 'transferred') continue;
        final next = {
          ...value,
          'event_id': proofMatches ? event['event_id'] : value['event_id'],
          if (!proofMatches) 'decision': 'sealed',
          'version': (value['version'] as int) + 1,
          'reason': proofMatches ? 'event_bound' : 'reservation_proof_changed',
        };
        checkV3Metadata(next);
        await state.db.insert('legacy_outbox_history', {
          'id': old['id'],
          'version': old['version'],
          'value': old['value'],
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
        if (await state.db.update(
              'legacy_outbox_disposition',
              {'value': jsonEncode(next), 'version': next['version']},
              where: 'id=? AND version=?',
              whereArgs: [old['id'], old['version']],
            ) !=
            1) {
          throw const V3StorageWait();
        }
      }
    }
  }

  // Read-only backlog visibility also works while the Q2 authority is absent.
  // These are anonymous local counts, never owner/ACK evidence.
  static Future<int> _unclassified(
    DatabaseExecutor db,
    bool initialized,
  ) async {
    final contexts = await db.query('context', where: 'id=1');
    if (contexts.isEmpty) return 0;
    final context = contexts.single;
    if (context['dataset_key'] == null) return 0;
    var sealed = false;
    for (final mark in await db.rawQuery(
      "SELECT key,value FROM meta WHERE substr(key,1,14)='v3_activation:'",
    )) {
      final key = mark['key'] as String;
      final slash = key.indexOf('/', 'v3_activation:'.length);
      if (slash < 0 || key.substring(slash + 1) != context['dataset_key']) {
        continue;
      }
      Object? fp;
      try {
        fp =
            (jsonDecode(mark['value'] as String)
                as Map)['contributor_fingerprint'];
      } catch (_) {
        /* old dataset seal */
      }
      if (fp == null || fp == context['contributor_fingerprint']) sealed = true;
    }
    if (!sealed) return 0;
    // Build the disposition list once, even on databases with no physical_id
    // index, and look up journal entries only for rows in the outbox.
    final exclusion = initialized
        ? 'o.rowid NOT IN (SELECT physical_id FROM legacy_outbox_disposition WHERE physical_id IS NOT NULL) AND '
        : '';
    final rows = await db.rawQuery(
      'SELECT COUNT(*) n FROM outbox o CROSS JOIN source_journal j ON j.event_id=o.event_id '
      'WHERE ${exclusion}j.dataset_key=? AND j.contributor_fingerprint IS ?',
      [context['dataset_key'], context['contributor_fingerprint']],
    );
    return rows.single['n'] as int;
  }

  static Future<LegacySummary> summary(
    DatabaseExecutor db,
    String audience,
  ) async {
    final exists = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE name='legacy_outbox_disposition'",
    );
    if (exists.isEmpty) {
      return LegacySummary(unknown: await _unclassified(db, false));
    }
    final rows = await db.rawQuery(
      'SELECT decision,COUNT(*) n FROM legacy_outbox_disposition WHERE audience=? GROUP BY decision',
      [audience],
    );
    final counts = {
      for (final r in rows) r['decision'] as String: r['n'] as int,
    };
    final unknown =
        (await db.rawQuery(
              'SELECT COUNT(*) n FROM legacy_outbox_disposition WHERE audience IS NULL',
            )).single['n']
            as int;
    final holes =
        (await db.rawQuery(
              'SELECT COUNT(*) n FROM legacy_outbox_deferred_scan WHERE scope=?',
              [audience],
            )).single['n']
            as int;
    return LegacySummary(
      sealed: counts['sealed'] ?? 0,
      waiting: (counts['waiting'] ?? 0) + holes,
      transferred: counts['transferred'] ?? 0,
      closedStored: counts['closed_stored'] ?? 0,
      closedUnsent: counts['closed_unsent'] ?? 0,
      unknown: unknown + await _unclassified(db, true),
    );
  }
}
