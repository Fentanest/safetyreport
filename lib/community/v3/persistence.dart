import 'state_due_sql.dart';
import 'ownership_pending.dart';
import 'dart:convert';
import '../auth/auth_commit_fence.dart';
import '../auth/authorized_sql.dart' as auth;
import '../campaign/control/control_channel.dart' show ControlError;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite/sqflite.dart';
import '../../services/app_storage_scope.dart';
import '../attestation/handshake.dart';
import 'client.dart';
import 'wire.dart';
import 'metadata.dart';

const v3NonPollingReceiptStates = {
  'superseded',
  'rejected',
  'stale_ignored',
  'quarantined',
};

/// A validated server outcome can end polling without proving storage.
bool v3ReceiptPollingFinished(Map? receipt) =>
    receipt?['_validated'] == true &&
    (v3NonPollingReceiptStates.contains(receipt?['state']) ||
        (receipt?['state'] == 'published' && receipt?['attested'] == true));

const v3PendingStorageKey = 'community_v3_attestation_pending';
const v3UploadSessionStorageKey = 'community_v3_upload_session';

/// lane·세대별 head namespace. normal lane은 '' 그대로 쓴다.
/// campaign은 generation까지 포함해 lane·세대가 다르면 head/event_id를
/// 공유하지 않는다. 같은 report라도 normal head를 campaign이 재사용해
/// purpose가 섞이는 일이 없고, 기존 signed event를 변조하지도 않는다.
/// v3 state key 배치의 공유 계약이라 v3 층에 둔다 (P2-A).
String campaignHeadNamespace(Object? generation, [int attemptSeq = 1]) =>
    attemptSeq <= 1
    ? 'campaign:${generation ?? 'x'}:'
    : 'campaign:${generation ?? 'x'}:a$attemptSeq:';

/// M1c-A: head namespace에서 attempt_seq를 복원한다(없으면 1).
int campaignAttemptOfNamespace(String namespace) {
  final parts = namespace.split(':');
  if (parts.length >= 3 && parts[0] == 'campaign') {
    final m = RegExp(r'^a(\d+)$').firstMatch(parts[2]);
    if (m != null) return int.parse(m.group(1)!);
  }
  return 1;
}

abstract class V3State {
  Future<Map<String, Object?>?> read(String key);
  Future<Map<String, Map<String, Object?>>> entries(String prefix);
  Future<void> write(String key, Map<String, Object?> value);
  Future<void> remove(String key);
}

/// Production stores implement this boundary; adapters used by tests can opt in.
abstract interface class AtomicV3State implements V3State {
  Future<T> atomic<T>(Future<T> Function(V3State tx) action);
}

Future<T> v3Atomic<T>(
  V3State state,
  Future<T> Function(V3State tx) action,
) async {
  try {
    return await (state is AtomicV3State
        ? state.atomic(action)
        : action(state));
  } on V3Failure {
    rethrow;
  } on auth.AuthBusinessWriteDeclined {
    if (T == bool && AuthWriteContext.current == null) return false as T;
    rethrow;
  } on auth.AuthStale {
    rethrow;
  } on auth.AuthUnavailable {
    rethrow;
  } on ControlError {
    rethrow;
  } on AuthFenceWait catch (e) {
    if (e is AuthStorageWait) throw const V3StorageWait();
    rethrow;
  } catch (_) {
    throw const V3StorageWait();
  }
}

class V3StorageWait extends V3Failure {
  const V3StorageWait({this.original, this.cause, super.retryAfter})
    : super('storage_wait', retryable: true);

  /// 원래 회차 오류의 닫힌 코드(진단 어휘로 정규화된 값).
  ///
  /// retry 기록 쓰기가 실패해 [V3StorageWait]로 바꾸더라도 원래 원인을
  /// 버리지 않는다. 기록은 진단 계층이 닫힌 어휘로만 남긴다.
  final String? original;

  /// retry 기록 쓰기 실패의 닫힌 분류 코드.
  final String? cause;
}

/// A decode failure remains addressable, without loading unbounded payloads.
Map<String, Object?> _decodeState(Object? value, int bytes, int rowId) {
  if (value == null) {
    return {
      '_v3_decode_error': 'stored_row_too_large',
      'bytes': bytes,
      'row_id': rowId,
    };
  }
  try {
    final decoded = jsonDecode(value as String);
    if (decoded is Map) return decoded.cast<String, Object?>();
  } catch (_) {
    /* Preserve the physical row for repair. */
  }
  return {
    '_v3_decode_error': 'decode_failure_json',
    'bytes': bytes,
    'row_id': rowId,
    'hash': v3Hash(value),
  };
}

/// Pure existing decoder only. This performs no schema initialization,
/// migration, marker publication, pruning, queue/cursor change or I/O.
Map<String, Object?> decodeV3StateValueReadOnly(
  Object? value, {
  required int bytes,
  required int rowId,
}) => Map.unmodifiable(_decodeState(value, bytes, rowId));

/// A V3 state that lives in a SQL executor and can therefore join a queue
/// write into the same transaction (M1e). A state without a SQL executor
/// cannot store a challenge with its ACK atomically and must refuse to.
abstract interface class SqlBacked {
  DatabaseExecutor get executor;
  String get stateScope;
}

/// Production enumeration is bounded even when a released scope retains
/// thousands of full heads/batches. Memory stores retain their small test API.
Stream<MapEntry<String, Map<String, Object?>>> v3Entries(
  V3State state,
  String prefix,
) async* {
  if (state is! SqlV3State) {
    yield* Stream.fromIterable((await state.entries(prefix)).entries);
    return;
  }
  var after = '';
  while (true) {
    final page = await state.entriesPage(prefix, after: after);
    if (page.isEmpty) return;
    for (final entry in page.entries) {
      yield entry;
    }
    after = page.keys.last;
  }
}

typedef V3WriteExecutor =
    Future<T> Function<T>(Future<T> Function(Transaction) action);

class SqlV3State implements AtomicV3State, SqlBacked {
  // M1b item6: Database가 아니라 DatabaseExecutor를 받는다. 호출자가 sqflite
  // transaction 콜백의 tx를 넘기면 v3 state 쓰기가 그 트랜잭션에 참여한다
  // (challenge store·campaign store와 같은 joint transaction).
  // Database는 DatabaseExecutor이므로 기존 호출(store.db)은 그대로 된다.
  SqlV3State(
    this.db,
    this.scope, {
    this.transactionCurrent,
    this.writeExecutor,
    this.authTicket,
    this.authContext,
    bool readOnly = false,
  }) : _readOnly = readOnly;

  /// Strict bound view for an already open common writer. The bridge supplies
  /// the original core ticket; consumer DTOs are not unwrapped here.
  factory SqlV3State.inWrite(
    Transaction executor,
    String scope, {
    required AuthTicket ticket,
    required AuthWriteContext writeContext,
    Future<bool> Function(DatabaseExecutor)? transactionCurrent,
  }) {
    try {
      writeContext.requireBoundExecutor(executor, ticket);
    } catch (error, stack) {
      auth.AuthSqlInvocation.deny(error, stack);
    }
    return SqlV3State(
      executor,
      scope,
      authTicket: ticket,
      authContext: writeContext,
      transactionCurrent: transactionCurrent,
    );
  }

  /// Due/inspection view: mutations are denied even outside a unit zone.
  factory SqlV3State.readOnly(DatabaseExecutor db, String scope) =>
      SqlV3State(db, scope, readOnly: true);
  final bool _readOnly;

  void _mutation() {
    if (_readOnly) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('read_only_state'));
    }
    // Legacy consumers outside an entered auth unit retain their existing
    // store contract. New unit/authprod code cannot opt out of binding.
    if (authTicket == null &&
        (auth.UnitAuthSession.current != null ||
            AuthExecutionContext.current != null)) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('auth_ticket_required'));
    }
  }

  SqlV3State inExecutor(Transaction tx) {
    if (_readOnly) return SqlV3State.readOnly(tx, scope);
    _mutation();
    final ticket = authTicket;
    if (ticket == null) return SqlV3State(tx, scope);
    final wc = AuthWriteContext.current;
    if (wc == null) {
      auth.AuthSqlInvocation.deny(
        const auth.AuthStale('write_context_required'),
      );
    }
    return SqlV3State.inWrite(tx, scope, ticket: ticket, writeContext: wc);
  }

  final V3WriteExecutor? writeExecutor;
  final AuthTicket? authTicket;
  final AuthWriteContext? authContext;
  void _requireBinding() {
    _mutation();
    if (authTicket == null) return;
    final context = authContext;
    if (context == null) throw const AuthFenceWait('write_context_required');
    try {
      context.requireBoundExecutor(db, authTicket!);
    } catch (e, st) {
      auth.AuthSqlInvocation.deny(e, st);
    }
  }

  final Future<bool> Function(DatabaseExecutor)? transactionCurrent;
  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) async {
    _mutation();
    Future<T> apply(DatabaseExecutor ex) async {
      if (db is! Database) _requireBinding();
      if (transactionCurrent != null && !await transactionCurrent!(ex)) {
        auth.AuthSqlInvocation.deny(
          const V3Failure('context_mismatch', retryable: false),
        );
      }
      final bound = SqlV3State(
        ex,
        scope,
        authTicket: authTicket,
        authContext: AuthWriteContext.current,
      );
      bound._requireBinding();
      final result = await action(bound);
      if (transactionCurrent != null && !await transactionCurrent!(ex)) {
        auth.AuthSqlInvocation.deny(
          const V3Failure('context_mismatch', retryable: false),
        );
      }
      return result;
    }

    if (db is Database) {
      if (writeExecutor != null) return writeExecutor!<T>((tx) => apply(tx));
      return (db as Database).transaction(apply);
    }
    return apply(db);
  }

  @override
  DatabaseExecutor get executor => db;
  @override
  String get stateScope => scope;
  final DatabaseExecutor db;
  final String scope;
  Future<void> initialize() async {
    _mutation();
    Future<void> create(DatabaseExecutor ex) => ex.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
    );
    if ((db is Database && writeExecutor != null) ||
        transactionCurrent != null) {
      return atomic<void>((tx) => (tx as SqlV3State).initialize());
    }
    _requireBinding();
    return create(db);
  }

  @override
  Future<Map<String, Object?>?> read(String key) async {
    final rows = await db.rawQuery(
      'SELECT rowid row_id, CASE WHEN length(CAST(value AS BLOB))<=? THEN value END value, '
      'length(CAST(value AS BLOB)) bytes FROM v3_client_state WHERE scope=? AND key=?',
      [3 * 1024 * 1024, scope, key],
    );
    return rows.isEmpty
        ? null
        : _decodeState(
            rows.single['value'],
            rows.single['bytes'] as int,
            rows.single['row_id'] as int,
          );
  }

  /// Presence-only lookup for read-first decisions. Never decodes the value.
  Future<bool> keyPresent(String key) async {
    final rows = await db.rawQuery(
      'SELECT EXISTS(SELECT 1 FROM v3_client_state WHERE scope=? AND key=?) present',
      [scope, key],
    );
    return rows.single['present'] == 1;
  }

  /// Batch installation only. Evidence is the presence of a physical row;
  /// decoding malformed or oversized payloads cannot make it disappear.
  Future<bool> hasBatchInstallEvidence(String eventId) async {
    final rows = await db.rawQuery(
      '''SELECT EXISTS(
        SELECT 1 FROM v3_client_state WHERE scope=? AND key IN (?, ?, ?, ?, ?, ?)
        UNION ALL
        SELECT 1 FROM v3_client_state WHERE scope=? AND key>=? AND key<?
        UNION ALL
        SELECT 1 FROM v3_client_state WHERE scope=? AND key>=? AND key<?
        UNION ALL
        SELECT 1 FROM v3_client_state WHERE scope=? AND key>=? AND key<?
      ) present''',
      [
        scope,
        'quarantined:$eventId',
        'superseded:$eventId',
        'ack:$eventId',
        'tracking:$eventId',
        'receipt:$eventId',
        'binding_recovery:$eventId',
        // Binary upper bound: advancing the final ':' excludes sibling IDs.
        for (final prefix in ['late_ack', 'late_receipt', 'handoff']) ...[
          scope,
          '$prefix:$eventId:',
          '$prefix:$eventId;',
        ],
      ],
    );
    return rows.single['present'] == 1;
  }

  /// One indexed read for a small set inside the active send transaction.
  /// A null value in the result denotes a presence-only key; absence is a
  /// missing key. Only callers' payload keys are fetched, with read's cap.
  Future<Map<String, Map<String, Object?>?>> readSendRows({
    required List<String> payloadKeys,
    required List<String> presenceKeys,
  }) async {
    final keys = [...payloadKeys, ...presenceKeys];
    if (payloadKeys.isEmpty || keys.length > 8) {
      throw ArgumentError('invalid send-state key count');
    }
    final payloadSlots = List.filled(payloadKeys.length, '?').join(', ');
    final keySlots = List.filled(keys.length, '?').join(', ');
    final rows = await db.rawQuery(
      '''SELECT key, rowid row_id,
        CASE WHEN key IN ($payloadSlots) THEN length(CAST(value AS BLOB)) END bytes,
        CASE WHEN key IN ($payloadSlots) THEN
          CASE WHEN length(CAST(value AS BLOB))<=? THEN value END
        END value
        FROM v3_client_state WHERE scope=? AND key IN ($keySlots)''',
      [...payloadKeys, ...payloadKeys, 3 * 1024 * 1024, scope, ...keys],
    );
    return {
      for (final row in rows)
        row['key'] as String: row['bytes'] == null
            ? null
            : _decodeState(
                row['value'],
                row['bytes'] as int,
                row['row_id'] as int,
              ),
    };
  }

  /// Indexed multi-key inspection for one status page. Marker values are not
  /// needed to prove presence. Payloads use the same decoder and cap as read.
  Future<Map<String, Map<String, Object?>>> readStatusRows({
    required Set<String> payloadKeys,
    Set<String> presenceKeys = const {},
  }) async {
    if (payloadKeys.isEmpty && presenceKeys.isEmpty) return {};
    final rows = await db.rawQuery(
      '''WITH wanted(key, payload) AS (
        SELECT value, 1 FROM json_each(?)
        UNION ALL SELECT value, 0 FROM json_each(?)
      )
      SELECT s.key, s.rowid row_id,
        CASE WHEN w.payload=1 THEN length(CAST(s.value AS BLOB)) END bytes,
        CASE WHEN w.payload=1 AND length(CAST(s.value AS BLOB))<=? THEN s.value END value
      FROM wanted w CROSS JOIN v3_client_state s
      WHERE s.scope=? AND s.key=w.key''',
      [
        jsonEncode(payloadKeys.toList()),
        jsonEncode(presenceKeys.toList()),
        3 * 1024 * 1024,
        scope,
      ],
    );
    return {
      for (final row in rows)
        row['key'] as String: row['bytes'] == null
            ? const {}
            : _decodeState(
                row['value'],
                row['bytes'] as int,
                row['row_id'] as int,
              ),
    };
  }

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) =>
      _entries(prefix);

  Future<Map<String, Map<String, Object?>>> entriesPage(
    String prefix, {
    required String after,
    int limit = 20,
  }) {
    if (limit < 1 || limit > 200) throw ArgumentError('v3_state_page_limit');
    return _entries(prefix, after: after, limit: limit);
  }

  Future<Map<String, Map<String, Object?>>> _entries(
    String prefix, {
    String? after,
    int? limit,
  }) async {
    final points = prefix.runes.toList();
    String? upper;
    for (var i = points.length - 1; i >= 0; i--) {
      if (points[i] < 0x10ffff) {
        upper = String.fromCharCodes([...points.take(i), points[i] + 1]);
        break;
      }
    }
    // Marker visibility precedes decoding a batch. Inactive legacy evidence
    // stays in-place; neither body nor ACK is needed to skip it.
    final rows = await db.rawQuery(
      "SELECT r.key, r.rowid row_id, "
      "EXISTS(SELECT 1 FROM v3_client_state m WHERE m.scope=r.scope AND "
      "(m.key='quarantined:'||substr(r.key,7) OR m.key='superseded:'||substr(r.key,7))) inactive, "
      'CASE WHEN length(CAST(r.value AS BLOB))<=? THEN r.value END value, '
      'length(CAST(r.value AS BLOB)) bytes FROM v3_client_state r '
      '''WHERE r.scope=? AND r.key>=? ${upper == null ? '' : 'AND r.key<?'} ${after == null ? '' : 'AND r.key>?'} ORDER BY r.key ${limit == null ? '' : 'LIMIT ?'}''',
      [3 * 1024 * 1024, scope, prefix, ?upper, ?after, ?limit],
    );
    return {
      for (final r in rows)
        r['key'] as String: prefix == 'batch:' && r['inactive'] == 1
            ? {'_v3_inactive': true, 'bytes': r['bytes'], 'row_id': r['row_id']}
            : _decodeState(r['value'], r['bytes'] as int, r['row_id'] as int),
    };
  }

  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    _mutation();
    if ((db is Database && writeExecutor != null) ||
        transactionCurrent != null) {
      return atomic((tx) => tx.write(key, value));
    }
    _requireBinding();
    await db.insert('v3_client_state', {
      'scope': scope,
      'key': key,
      'value': jsonEncode(value),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<void> remove(String key) async {
    _mutation();
    if ((db is Database && writeExecutor != null) ||
        transactionCurrent != null) {
      return atomic((tx) => tx.remove(key));
    }
    _requireBinding();
    await db.delete(
      'v3_client_state',
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
  }
}

String v3StateScope({
  required String owner,
  required String local,
  required Object? dataset,
}) => v3Hash({'owner': owner, 'dataset': dataset, 'local': local});

/// 동일 의도 격리 조회 키 (P2-D guard).
///
/// 값은 scope·source·raw/supplement·binding으로만 만든다. revision과
/// event_id를 넣지 않으므로, 새 UUID·revision 할당 전에 조회해도 같은
/// 미해결 관측을 가리킨다. null은 ''로 정규화한다: 양쪽 호출자가 같은 값을
/// 넣으면 같은 키가 나온다.
String quarantineGuardKey({
  required String sourceReportId,
  required Object? rawSha256,
  required Object? supplementSha256,
  Object? connectionId,
  Object? consentGrantId,
  Object? writerEpoch,
}) {
  String s(Object? v) => v == null ? '' : '$v';
  return "qguard:${v3Hash(<String, Object?>{'source_report_id': sourceReportId, 'raw_sha256': s(rawSha256), 'supplement_sha256': s(supplementSha256), 'connection_id': s(connectionId), 'consent_grant_id': s(consentGrantId), 'writer_epoch': s(writerEpoch)})}";
}

/// 검증된 새 관측 여부 (P2-D guard 예외, 순수 함수).
///
/// 같은 source의 다른 content가 quarantine 이후 attested로 확인됐으면
/// true를 돌려준다. 같은 바이트의 반복은 새 관측이 아니다.
bool hasVerifiedNewerObservation({
  required Iterable<Map<String, Object?>> receiptRows,
  required String sourceReportId,
  required Object? rawSha256,
  required Object? supplementSha256,
  required int quarantinedAtMs,
  Map<String, Object?>? binding,
  Map<String, Map<String, Object?>> trackingRows = const {},
}) {
  for (final row in receiptRows) {
    if (row['_source_report_id'] != sourceReportId ||
        row['_validated'] != true ||
        row['attested'] != true ||
        row['_ack_bound'] != true) {
      continue;
    }
    if (binding != null && row['_binding'] != v3Hash(binding)) continue;
    final id = row['event_id'];
    final tracking = trackingRows['tracking:$id'];
    if (tracking == null ||
        tracking['binding'] is! Map ||
        (binding != null && v3Hash(tracking['binding']) != v3Hash(binding))) {
      continue;
    }
    final ack = tracking['ack'];
    if (ack is! Map || ack['results'] is! List) continue;
    final ackRows = ack['results'] as List;
    if (ackRows.length != 1 || ackRows.single is! Map) continue;
    final ackRow = ackRows.single as Map;
    if (ackRow['event_id'] != id ||
        ackRow['receipt_id'] != row['receipt_id'] ||
        v3Hash(ackRow['content']) != v3Hash(row['content'])) {
      continue;
    }
    final observation = tracking['observation'];
    final observed = observation is Map ? observation['created_at_ms'] : null;
    if (observed is! int || observed <= quarantinedAtMs) continue;
    final content = row['content'];
    if (content is! Map) continue;
    if (content['raw_sha256'] != rawSha256 ||
        content['supplement_sha256'] != supplementSha256) {
      return true;
    }
  }
  return false;
}

/// Select the latest scoped journal row, then bind THAT row to input content.
/// A newer numeric revision or a new queue UUID alone is never evidence.
Future<Map<String, Object?>?> v3JournalEvidence(
  DatabaseExecutor db, {
  required String local,
  required String dataset,
  required Map<String, Object?> binding,
  required String contributor,
  required Map<String, Object?> input,
}) async {
  final rows = await db.query(
    'source_journal',
    where:
        'local_dataset_id=? AND dataset_key=? AND source_report_id=? '
        'AND contributor_fingerprint=? AND connection_id=? AND writer_epoch=? AND consent_grant_id=?',
    whereArgs: [
      local,
      dataset,
      input['source_report_id'],
      contributor,
      binding['connection_id'],
      binding['writer_epoch'],
      binding['consent_grant_id'],
    ],
    orderBy: 'source_revision DESC',
    limit: 1,
  );
  if (rows.isEmpty) return null;
  final row = rows.single, rawJson = row['raw_event_json'];
  if (rawJson is! String || utf8.encode(rawJson).length > 3 * 1024 * 1024) {
    return null;
  }
  try {
    final raw = jsonDecode(rawJson) as Map;
    final sha = (input['raw'] as Map)['sha256'];
    if ((raw['raw'] as Map?)?['sha256'] != sha ||
        raw['supplement_sha256'] != input['supplement_sha256']) {
      return null;
    }
    return {
      'journal_revision': row['source_revision'],
      'journal_event_id': row['event_id'],
      'raw_sha256': sha,
      'supplement_sha256': input['supplement_sha256'],
    };
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}

/// I2/I3: a G has a set of independent unresolved barriers, not one owner.
String v3IntentPrefix(String guardKey) =>
    'qintent:${guardKey.substring('qguard:'.length)}:';

Map<String, Object?> readV3QuarantineBarrier(
  String id,
  Map<String, Object?> marker,
) {
  final known = compactV3QuarantineMarker(marker);
  return {
    'source_report_id': known['source_report_id'],
    'raw_sha256': known['raw_sha256'],
    'supplement_sha256': known['supplement_sha256'],
    'connection_id': known['connection_id'],
    'consent_grant_id': known['consent_grant_id'],
    'writer_epoch': known['writer_epoch'],
    ...compactV3Observation(marker),
    if (known['observation'] is Map)
      ...compactV3Observation(known['observation'] as Map),
    'quarantined_event_id': id,
    'quarantined_at_ms': known['quarantined_at_ms'],
    'floor_revision': marker['floor_revision'] is int
        ? marker['floor_revision']
        : null,
  };
}

/// Legacy markers are folded in once. A repair tombstone always wins, including
/// after reopen or when the summary was removed by an older implementation.
Future<Map<String, Map<String, Object?>>> v3UnresolvedIntents(
  V3State state,
  String guardKey,
) async {
  final guard = await state.read(guardKey);
  final out = <String, Map<String, Object?>>{};
  for (final row in (await state.entries(v3IntentPrefix(guardKey))).values) {
    final id = row['quarantined_event_id'];
    if (id is String && await state.read('repair:$id') == null) {
      out[id] = readV3QuarantineBarrier(id, row);
    }
  }
  if (out.isEmpty &&
      guard != null &&
      guard['quarantined_event_id'] is String &&
      await state.read('repair:${guard['quarantined_event_id']}') == null) {
    out[guard['quarantined_event_id'] as String] = readV3QuarantineBarrier(
      guard['quarantined_event_id'] as String,
      guard,
    );
  }
  if (guard?['guard_version'] != 2) {
    final id = guard?['quarantined_event_id'];
    if (id is String && await state.read('repair:$id') == null) {
      out.putIfAbsent(id, () => readV3QuarantineBarrier(id, guard!));
    }
    for (final entry in (await state.entries('quarantined:')).entries) {
      final marker = entry.value,
          id = entry.key.substring('quarantined:'.length);
      if (marker['source_report_id'] is! String ||
          marker['raw_sha256'] is! String ||
          marker['supplement_sha256'] is! String) {
        continue;
      }
      final key = quarantineGuardKey(
        sourceReportId: marker['source_report_id'] as String,
        rawSha256: marker['raw_sha256'],
        supplementSha256: marker['supplement_sha256'],
        connectionId: marker['connection_id'],
        consentGrantId: marker['consent_grant_id'],
        writerEpoch: marker['writer_epoch'],
      );
      if (key == guardKey &&
          await state.read('repair:$id') == null &&
          !(marker['reason'] == 'ack_batch_mismatch' &&
              await validatedV3ServerSuperseded(state, id) != null)) {
        out[id] = {...?out[id], ...readV3QuarantineBarrier(id, marker)};
      }
    }
  }
  return out;
}

/// Drop only the member corroborated by the original legacy quarantine.
/// Called inside the same transaction that saves the full ACK and tracking.
Future<bool> releaseV3ServerSupersededGuard(
  V3State tx,
  String id,
  Map<String, Object?> marker,
) async {
  if (!await v3SupersededGuardReleasable(tx, id, marker)) return false;
  final key = quarantineGuardKey(
    sourceReportId: marker['source_report_id'] as String,
    rawSha256: marker['raw_sha256'],
    supplementSha256: marker['supplement_sha256'],
    connectionId: marker['connection_id'],
    consentGrantId: marker['consent_grant_id'],
    writerEpoch: marker['writer_epoch'],
  );
  final memberKey = '${v3IntentPrefix(key)}$id';
  final unresolved = await v3UnresolvedIntents(tx, key);
  if (unresolved.remove(id) == null) return false;
  await tx.remove(memberKey);
  await _storeIntentSet(tx, key, unresolved);
  return true;
}

/// Read-only form of [releaseV3ServerSupersededGuard].
///
/// The same guard/member/v1-summary checks, with no removal. The write path
/// uses it so a read-first decision cannot drift from what the release checks.
Future<bool> v3SupersededGuardReleasable(
  V3State view,
  String id,
  Map<String, Object?> marker,
) async {
  final key = quarantineGuardKey(
    sourceReportId: marker['source_report_id'] as String,
    rawSha256: marker['raw_sha256'],
    supplementSha256: marker['supplement_sha256'],
    connectionId: marker['connection_id'],
    consentGrantId: marker['consent_grant_id'],
    writerEpoch: marker['writer_epoch'],
  );
  final memberKey = '${v3IntentPrefix(key)}$id';
  final guard = await view.read(key);
  if (guard == null) return false;
  // v1 summary fallback: the summary itself is the only member record.
  final member =
      await view.read(memberKey) ??
      (guard['guard_version'] != 2 ? guard : null);
  final expected = readV3QuarantineBarrier(id, marker);
  if (member == null ||
      [
        'quarantined_event_id',
        'quarantined_at_ms',
        'source_report_id',
        'raw_sha256',
        'supplement_sha256',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
        'source_revision',
        'journal_revision',
        'journal_event_id',
      ].any((field) => member[field] != expected[field])) {
    return false;
  }
  return (await v3UnresolvedIntents(view, key)).containsKey(id);
}

Future<void> _storeIntentSet(
  V3State state,
  String key,
  Map<String, Map<String, Object?>> intents, {
  Map<String, Object?>? markerBudget,
}) async {
  if (intents.isEmpty) {
    await state.remove(key);
    return;
  }
  // The representative is for display/backward compatibility only. Permission
  // is checked against EACH barrier. The axes below are never interchanged.
  final rows = intents.values.toList()
    ..sort((a, b) {
      final rev = (b['source_revision'] as int? ?? -1).compareTo(
        a['source_revision'] as int? ?? -1,
      );
      return rev != 0
          ? rev
          : '${a['quarantined_event_id']}'.compareTo(
              '${b['quarantined_event_id']}',
            );
    });
  final representative = rows.first;
  final summary = <String, Object?>{
    ...representative,
    'guard_version': 2,
    'intent_count': rows.length,
    'intent_prefix': v3IntentPrefix(key),
  };
  for (final axis in [
    'quarantined_at_ms',
    'source_revision',
    'journal_revision',
    'campaign_generation',
    'floor_revision',
  ]) {
    final values = rows.map((row) => row[axis]).whereType<int>();
    summary[axis] = values.isEmpty
        ? null
        : values.reduce((a, b) => a > b ? a : b);
  }
  if (markerBudget != null &&
      utf8.encode(jsonEncode(markerBudget)).length +
              utf8.encode(jsonEncode(summary)).length +
              utf8.encode(jsonEncode(representative)).length >
          v3MetadataMaxBytes) {
    throw const V3StorageWait();
  }
  for (final entry in intents.entries) {
    await writeV3Metadata(
      state,
      '${v3IntentPrefix(key)}${entry.key}',
      entry.value,
    );
  }
  await writeV3Metadata(state, key, summary);
}

/// 격리 명시 해제 (repair 경로).
///
/// 명시적 repair 요청과 queue 재깨움 참조를 기록하고 intent guard만 해제한다.
/// exact marker와 q 증거는 보존한다. 존재하지 않으면 false.
Future<bool> repairQuarantined(V3State state, String eventId) async {
  return v3Atomic(state, (tx) async {
    final marker = await tx.read('quarantined:$eventId');
    if (marker == null) return false;
    await writeV3Metadata(tx, 'repair:$eventId', {
      ...compactV3QuarantineMarker(marker),
      'event_id': eventId,
      'requested': true,
    });
    // Exact event remains inactive. M1d resolves it; repair explicitly wakes
    // the observation through the queue handoff, never by resurrecting a batch.
    final key = quarantineGuardKey(
      sourceReportId: '${marker['source_report_id'] ?? ''}',
      rawSha256: marker['raw_sha256'],
      supplementSha256: marker['supplement_sha256'],
      connectionId: marker['connection_id'],
      consentGrantId: marker['consent_grant_id'],
      writerEpoch: marker['writer_epoch'],
    );
    // I3: release exactly this barrier; R prevents legacy normalization from
    // recreating it. Other unresolved intents are rebuilt/preserved atomically.
    await tx.remove('${v3IntentPrefix(key)}$eventId');
    final unresolved = await v3UnresolvedIntents(tx, key);
    unresolved.remove(eventId);
    await _storeIntentSet(tx, key, unresolved);

    return true;
  });
}

/// 같은 scope의 비활성 표시 여부 (marker 우선).
///
/// `quarantined:<id>` 또는 `superseded:<id>`가 있으면 active 열거·fresh·
/// due·nextDue·event() 재사용-전송 전부에서 제외한다. ACK 유무·일치와
/// 무관하게 marker가 우선한다 (v3 §2 Skip).
Future<bool> v3IsInactive(V3State state, String eventId) async {
  if (await state.read('quarantined:$eventId') != null) return true;
  if (await state.read('superseded:$eventId') != null) return true;
  return false;
}

/// Presence-only key lookup. Same result as `read(key) != null` without the
/// full value decode, for read-first decisions on large `batch:` rows.
Future<bool> v3KeyPresent(V3State state, String key) async {
  if (state is SqlV3State) return state.keyPresent(key);
  return await state.read(key) != null;
}

/// 격리 증거 복사 + marker + guard의 최소 저장 규칙 (D32 M1c).
///
/// - marker/인계 metadata에 raw 원문을 넣지 않는다 (q payload 증거 자체를
///   버리라는 뜻이 아님). event별 16KiB 이내.
/// - 반복 실행 증거 중복 복사 금지: 같은 K에 기존 q 증거가 다르면
///   no-replace (새 증거를 삭제하지 않는 비파괴 경로). 같은 내용이면
///   덮어쓰지 않고 그대로 둔다.
/// - 자동 삭제 금지 (나이 포함). 저장 실패는 typed storage wait.
/// - 격리 raw를 work_log·진단·보고 로그에 복사하지 않는다: 여기서는
///   해시·ID만 marker/guard에 남긴다.
/// - 해당 로컬 scope에만 보관한다 (scope 분리는 호출자가 보장).
/// D32 하드 상한 집행점 (M1d 배선). 기본은 null(동작 변화 없음). 새 격리(기존
/// `quarantined:` marker가 없는 event)를 저장하기 직전에 tx 안에서 호출되며 false면
/// typed [V3StorageWait]로 거절한다. 원본은 지우지 않고(자동 삭제 0) 기존 위치에 둔다.
typedef V3QuarantineAdmission = Future<bool> Function(V3State tx);
V3QuarantineAdmission? v3QuarantineAdmission;

Future<void> quarantineEntry(
  V3State state, {
  required String keyId,
  Map<String, Object?>? body,
  Map<String, Object?>? cachedAck,
  required String reason,
  String? sourceReportId,
  Object? rawSha256,
  Object? supplementSha256,
  Object? connectionId,
  Object? consentGrantId,
  Object? writerEpoch,
  int? quarantinedAtMs,
  Map<String, Object?>? observation,
  bool keepExistingMarker = false,
}) async {
  try {
    await v3Atomic(state, (state) async {
      final admit = v3QuarantineAdmission;
      if (admit != null &&
          await state.read('quarantined:$keyId') == null &&
          !await admit(state)) {
        throw const V3StorageWait();
      }
      final atMs =
          quarantinedAtMs ?? DateTime.now().toUtc().millisecondsSinceEpoch;
      // marker에는 원문·raw를 넣지 않는다. 해시·ID·사유만 둔다.
      final marker = compactV3QuarantineMarker(<String, Object?>{
        'reason': reason,
        'request_id': body?['request_id'],
        'ack_request_id': cachedAck?['request_id'],
        'source_report_id': sourceReportId ?? '',
        'raw_sha256': rawSha256 ?? '',
        'supplement_sha256': supplementSha256 ?? '',
        'connection_id': connectionId ?? '',
        'consent_grant_id': consentGrantId ?? '',
        'writer_epoch': writerEpoch ?? '',
        'quarantined_at_ms': atMs,
        if (observation != null)
          'observation': compactV3Observation(observation),
        if (body?['_v3_decode_error'] != null) ...{
          'evidence': 'in_place',
          'payload_ref': 'batch:$keyId',
          'stored_bytes': body?['bytes'],
          'stored_hash': body?['hash'],
          'stored_row_id': body?['row_id'],
        },
      });
      // D32 metadata는 UTF8 바이트로 제한한다. marker와 guard 합계도
      // 아래에서 확인하고, 초과하면 transaction 전체를 되돌린다.
      if (utf8.encode(jsonEncode(marker)).length > 16 * 1024) {
        throw const V3StorageWait();
      }
      // 기존 q 증거가 있으면 no-replace: 다른 증거를 덮어쓰지 않고,
      // 같은 증거의 반복 정상화도 중복 복사하지 않는다.
      final existingQ = await state.read('qbatch:$keyId');
      if (existingQ == null &&
          body != null &&
          body['_v3_decode_error'] == null) {
        // q payload는 원본 보존용이다. marker에는 raw를 넣지 않지만 q에는
        // 검증·M1d 인계에 필요한 원본을 둔다. 16KiB는 metadata 한도다.
        // decode 상한 초과/손상 원문은 물리 batch 행에 그대로 보존한다.
        await state.write('qbatch:$keyId', body);
      }
      if (cachedAck != null && await state.read('qack:$keyId') == null) {
        await state.write('qack:$keyId', cachedAck);
      }
      final existingMarker = await state.read('quarantined:$keyId');
      if (!keepExistingMarker &&
          existingMarker != null &&
          existingQ == null &&
          (body == null || body['_v3_decode_error'] != null)) {
        await writeV3Metadata(state, 'quarantined:$keyId', {
          ...compactV3QuarantineMarker(existingMarker),
          'evidence': body == null ? 'missing' : 'in_place',
          if (body != null) 'payload_ref': 'batch:$keyId',
        });
      }
      if (existingMarker == null) {
        await state.write('quarantined:$keyId', marker);
      }
      // 같은 intent의 재발급 차단 guard (head·UUID와 무관, revision 제외).
      // source·hash·binding이 모두 있을 때만 쓴다. 없으면 guard 없이
      // marker만으로 inactive를 유지한다 (fail-closed).
      final src = sourceReportId ?? '';
      if (src.isNotEmpty &&
          rawSha256 is String &&
          supplementSha256 is String &&
          (connectionId == null || connectionId is String) &&
          (consentGrantId == null || consentGrantId is String) &&
          (writerEpoch == null || writerEpoch is int)) {
        final guardKey = quarantineGuardKey(
          sourceReportId: src,
          rawSha256: rawSha256,
          supplementSha256: supplementSha256,
          connectionId: connectionId,
          consentGrantId: consentGrantId,
          writerEpoch: writerEpoch,
        );
        // I1/I2/I3: q evidence is immutable; unresolved intent membership is
        // additive. A first marker for an OLD observation cannot replace E2.
        final unresolved = await v3UnresolvedIntents(state, guardKey);
        if (await state.read('repair:$keyId') == null &&
            await state.read('${v3IntentPrefix(guardKey)}$keyId') == null) {
          final exact = existingMarker ?? marker;
          final floor = (await state.read('rev:$src'))?['max'];
          unresolved[keyId] = {
            ...?unresolved[keyId],
            ...readV3QuarantineBarrier(keyId, exact),
            'floor_revision': floor is int ? floor : null,
          };
        }
        await _storeIntentSet(
          state,
          guardKey,
          unresolved,
          markerBudget: marker,
        );
      }
      await state.remove('receipt_due:$keyId');
    });
  } on V3Failure {
    rethrow;
  } catch (_) {
    throw const V3StorageWait();
  }
}

/// Durable work, including a failure before the first successful run summary.
Future<DateTime?> v3NextDue(
  V3State state, {
  required DateTime now,
  String? ownershipRevision,
  Map<String, Object?>? ownershipScope,
}) async {
  DateTime? due;
  void consider(DateTime value) {
    if (due == null || value.isBefore(due!)) due = value;
  }

  await for (final entry in v3Entries(state, 'batch:')) {
    // 격리·대체된 entry는 due 대상에서 제외한다 (in-place 유지).
    // marker + budget=0이어도 Skip: 네트워크 소진으로 active를 되살리거나
    // 즉시 due를 반복하지 않는다.
    final key = entry.key;
    if (key.startsWith('batch:')) {
      final kid = key.substring('batch:'.length);
      if (await state.read('quarantined:$kid') != null) continue;
      if (await state.read('superseded:$kid') != null) continue;
      if (await state.read('$v3OwnershipUnconfirmed$kid') != null) continue;
    }
    if (entry.value['purpose'] == 'campaign') continue;
    if (validatedRecoveredReceipt(
          entry.value,
          await state.read('binding_recovery:${key.substring(6)}'),
          key.substring(6),
        ) !=
        null) {
      continue;
    }
    consider(now);
  }
  await for (final entry in v3Entries(state, 'renewal:')) {
    final id = entry.key.substring('renewal:'.length);
    final body = entry.value['body'];
    if (body is Map && body['purpose'] == 'campaign') continue;
    final hold = await state.read('$v3OwnershipUnconfirmed$id');
    if (v3IsOwnershipRenewal(entry.value)) {
      final revision = BigInt.tryParse(ownershipRevision ?? '');
      final minimum = body is Map<String, Object?>
          ? v3OwnershipRenewalMinimum(id, body, entry.value)
          : null;
      if (revision == null ||
          minimum == null ||
          revision < minimum ||
          ownershipScope == null ||
          v3Hash(ownershipScope) != v3Hash(entry.value['scope']) ||
          (hold != null && hold['awaiting_renewal'] != true)) {
        continue;
      }
      if (await state.read('batch:$id') != null ||
          await state.read('ownership_conflict:$id') != null) {
        continue;
      }
    } else if (hold != null) {
      continue;
    }
    if (!await v3IsInactive(state, id) && await state.read('ack:$id') == null) {
      consider(now);
    }
  }
  if (state is SqlBacked) {
    final headDue = await sqlV3HeadDue(state, now);
    if (headDue != null) consider(headDue);
  } else {
    await for (final h in v3Entries(state, 'head:')) {
      final head = h.value;
      if (head['event'] is! Map) continue;
      final e = head['event'] as Map;
      if (head['head_namespace'] is String &&
              (head['head_namespace'] as String).startsWith('campaign:') ||
          (e['metadata'] as Map?)?['collection_purpose'] == 'campaign') {
        continue;
      }
      final id = (head['event'] as Map)['event_id'];
      if (id is String) {
        if (await state.read('quarantined:$id') != null) continue;
        if (await state.read('superseded:$id') != null) continue;
        if (await state.read('$v3OwnershipUnconfirmed$id') != null) continue;
        if (v3IsOwnershipRenewal(await state.read('renewal:$id')) &&
            await state.read('batch:$id') == null) {
          continue;
        }
        final original = await state.read('batch:$id');
        if (original != null &&
            validatedRecoveredReceipt(
                  original,
                  await state.read('binding_recovery:$id'),
                  id,
                ) !=
                null) {
          continue;
        }
      }
      if (await state.read('blocked:$id') != null) continue;
      final tracking = await state.read('tracking:$id');
      if (v3ServerSupersededTrackingCandidate(tracking)) continue;
      final receipt = await state.read('receipt:$id');
      if (v3ReceiptPollingFinished(receipt)) continue;
      final ack =
          await state.read('ack:$id') ??
          tracking?['ack'] as Map<String, Object?>?;
      if (ack == null) {
        consider(now);
        continue;
      }
      final results = ack['results'];
      if (results is List &&
          results.length == 1 &&
          (results.single as Map)['status'] == 'rejected') {
        continue;
      }
      consider(
        DateTime.fromMillisecondsSinceEpoch(
          receipt?['_next_poll_ms'] as int? ?? now.millisecondsSinceEpoch,
          isUtc: true,
        ),
      );
    }
  }
  if (state is SqlBacked) {
    final receiptDue = await sqlV3ReceiptDue(state as SqlBacked, now);
    if (receiptDue != null) consider(receiptDue);
  } else {
    await for (final entry in v3Entries(state, 'receipt_due:')) {
      final id = entry.key.substring('receipt_due:'.length);
      if (await v3IsInactive(state, id) ||
          v3ServerSupersededTrackingCandidate(
            await state.read('tracking:$id'),
          )) {
        continue;
      }
      final receipt = await state.read('receipt:$id');
      if (v3ReceiptPollingFinished(receipt)) continue;
      consider(
        DateTime.fromMillisecondsSinceEpoch(
          entry.value['ms'] as int? ?? now.millisecondsSinceEpoch,
          isUtc: true,
        ),
      );
    }
  }
  if (due == null) return null;
  final retry = (await state.read('retry'))?['after_ms'] as int?;
  if (retry != null) {
    final cooldown = DateTime.fromMillisecondsSinceEpoch(retry, isUtc: true);
    if (cooldown.isAfter(due!)) due = cooldown;
  }
  return due;
}

class SecureAttestationPending implements AttestationPendingStore {
  const SecureAttestationPending({
    this.storageKey = v3PendingStorageKey,
    this.recoverReadErrors = false,
  });
  final bool recoverReadErrors;
  final String storageKey;

  static const uploadSessions = SecureAttestationPending(
    storageKey: v3UploadSessionStorageKey,
    recoverReadErrors: true,
  );

  static SecureAttestationPending cooldownFor(String account) =>
      SecureAttestationPending(
        storageKey: 'community_v3_session_wait_${v3Hash(account)}',
        recoverReadErrors: true,
      );

  static SecureAttestationPending rejectionFor(String session) =>
      SecureAttestationPending(
        storageKey: 'community_v3_session_rejected_${v3Hash(session)}',
        recoverReadErrors: true,
      );

  static final _rejectedInMemory = <String>{};
  static Future<void> rejectUploadSession(String session) async {
    _rejectedInMemory.add(session);
    try {
      await rejectionFor(session).save(session, {'rejected': true});
    } catch (_) {
      // The denial must keep its original classification; never log the value.
    }
  }

  static const storage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );
  Future<void> _discard() async {
    try {
      await storage.delete(key: storageKey);
    } catch (_) {
      // A failed keystore cleanup must not block a fresh exchange.
    }
  }

  @override
  Future<Map<String, Object?>?> load(String scope) async {
    try {
      final raw = await storage.read(key: storageKey);
      if (raw == null) return null;
      final row = jsonDecode(raw) as Map;
      if (row['scope'] != scope) {
        await storage.delete(key: storageKey);
        return null;
      }
      return Map<String, Object?>.from(row['value'] as Map);
    } catch (_) {
      if (!recoverReadErrors) rethrow;
      await _discard();
      // Let the cache treat this as a miss, including an unknown rejection.
      throw const FormatException('attestation_cache_read_unavailable');
    }
  }

  @override
  Future<void> save(String scope, Map<String, Object?> request) =>
      storage.write(
        key: storageKey,
        value: jsonEncode({'scope': scope, 'value': request}),
      );
  @override
  Future<void> clear(String scope) async {
    try {
      final raw = await storage.read(key: storageKey);
      if (raw != null && (jsonDecode(raw) as Map)['scope'] == scope) {
        await storage.delete(key: storageKey);
      }
    } catch (_) {
      if (!recoverReadErrors) rethrow;
      await _discard();
    }
  }
}

/// Each rejection has its own key so an old in-flight denial cannot erase a
/// newer session or overwrite a concurrent denial for another session.
class SecureSessionRejections implements AttestationPendingStore {
  const SecureSessionRejections();
  @override
  Future<Map<String, Object?>?> load(String scope) async =>
      SecureAttestationPending._rejectedInMemory.contains(scope)
      ? {'rejected': true}
      : await SecureAttestationPending.rejectionFor(scope).load(scope);
  @override
  Future<void> save(String scope, Map<String, Object?> request) =>
      SecureAttestationPending.rejectionFor(scope).save(scope, request);
  @override
  Future<void> clear(String scope) =>
      SecureAttestationPending.rejectionFor(scope).clear(scope);
}
