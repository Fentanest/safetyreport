// optlink-4.3 2414d5c8 (4.2 c5ec3cb1, 4.1 2e137089, 4 3386e34d), R4/R6. Transport evidence only, never a recovery grant.
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../attestation/session_contract.dart';
import 'package:sqflite/sqflite.dart';
import '../community_store.dart' show newUuidV4, communityStoreSchemaVersion;
import 'canonical.dart';
import 'wire.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'settlement.dart';
import 'frozen_read_validation.dart';
import 'metadata.dart';
import 'normal_observation.dart';
import 'report_state.dart' show validReportStateReceipt;
import 'ownership_pending.dart';
import 'legacy_outbox.dart'
    show
        readLegacyOwnedMetadata,
        readLegacyHandoffMetadata,
        readLegacyContentEvidence,
        legacyOriginalOriginKey,
        legacyOriginalProofMatches,
        legacyHandoffObservationMatches;
import 'client.dart' show V3Failure;
import 'binding_recovery.dart' show validateBindingRecoveryReceipt;
import '../upload/share_upload_service.dart';
import '../upload/upload_policy.dart' show HistoricalUploadAckProjection;
import '../capture/raw_ingest.dart' show rawEventContentProjection;

/// NONE of these values approves native recovery. CONTROL must independently
/// validate authority/pending/exchange, existing key/counter, closed writers
/// and the final native chain. remoteUnknown is a NONEMPTY coherent original
/// request whose remote effect is unknown: never 'not received' or empty.
/// invalid/unsupported/unreadable cannot be consumed as a positive source.
enum RecoveryFrozenDisposition {
  empty,
  coherent,
  remoteUnknown,
  invalid,
  unsupported,
  unreadable,
}

enum RecoveryFrozenRecheck {
  unchanged,
  authorityChanged,
  frozenChanged,
  invalid,
}

/// Raw secure reads from the actual two single-slot stores, before SQL begins.
/// No normal loader, cache, scope matching, deletion or recoverReadErrors path.
/// Private construction prevents callers supplying an invented empty read set.
final class RecoveryFrozenSecureReadSet {
  RecoveryFrozenSecureReadSet._(this._raw, this._unreadable);
  final Map<String, String?> _raw;
  final Set<String> _unreadable;

  /// Check that a storage inventory and the independent direct reads agree on both original slots.
  bool matchesInventory(Map<String, String> inventory) =>
      _unreadable.isEmpty &&
      _raw.entries.every((entry) => inventory[entry.key] == entry.value);
}

Future<RecoveryFrozenSecureReadSet> readRecoveryFrozenSecureReadSet({
  FlutterSecureStorage storage = SecureAttestationPending.storage,
}) async {
  final raw = <String, String?>{}, unreadable = <String>{};
  for (final key in [v3PendingStorageKey, v3UploadSessionStorageKey]) {
    try {
      raw[key] = await storage.read(key: key);
    } catch (_) {
      unreadable.add(key);
    }
  }
  return RecoveryFrozenSecureReadSet._(
    Map.unmodifiable(raw),
    Set.unmodifiable(unreadable),
  );
}

final class RecoveryFrozenIssue {
  const RecoveryFrozenIssue._(this.code, this.referenceId);
  final String code;
  final String? referenceId;
}

final class RecoveryFrozenSequenceBound {
  const RecoveryFrozenSequenceBound._(
    this.sessionId,
    this.serverKeyId,
    this.sequenceScopeHash,
    this.maxSequence,
  );
  final String sessionId;

  /// Server-issued UUID, NOT native SPKI/JWK hash. No key matching is claimed.
  final String serverKeyId;

  /// Exactly the normal provider.nextSequence(v3Hash(sessionId)) namespace.
  final String sequenceScopeHash;
  final int maxSequence;
}

final class RecoveryFrozenSigningPayload {
  RecoveryFrozenSigningPayload._(
    this.referenceId,
    this.requestId,
    this.serverKeyId,
    this.sequenceScopeHash,
    this.sequence,
    this.requestDigest,
    this.signature,
    List<int> bytes,
  ) : signingBytes = Uint8List.fromList(bytes).asUnmodifiableView();
  final String referenceId,
      requestId,
      serverKeyId,
      sequenceScopeHash,
      requestDigest,
      signature;
  final int sequence;
  final Uint8List signingBytes;
}

final class RecoveryFrozenSnapshot {
  RecoveryFrozenSnapshot._({
    required this.sourceRevision,
    required this.disposition,
    required this.authorityDigest,
    required this.frozenDigest,
    required Map<String, _Reference> references,
    required Map<String, RecoveryFrozenSequenceBound> bounds,
    required List<_BodyAddress> bodies,
    required List<RecoveryFrozenIssue> issues,
    required this.stateTablePresent,
    required this.frozenRequestCount,
    required this.remoteUnknownCount,
    required this.preservedInactiveCount,
    required this.observedStateRowCount,
    required this.observedUseTraceRows,
    required Map<String, String> secureReferenceDigests,
  }) : secureReferenceDigests = Map.unmodifiable(secureReferenceDigests),
       _references = Map.unmodifiable(references),
       scopeSequenceBounds = Map.unmodifiable(bounds),
       _bodies = List.unmodifiable(bodies),
       issues = List.unmodifiable(issues);

  /// Identifies this actual inspection object; NOT a DB digest/attestation.
  final String sourceRevision;
  final RecoveryFrozenDisposition disposition;
  final String authorityDigest, frozenDigest;
  final bool stateTablePresent;

  /// Retained signing-body ROW count (copies may share one request). Zero is
  /// NOT empty/F0: completed tracking, heads, secure or legacy proof may remain.
  final int frozenRequestCount;
  final int remoteUnknownCount, preservedInactiveCount, observedStateRowCount;

  /// Actual capture/scan/queue/classification rows: positive USE HISTORY, not
  /// native-bound proof. Their unsigned progress values are outside F digest.
  final int observedUseTraceRows;
  final Map<String, _Reference> _references;
  final List<_BodyAddress> _bodies;
  final Map<String, RecoveryFrozenSequenceBound> scopeSequenceBounds;
  final List<RecoveryFrozenIssue> issues;

  /// Includes raw absence/presence and exact bytes of BOTH secure single slots.
  /// Values are digests only; tokens, public keys and fingerprints are not logged.
  final Map<String, String> secureReferenceDigests;
  Set<String> get referenceIds => Set.unmodifiable(_references.keys);
  Map<String, String> get referenceDigests => Map.unmodifiable({
    for (final e in _references.entries) e.key: e.value.digest,
  });
}

class _Reference {
  _Reference(this.table, this.where, this.args, this.columns, this.digest);
  final String table, where, digest;
  final List<Object?> args;
  final List<String>? columns;
}

class _BodyAddress {
  const _BodyAddress(this.scope, this.key, this.nested, this.referenceId);
  final String scope, key, referenceId;
  final bool nested;
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

String _id(
  String table,
  String where,
  List<Object?> args,
  List<String>? columns,
) => v3Hash({'table': table, 'where': where, 'args': args, 'columns': columns});
String _rowsDigest(List<Map<String, Object?>> rows) =>
    v3Hash(rows.map(canonicalV3).toList()..sort());
bool _usable(RecoveryFrozenSnapshot s) => [
  RecoveryFrozenDisposition.empty,
  RecoveryFrozenDisposition.coherent,
  RecoveryFrozenDisposition.remoteUnknown,
].contains(s.disposition);

/// Uses an EXISTING connection/view only. Never CommunityStore.open, normal
/// loader/event/scan/initialize, migration, sign/ensureKey/nextSequence or RPC.
/// Database inputs receive one DEFERRED read snapshot; Transaction inputs use
/// the caller's existing snapshot. No native await occurs inside this method.
Future<RecoveryFrozenSnapshot> inspectRecoveryFrozenSnapshot(
  DatabaseExecutor existingView, {
  RecoveryFrozenSecureReadSet? secureReadSet,
}) async {
  if (existingView is Transaction && secureReadSet == null) {
    throw ArgumentError('recovery_secure_readset_required_before_transaction');
  }
  final secure = secureReadSet ?? await readRecoveryFrozenSecureReadSet();
  if (existingView is Database) {
    return existingView.transaction(
      (tx) => _FrozenInspector(tx, secure).inspect(),
      exclusive: false,
    );
  }
  if (existingView is Transaction) {
    return _FrozenInspector(existingView, secure).inspect();
  }
  throw ArgumentError('recovery_requires_existing_sql_snapshot');
}

/// Re-evaluates A and the immutable F reference set. Unreferenced personal
/// draft/queue append, next_revision and personal cursor are deliberately not
/// inputs. This result is still NOT native approval or a new normal permit.
Future<RecoveryFrozenRecheck> recheckRecoveryFrozenSnapshot(
  DatabaseExecutor existingView,
  RecoveryFrozenSnapshot original, {
  RecoveryFrozenSecureReadSet? secureReadSet,
}) async {
  if (!_usable(original)) return RecoveryFrozenRecheck.invalid;
  final current = await inspectRecoveryFrozenSnapshot(
    existingView,
    secureReadSet: secureReadSet,
  );
  if (current.disposition == RecoveryFrozenDisposition.unreadable) {
    return RecoveryFrozenRecheck.invalid;
  }
  if (current.authorityDigest != original.authorityDigest) {
    return RecoveryFrozenRecheck.authorityChanged;
  }
  if (current.frozenDigest != original.frozenDigest) {
    return RecoveryFrozenRecheck.frozenChanged;
  }
  return _usable(current)
      ? RecoveryFrozenRecheck.unchanged
      : RecoveryFrozenRecheck.invalid;
}

/// One original signing payload at a time. Deliberately accepts Database, not
/// a Transaction: a caller cannot keep our SQL snapshot across native await.
/// Each SELECT finishes and its original row digest is checked BEFORE yield.
/// The coordinator retains its source/file/writer boundary and rechecks again
/// before approval. Signature/key verification belongs to the corrected key
/// contract; serverKeyId is never compared directly to a native key hash.
Stream<RecoveryFrozenSigningPayload> readRecoveryFrozenSigningPayloads(
  Database existing,
  RecoveryFrozenSnapshot snapshot,
) async* {
  if (!_usable(snapshot)) throw StateError('recovery_snapshot_not_coherent');
  for (final address in snapshot._bodies) {
    final inspector = _FrozenInspector(existing, null);
    final value = await inspector.state(address.scope, address.key);
    final reference = inspector.refs[address.referenceId];
    if (reference == null ||
        reference.digest != snapshot._references[address.referenceId]?.digest) {
      throw StateError('recovery_frozen_changed');
    }
    final body = address.nested
        ? (value?['body'] as Map?)?.cast<String, Object?>()
        : value;
    if (body == null || body['signature'] is! String) {
      throw StateError('recovery_frozen_unreadable');
    }
    validateV3RawEvents(body);
    yield RecoveryFrozenSigningPayload._(
      address.referenceId,
      body['request_id'] as String,
      body['key_id'] as String,
      v3Hash(body['session_id']),
      body['sequence'] as int,
      v3HashForRequest(body),
      body['signature'] as String,
      signingBytes('POST', '/community-ingest-v3', body),
    );
  }
}

class _FrozenReadState extends SqlV3State {
  _FrozenReadState(super.db, super.scope, this.inspector)
    : super(readOnly: true);
  final _FrozenInspector inspector;
  @override
  Future<Map<String, Object?>?> read(String key) => inspector.state(scope, key);
}

class _FrozenInspector {
  _FrozenInspector(this.db, this.secure);
  final DatabaseExecutor db;
  final RecoveryFrozenSecureReadSet? secure;
  final secureDigests = <String, String>{};
  final legacyOrigins = <String, bool>{};
  final refs = <String, _Reference>{};
  final bounds = <String, RecoveryFrozenSequenceBound>{};
  final bodies = <_BodyAddress>[];
  final issues = <RecoveryFrozenIssue>[];
  final roots = <String>{};
  final tables = <String>{};
  int requests = 0, unknown = 0, inactive = 0, rowCount = 0, useRows = 0;
  bool statePresent = false;
  String authority = '';
  void issue(String code, [String? id]) =>
      issues.add(RecoveryFrozenIssue._(code, id));
  Future<List<Map<String, Object?>>> rows(
    String table,
    String where,
    List<Object?> args, {
    List<String>? columns,
  }) async {
    final values = await db.query(
      table,
      columns: columns,
      where: where,
      whereArgs: args,
    );
    final id = _id(table, where, args, columns);
    refs[id] = _Reference(
      table,
      where,
      List.unmodifiable(args),
      columns == null ? null : List.unmodifiable(columns),
      _rowsDigest(values),
    );
    return values;
  }

  Future<Map<String, Object?>?> state(String scope, String key) async {
    final values = await db.rawQuery(
      'SELECT rowid row_id,typeof(value) kind,length(CAST(value AS BLOB)) bytes,CASE WHEN length(CAST(value AS BLOB))<=3145728 THEN value END value FROM v3_client_state WHERE scope=? AND key=?',
      [scope, key],
    );
    final id = _id('v3_client_state', 'scope=? AND key=?', [scope, key], null);
    if (values.isEmpty) {
      refs[id] = _Reference(
        'v3_client_state',
        'scope=? AND key=?',
        [scope, key],
        null,
        v3Hash({'present': false}),
      );
      return null;
    }
    if (values.length != 1) {
      issue('duplicate_state', id);
      return null;
    }
    final row = values.single, bytes = values.single['bytes'];
    if (bytes is! int || bytes < 0) {
      issue('state_value_malformed', id);
      return null;
    }
    // Hash exact stored bytes in bounded chunks, including opaque inactive
    // legacy evidence. Oversize is not loaded/decoded as an enormous Map.
    final collector = _DigestSink();
    final chunks = sha256.startChunkedConversion(collector);
    chunks.add(
      utf8.encode(
        canonicalV3({'present': true, 'kind': row['kind'], 'bytes': bytes}),
      ),
    );
    for (var offset = 1; offset <= bytes; offset += 65536) {
      final piece = await db.rawQuery(
        'SELECT substr(CAST(value AS BLOB),?,65536) part FROM v3_client_state WHERE scope=? AND key=?',
        [offset, scope, key],
      );
      final part = piece.single['part'];
      if (part is! List<int>) throw const FormatException('state_read_failed');
      chunks.add(part);
    }
    chunks.close();
    refs[id] = _Reference(
      'v3_client_state',
      'scope=? AND key=?',
      [scope, key],
      null,
      collector.value!.toString(),
    );
    return decodeV3StateValueReadOnly(
      row['value'],
      bytes: bytes,
      rowId: row['row_id'] as int,
    );
  }

  void secureInventory() {
    for (final key in [v3PendingStorageKey, v3UploadSessionStorageKey]) {
      if (secure == null || secure!._unreadable.contains(key)) {
        issue('source_unreadable');
        continue;
      }
      final raw = secure!._raw[key];
      // Absence participates in the digest: creating a pending request later
      // invalidates this snapshot, even when SQL has not changed.
      secureDigests[key] = v3Hash({'raw': raw});
      if (raw == null) continue;
      try {
        final slot = jsonDecode(raw);
        if (slot is! Map ||
            slot['scope'] is! String ||
            (slot['scope'] as String).isEmpty ||
            slot['value'] is! Map) {
          throw const FormatException('secure_slot_shape');
        }
        final value = (slot['value'] as Map).cast<String, Object?>();
        if (key == v3UploadSessionStorageKey) {
          IssuedUploadSession.fromJson(value); // pure, no expiry/cache cleanup
        } else {
          final request = value['request'], nonce = value['nonce'];
          if (request is! Map ||
              nonce is! Map ||
              nonce['protocol'] != 3 ||
              nonce['request_hash'] is! String ||
              !RegExp(
                r'^[A-Za-z0-9_-]{43}$',
              ).hasMatch(nonce['request_hash'] as String) ||
              nonce['key_fingerprint'] is! String ||
              !RegExp(
                r'^[0-9a-f]{64}$',
              ).hasMatch(nonce['key_fingerprint'] as String) ||
              request['challenge_id'] is! String ||
              request['challenge_id'] != nonce['challenge_id']) {
            throw const FormatException('secure_pending_shape');
          }
          // Original request exists: remote outcome UNKNOWN, never absence or
          // definite non-receipt. CONTROL checks the original key separately.
          unknown++;
        }
      } catch (_) {
        issue('secure_slot_invalid');
      }
    }
  }

  Future<bool> legacyHandoffRoot(String origin) async {
    if (legacyOrigins.containsKey(origin)) return legacyOrigins[origin]!;
    legacyOrigins[origin] = false;
    if (!tables.contains('legacy_outbox_handoff') ||
        !tables.contains('source_journal')) {
      issue('unsupported_legacy_origin_missing');
      return false;
    }
    final found = await rows('legacy_outbox_handoff', 'origin=?', [origin]);
    if (found.length != 1) {
      issue('unsupported_legacy_origin_missing');
      return false;
    }
    try {
      final preliminary = readLegacyOwnedMetadata(found.single['value']);
      final proof = (preliminary['proof'] as Map).cast<String, Object?>();
      final journal = await rows('source_journal', 'event_id=?', [
        proof['journal_event_id'],
      ]);
      if (journal.length != 1) {
        issue('unsupported_legacy_journal_missing');
        return false;
      }
      final j = journal.single,
          content = readLegacyContentEvidence(j),
          owner = proof['owner'];
      if (owner is! String ||
          owner.isEmpty ||
          content == null ||
          !legacyOriginalProofMatches(
            owner: owner,
            row: j,
            proof: proof,
            content: content,
          ) ||
          legacyOriginalOriginKey(proof) != origin) {
        issue('legacy_origin_invalid');
        return false;
      }
      final scope = v3StateScope(
        owner: owner,
        dataset: j['dataset_key'],
        local: '${j['local_dataset_id']}',
      );
      final item = preliminary['item_id'];
      if (item is! String || item.isEmpty) {
        issue('legacy_handoff_invalid');
        return false;
      }
      final h = readLegacyHandoffMetadata(
        found.single['value'],
        expectedStorageScope: scope,
        itemIds: [item],
      );
      final queueScope = '$owner/${j['dataset_key']}/${j['local_dataset_id']}';
      final identity = v3SourceIdentity(
        sourceId: j['source_report_id'] as String,
        state: 'ready',
        rawSha256: content['raw_sha256'],
        supplementSha256: content['supplement_sha256'],
      );
      if (h['origin'] != origin ||
          h['queue_scope'] != queueScope ||
          h['identity'] != identity) {
        issue('legacy_handoff_invalid');
        return false;
      }
      if (tables.contains('legacy_outbox_handoff_items')) {
        final index = await rows('legacy_outbox_handoff_items', 'origin=?', [
          origin,
        ]);
        if (index.length != 1 ||
            index.single['item_id'] != item ||
            index.single['storage_scope'] != scope ||
            index.single['stage'] != h['stage']) {
          issue('legacy_index_invalid');
          return false;
        }
      }
      final view = _FrozenReadState(db, scope, this), eventId = h['event_id'];
      if (eventId is String) {
        Map<String, Object?>? body;
        for (final key in [
          'batch:$eventId',
          'qbatch:$eventId',
          'superseded:$eventId',
        ]) {
          final candidate = await view.read(key);
          if (candidate?['events'] is List) {
            body = candidate;
            break;
          }
        }
        final tracking = await view.read('tracking:$eventId');
        final event = body == null
            ? (tracking?['event'] as Map?)?.cast<String, Object?>()
            : v3SingleFrozenEvent(body);
        final observation = await view.read('observation:$eventId');
        if (event == null ||
            event['event_id'] != eventId ||
            !legacyHandoffObservationMatches(
              observation: observation,
              event: event,
              proof: proof,
            )) {
          issue('unsupported_legacy_target_missing');
          return false;
        }
        final binding =
            body ?? ((tracking?['binding'] as Map?)?.cast<String, Object?>());
        if ((body ?? tracking)?['account_id'] != owner ||
            (body ?? tracking)?['dataset_key'] != j['dataset_key'] ||
            binding == null ||
            [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ].any((key) => binding[key] != proof[key])) {
          issue('legacy_target_scope_invalid');
          return false;
        }
        // Global body/tracking roots validate raw/ACK/receipt and expose the
        // ORIGINAL signing bytes. This historical H is never a current alias.
        if (body == null) await trackingRoot(scope, eventId);
      } else if (h['stage'] == 'event_bound') {
        issue('legacy_target_invalid');
        return false;
      }
      if (tables.contains('v3_source_queue')) {
        final q = await rows(
          'v3_source_queue',
          'scope=? AND item_id=?',
          [queueScope, item],
          columns: [
            'scope',
            'item_id',
            'source_id',
            'identity',
            'source_state',
          ],
        );
        if (q.isNotEmpty &&
            (q.single['source_id'] != j['source_report_id'] ||
                q.single['identity'] != identity ||
                q.single['source_state'] != 'ready')) {
          issue('legacy_queue_invalid');
          return false;
        }
        if (q.isEmpty && eventId == null && h['stage'] == 'reserved') {
          issue('unsupported_legacy_reservation_missing');
          return false;
        }
      }
      legacyOrigins[origin] = true;
      return true;
    } on V3Failure {
      issue('unsupported_legacy_format');
    } on FormatException {
      issue('legacy_handoff_invalid');
    } on TypeError {
      issue('legacy_handoff_invalid');
    }
    return false;
  }

  Future<void> legacyRow(String table, Map<String, Object?> row) async {
    if (table == 'source_journal') {
      try {
        HistoricalUploadAckProjection.fromJournal(row);
        final raw = row['raw_event_json'];
        if (raw != null) {
          final original = (jsonDecode(raw as String) as Map);
          final content = rawEventContentProjection(original);
          final keys = [
            (content['raw'] as Map)['sha256'],
            content['supplement_sha256'],
            content['client_observation_sha256'],
          ];
          if (keys.any(
            (value) =>
                value != null &&
                (value is! String ||
                    !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)),
          )) {
            issue('historical_raw_projection_invalid');
          }
        }
        // This is ONLY the original locally stored projection. In particular,
        // a v1 DTO ACK does not become JSON receipt, v3 ACK, signature, or M.
      } on FormatException {
        issue('historical_ack_invalid');
      } on TypeError {
        issue('historical_ack_invalid');
      }
      return;
    }
    if (table == 'outbox') {
      final id = row['event_id'], request = row['last_request_id'];
      if (id is! String ||
          request is! String ||
          request.isEmpty ||
          ![
            'pending',
            'in_flight',
            'retry_wait',
            'auth_required',
            'blocked',
            'dead_letter',
          ].contains(row['state']) ||
          row['attempt_count'] is! int ||
          (row['attempt_count'] as int) < 0) {
        issue('legacy_request_invalid');
        return;
      }
      final original = await rows('source_journal', 'event_id=?', [id]);
      if (original.length != 1) {
        issue('unsupported_legacy_request_origin_missing');
        return;
      }
      unknown++; // immutable original request UNKNOWN, never inferred absent
      return;
    }
    if (table == 'legacy_outbox_resolution') {
      final origin = row['origin'],
          sequence = row['seq'],
          digest = row['digest'];
      if (origin is! String ||
          sequence is! int ||
          sequence < 1 ||
          row['id'] is! String ||
          digest is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        issue('legacy_resolution_invalid');
        return;
      }
      if (!await legacyHandoffRoot(origin)) return;
      final current = await rows('legacy_outbox_disposition', 'origin=?', [
        origin,
      ]);
      var referenced = false;
      for (final projection in current) {
        final value = readLegacyOwnedMetadata(projection['value']);
        if (value['resolution_seq'] is int &&
            (value['resolution_seq'] as int) >= sequence) {
          referenced = true;
        }
      }
      if (!referenced) issue('unsupported_legacy_resolution_origin_missing');
      // This is the ORIGINAL consumed-operation projection, not a recreated
      // resolution request and never a reason to consume/adopt/replay again.
      return;
    }
    if (table == 'legacy_outbox_deferred_scan') {
      try {
        final value = readLegacyOwnedMetadata(row['value']);
        final instance = await rows('meta', 'key=?', ['legacy_db_instance']);
        if (instance.length != 1 ||
            value['instance'] != instance.single['value'] ||
            value['scope'] != row['scope'] ||
            value['rowid'] != row['physical_id'] ||
            value['fingerprint'] != row['fingerprint'] ||
            value['reason'] != 1 ||
            value['version'] != 1 ||
            ![1, 2].contains(row['reason']) ||
            row['next_retry_ms'] is! int) {
          issue('legacy_deferred_invalid');
        }
      } on V3Failure {
        issue('unsupported_legacy_format');
      } on FormatException {
        issue('legacy_deferred_invalid');
      } on TypeError {
        issue('legacy_deferred_invalid');
      }
      return;
    }
    if (table == 'legacy_outbox_handoff') {
      final origin = row['origin'];
      if (origin is String) {
        await legacyHandoffRoot(origin);
        return;
      }
    } else if (table == 'legacy_outbox_handoff_items') {
      final origin = row['origin'];
      if (origin is String) {
        await legacyHandoffRoot(origin);
        return;
      }
    } else if (table == 'legacy_outbox_history' ||
        table == 'legacy_outbox_disposition') {
      try {
        final value = readLegacyOwnedMetadata(row['value']);
        if (value['id'] != row['id'] ||
            value['version'] != row['version'] ||
            ![
              'sealed',
              'waiting',
              'transferred',
              'closed_stored',
              'closed_unsent',
            ].contains(value['decision'])) {
          issue('legacy_classification_invalid');
          return;
        }
        final origin = value['origin'];
        if (origin is String) {
          if (!await legacyHandoffRoot(origin)) return;
          final h = (await rows('legacy_outbox_handoff', 'origin=?', [
            origin,
          ])).single;
          final proof = readLegacyOwnedMetadata(h['value'])['proof'] as Map;
          final descriptor = value['descriptor'];
          final original = await rows('source_journal', 'event_id=?', [
            proof['journal_event_id'],
          ]);
          final content = original.length == 1
              ? readLegacyContentEvidence(original.single)
              : null;
          // reserve() deliberately stores a descriptor without content hashes;
          // the original H proof + actual journal supply those facts. Optional
          // hashes in later projections must still agree; nothing is rewritten.
          if (descriptor is! Map ||
              content == null ||
              ['raw_sha256', 'supplement_sha256'].any(
                (key) => value.containsKey(key) && value[key] != content[key],
              ) ||
              !legacyOriginalProofMatches(
                owner: proof['owner'] as String,
                row: descriptor,
                proof: proof,
                content: content,
              )) {
            issue('legacy_history_origin_invalid');
          }
        }
        return;
      } on V3Failure {
        issue('unsupported_legacy_format');
        return;
      } on FormatException {
        issue('legacy_classification_invalid');
        return;
      } on TypeError {
        issue('legacy_classification_invalid');
        return;
      }
    }
    issue('unsupported_retained_proof');
  }

  Future<void> retainedEvidenceInventory() async {
    // Empty schemas and unsigned scan cursors are not proof. These original
    // request/proof stores ARE proof-bearing, including an orphan on its own.
    // Unsupported historical forms are preserved and veto approval; they are
    // never silently turned into empty or a reconstructed current request.
    final predicates = <String, String>{
      'legacy_outbox_handoff': '1',
      'legacy_outbox_handoff_items': '1',
      'legacy_outbox_history': '1',
      'legacy_outbox_resolution': '1',
      'legacy_outbox_disposition':
          "decision='event_bound' OR origin IS NOT NULL",
      'legacy_outbox_deferred_scan': '1',
      'outbox': 'last_request_id IS NOT NULL',
      'source_journal':
          'ack_status IS NOT NULL OR receipt_id IS NOT NULL OR acked_at IS NOT NULL',
    };
    for (final entry in predicates.entries) {
      if (!tables.contains(entry.key)) continue;
      int? after;
      while (true) {
        final page = await db.rawQuery(
          'SELECT rowid rid FROM ${entry.key} WHERE (${entry.value}) AND (? IS NULL OR rowid>?) ORDER BY rowid LIMIT 20',
          [after, after],
        );
        if (page.isEmpty) break;
        for (final row in page) {
          final actual = await rows(entry.key, 'rowid=?', [row['rid']]);
          for (final original in actual) {
            await legacyRow(entry.key, original);
          }
        }
        after = page.last['rid'] as int;
      }
    }
  }

  Future<void> retainedQueueInventory() async {
    if (!tables.contains('v3_source_queue')) return;
    final info = await db.rawQuery('PRAGMA table_info(v3_source_queue)');
    if (![
      'position',
      'scope',
      'item_id',
      'source_id',
      'identity',
      'source_state',
      'delivery',
    ].every((key) => info.any((row) => row['name'] == key))) {
      issue('unsupported_queue_schema');
      return;
    }
    final positionInfo = info.singleWhere((row) => row['name'] == 'position');
    if (positionInfo['pk'] != 1 || positionInfo['type'] != 'INTEGER') {
      issue('unsupported_queue_schema');
      return;
    }
    if ((await db.rawQuery(
      'SELECT 1 FROM v3_source_queue WHERE position<=0 LIMIT 1',
    )).isNotEmpty) {
      issue('queue_position_invalid');
    }
    var after = 0;
    while (true) {
      final page = await db.rawQuery(
        "SELECT position,scope,item_id,delivery FROM v3_source_queue WHERE position>? AND delivery IS NOT 'pending' ORDER BY position LIMIT 20",
        [after],
      );
      if (page.isEmpty) break;
      for (final row in page) {
        final args = [row['scope'], row['item_id']];
        const columns = [
          'scope',
          'item_id',
          'source_id',
          'identity',
          'source_state',
        ];
        final referenceId = _id(
          'v3_source_queue',
          'scope=? AND item_id=?',
          args,
          columns,
        );
        if (!['delivered', 'superseded'].contains(row['delivery'])) {
          await rows('v3_source_queue', 'scope=? AND item_id=?', args);
          issue('unsupported_queue_state', referenceId);
        } else if (!refs.containsKey(referenceId)) {
          // A durable/historical result without its original alias/proof is
          // not an unsigned P append and cannot establish an empty inventory.
          await rows('v3_source_queue', 'scope=? AND item_id=?', args);
          issue('unsupported_orphan_queue', referenceId);
        }
      }
      after = page.last['position'] as int;
    }
  }

  Future<void> captureUseHistory() async {
    // optlink-4.3: actual processing rows are positive even WITHOUT any signed
    // request. Presence is separate from F: cursor/sweep progress may continue.
    final fields = <String, List<String>>{
      'v3_source_cursor': ['scope', 'after_id', 'upper_id', 'complete'],
      'legacy_outbox_scan': [
        'scope',
        'cursor',
        'upper_id',
        'version',
        'complete',
        'sweep',
      ],
      'v3_source_queue': [
        'scope',
        'item_id',
        'source_id',
        'identity',
        'source_state',
        'delivery',
      ],
      'legacy_outbox_disposition': ['origin', 'decision', 'version', 'value'],
    };
    for (final entry in fields.entries) {
      if (!tables.contains(entry.key)) continue;
      final info = await db.rawQuery('PRAGMA table_info(${entry.key})');
      if (!entry.value.every((key) => info.any((row) => row['name'] == key))) {
        issue('unsupported_use_history_schema');
        continue;
      }
      int? after;
      while (true) {
        final page = await db.rawQuery(
          'SELECT rowid rid,* FROM ${entry.key} WHERE ? IS NULL OR rowid>? ORDER BY rowid LIMIT 20',
          [after, after],
        );
        if (page.isEmpty) break;
        for (final row in page) {
          try {
            bool text(String key) => row[key] is String;
            if (entry.key == 'v3_source_cursor') {
              if (!text('scope') ||
                  (row['scope'] as String).isEmpty ||
                  !text('after_id') ||
                  !text('upper_id') ||
                  ![0, 1].contains(row['complete'])) {
                throw const FormatException('cursor');
              }
            } else if (entry.key == 'legacy_outbox_scan') {
              if (!text('scope') ||
                  !text('sweep') ||
                  (row['sweep'] as String).isEmpty ||
                  row['cursor'] is! int ||
                  row['upper_id'] is! int ||
                  row['version'] is! int ||
                  (row['cursor'] as int) < 0 ||
                  (row['upper_id'] as int) < 0 ||
                  (row['version'] as int) < 1 ||
                  ![0, 1].contains(row['complete'])) {
                throw const FormatException('scan');
              }
            } else if (entry.key == 'v3_source_queue') {
              if (![
                    'scope',
                    'item_id',
                    'source_id',
                    'identity',
                    'source_state',
                    'delivery',
                  ].every(
                    (key) => text(key) && (row[key] as String).isNotEmpty,
                  ) ||
                  ![
                    'pending',
                    'delivered',
                    'superseded',
                  ].contains(row['delivery']) ||
                  ![
                    'ready',
                    'unavailable',
                    ...v3FinalSourceStates,
                  ].contains(row['source_state'])) {
                throw const FormatException('queue');
              }
            } else {
              final value = readLegacyOwnedMetadata(row['value']);
              if (![
                    'sealed',
                    'waiting',
                    'transferred',
                    'closed_stored',
                    'closed_unsent',
                  ].contains(value['decision']) ||
                  value['decision'] != row['decision'] ||
                  value['version'] != row['version']) {
                throw const FormatException('classification');
              }
            }
            useRows++;
          } on V3Failure {
            issue('unsupported_use_history_format');
          } on FormatException {
            issue('use_history_invalid');
          } on TypeError {
            issue('use_history_invalid');
          }
        }
        after = page.last['rid'] as int;
      }
    }
  }

  Future<void> authorityTuple() async {
    final inventory = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table'",
    );
    tables.addAll(inventory.map((r) => r['name'] as String));
    if (!tables.contains('meta')) {
      issue('unsupported_community_schema');
      authority = v3Hash({'meta': 'absent'});
      return;
    }
    final schema = await db.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: ['schema_version'],
    );
    if (schema.length != 1 ||
        schema.single['value'] is! String ||
        int.tryParse(schema.single['value'] as String) == null ||
        int.parse(schema.single['value'] as String) >
            communityStoreSchemaVersion) {
      issue('unsupported_community_schema');
    }
    final meta = await db.rawQuery(
      "SELECT key,value FROM meta WHERE key IN ('schema_version','db_incarnation','work_generation','access_denial_revision_v1') ORDER BY key",
    );
    // local_dataset_id/source_generation are data collection projections, not
    // native canonical D/auth authority. Their original referenced source rows
    // remain F; a restore/reset is separately guarded by D/auth/exchange source.
    final auth = tables.contains('auth_authority')
        ? await db.query('auth_authority', orderBy: 'id')
        : <Map<String, Object?>>[];
    final context = tables.contains('context')
        ? await db.query(
            'context',
            columns: [
              'id',
              'contributor_fingerprint',
              'connection_id',
              'writer_epoch',
              'dataset_key',
              'consent_grant_id',
              'policy_version',
            ],
            orderBy: 'id',
          )
        : <Map<String, Object?>>[];
    authority = v3Hash({
      'meta': meta,
      'auth': auth,
      'context_binding': context,
    });
  }

  Future<void> sourceReferences(
    _FrozenReadState view,
    Map<String, Object?> event, {
    String headNamespace = '',
  }) async {
    final id = event['event_id'], source = event['source_report_id'];
    if (id is! String || source is! String) {
      issue('event_shape');
      return;
    }
    final observation = await view.read('observation:$id');
    final namespace = observation?['head_namespace'] is String
        ? observation!['head_namespace'] as String
        : headNamespace;
    final head = await view.read('head:$namespace$source');
    await view.read('rev:$source');
    await view.read('blocked:$id');
    await view.read('repair:$id');
    if (head?['event'] is Map) {
      final e = (head!['event'] as Map).cast<String, Object?>();
      if (e['source_report_id'] != source) issue('head_source_mismatch');
      if (e['event_id'] is String && e['event_id'] != id) {
        await view.read('observation:${e['event_id']}');
      }
    } else if (head != null) {
      issue('head_shape');
    }
    if (observation?['journal_event_id'] != null) {
      if (!tables.contains('source_journal')) {
        issue('journal_table_missing');
        return;
      }
      final j = await rows('source_journal', 'event_id=?', [
        observation!['journal_event_id'],
      ]);
      if (j.length != 1 ||
          j.single['source_report_id'] != source ||
          j.single['source_revision'] != observation['journal_revision']) {
        issue('journal_reference_mismatch');
      }
    }
    // Only aliases already tied to this original event are F. A new unsigned
    // queue row/cursor does not enter this reference set or block personal work.
    final links = await db.rawQuery(
      "SELECT key FROM v3_client_state WHERE scope=? AND key GLOB 'intent_item:*' AND CASE WHEN json_valid(value) THEN json_extract(value,'\$.event_id') END=? ORDER BY key",
      [view.scope, id],
    );
    for (final linkRow in links) {
      final link = await view.read(linkRow['key'] as String);
      if (link == null) continue;
      final item = V3QueueObservation.fromJson(link);
      if (!item.matches(event)) {
        issue('queue_event_identity_mismatch');
        continue;
      }
      if (tables.contains('v3_source_queue')) {
        final q = await rows(
          'v3_source_queue',
          'scope=? AND item_id=?',
          [item.scope, item.itemId],
          columns: [
            'scope',
            'item_id',
            'source_id',
            'identity',
            'source_state',
          ],
        );
        if (q.isNotEmpty &&
            (q.single['source_id'] != item.sourceId ||
                q.single['identity'] != item.identity ||
                q.single['source_state'] != item.state)) {
          issue('queue_reference_mismatch');
        }
      }
      final settlementKey = 'settlement:${v3Hash(item.scope)}:${item.itemId}';
      final saved = await view.read(settlementKey);
      if (saved != null) {
        final settled = V3Settlement.fromJson(saved);
        final kind = await inspectV3QueueSettlementReadOnly(
          db: db,
          state: view,
          queueScope: item.scope,
          item: settled,
        );
        if (![
          'ready',
          'already_settled',
          'superseded',
          'missing',
        ].contains(kind)) {
          issue('settlement_reference_mismatch');
        }
      }
    }
  }

  Future<void> bodyRoot(String scope, String key, bool nested) async {
    final rootId = _id('v3_client_state', 'scope=? AND key=?', [
      scope,
      key,
    ], null);
    if (!roots.add(rootId)) return;
    final view = _FrozenReadState(db, scope, this),
        record = await view.read(key);
    final history = key.startsWith('renewal_history:');
    final id = history
        ? key.split(':').elementAtOrNull(1) ?? ''
        : key.substring(key.indexOf(':') + 1);
    final q = await view.read('quarantined:$id'),
        s = await view.read('superseded:$id');
    if (q != null || s != null) {
      inactive++;
    }
    final body = nested
        ? (record?['body'] as Map?)?.cast<String, Object?>()
        : record;
    if (body == null) {
      issue('frozen_body_missing', rootId);
      return;
    }
    if (body['_v3_decode_error'] != null) {
      issue(
        body['_v3_decode_error'] == 'decode_failure_size'
            ? 'unsupported_frozen_size'
            : 'frozen_decode_invalid',
        rootId,
      );
      return;
    }
    if (key.startsWith('superseded:') && body['events'] is! List) {
      final other =
          await view.read('batch:$id') ??
          await view.read('qbatch:$id') ??
          await view.read('renewal:$id');
      if (other == null) {
        issue('unsupported_orphan_reference', rootId);
      }
      return;
    }
    if (body['purpose'] == 'campaign') {
      inactive++;
    }
    if (body['storage_version'] != null && body['storage_version'] != 3 ||
        body['protocol'] is int && body['protocol'] != 3) {
      issue('unsupported_frozen_storage', rootId);
      return;
    }
    final dataset = body['dataset_key'], owner = body['account_id'];
    if (dataset is! String || owner is! String) {
      issue('frozen_scope_shape', rootId);
      return;
    }
    if (history && key != 'renewal_history:$id:${body['request_id']}') {
      issue('ownership_renewal_history_mismatch', rootId);
      return;
    }
    final obsolete =
        nested &&
        record != null &&
        v3IsOwnershipRenewal(record) &&
        v3OwnershipRenewalMinimum(id, body, record) != null;
    final loadedAck = await view.read('ack:$id') ?? await view.read('qack:$id');
    final ack = obsolete && loadedAck?['request_id'] != body['request_id']
        ? null
        : loadedAck;
    final decision = inspectV3FrozenBodyReadOnly(
      id: id,
      body: body,
      ack: ack,
      expectedDataset: dataset,
      binding: compactV3Binding(body),
      expectedOwner: owner,
    );
    if (!['resend', 'finalize'].contains(decision.kind)) {
      issue(
        decision.reason == 'unsupported_version' ||
                decision.reason == 'protocol'
            ? 'unsupported_resume'
            : 'invalid_resume:${decision.reason ?? decision.kind}',
        rootId,
      );
      return;
    }
    validateV3RawEvents(body);
    final event = v3SingleFrozenEvent(body)!;
    await sourceReferences(
      view,
      event,
      headNamespace: event['head_namespace'] is String
          ? event['head_namespace'] as String
          : '',
    );
    final receipt = obsolete && ack == null
        ? null
        : await view.read('receipt:$id');
    final loadedRecovery = await view.read('binding_recovery:$id');
    final recovery =
        obsolete && loadedRecovery?['request_id'] != body['request_id']
        ? null
        : loadedRecovery;
    if (receipt != null) {
      final ackRows = ack?['results'];
      if (ackRows is! List || ackRows.length != 1 || ackRows.single is! Map) {
        issue('receipt_without_original_ack', rootId);
      } else {
        validateV3ReceiptEvidence(
          receipt,
          eventId: id,
          event: event,
          receiptId: (ackRows.single as Map)['receipt_id'] as String?,
        );
      }
    }
    final recovered = recovery?['receipt'];
    if (recovery != null) {
      final headerMatches =
          recovery['event_id'] == id &&
          recovery['request_id'] == body['request_id'] &&
          recovery['request_digest'] == v3HashForRequest(body) &&
          canonicalV3(recovery['binding']) ==
              canonicalV3(compactV3Binding(body));
      if (!headerMatches) {
        issue('binding_origin_invalid', rootId);
      } else if (recovered is Map) {
        if (recovery['account_id'] != body['account_id'] ||
            recovery['dataset_key'] != body['dataset_key'] ||
            validateBindingRecoveryReceipt(
                  recovered.cast<String, Object?>(),
                  id: id,
                  event: event,
                ) ==
                null ||
            (['published', 'not_public'].contains(recovered['state']) &&
                validatedRecoveredReceipt(body, recovery, id) == null)) {
          issue('binding_receipt_invalid', rootId);
        }
      } else if (recovery['disposition'] == 'not_received' &&
          [
            'session_binding_mismatch',
            'writer_superseded',
          ].contains(recovery['server_code']) &&
          recovery['at_ms'] is int &&
          (recovery['server_trace'] == null ||
              recovery['server_trace'] is String)) {
        // Preserve the original published classification. Inspection neither
        // reclassifies current unknown as missing nor schedules a new request.
      } else {
        issue('unsupported_binding_recovery', rootId);
      }
    }
    requests++;
    if (ack == null && recovered is! Map && !obsolete) unknown++;
    if (obsolete) inactive++;
    final session = body['session_id'] as String,
        keyId = body['key_id'] as String,
        sequence = body['sequence'] as int,
        scopeHash = v3Hash(session);
    final old = bounds[scopeHash];
    if (old != null && old.serverKeyId != keyId) {
      issue('sequence_scope_key_mismatch', rootId);
    }
    bounds[scopeHash] = RecoveryFrozenSequenceBound._(
      session,
      keyId,
      scopeHash,
      old == null || sequence > old.maxSequence ? sequence : old.maxSequence,
    );
    bodies.add(_BodyAddress(scope, key, nested, rootId));
  }

  Future<void> trackingRoot(String scope, String id) async {
    final rootId = 'tracking-root:$scope:$id';
    if (!roots.add(rootId)) return;
    final view = _FrozenReadState(db, scope, this),
        tracking = await view.read('tracking:$id');
    if (tracking == null) {
      issue('tracking_origin_missing');
      return;
    }
    if (tracking['purpose'] == 'campaign') {
      inactive++;
    }
    final event = (tracking['event'] as Map?)?.cast<String, Object?>(),
        requestId = tracking['request_id'],
        digest = tracking['request_digest'];
    final ack = await view.read('ack:$id');
    if (event == null ||
        event['event_id'] != id ||
        requestId is! String ||
        digest is! String ||
        ack == null) {
      issue('tracking_ack_origin_missing');
      return;
    }
    // An ACK expectation projection from EXISTING compact correlation facts,
    // not a reconstructed signed request, transmitted body, or new authority.
    validateV3Ack(ack, {
      'request_id': requestId,
      'events': [event],
    }, digest);
    await sourceReferences(
      view,
      event,
      headNamespace: tracking['head_namespace'] is String
          ? tracking['head_namespace'] as String
          : '',
    );
    final receipt = await view.read('receipt:$id'),
        due = await view.read('receipt_due:$id');
    if (v3ServerSupersededTrackingCandidate(tracking) ||
        v3SupersededAckCandidate(ack)) {
      if (await validatedV3ServerSuperseded(view, id, tracking: tracking) ==
              null ||
          due != null) {
        issue('server_superseded_origin_invalid');
      }
      return;
    }
    if (receipt != null) {
      validateV3ReceiptEvidence(
        receipt,
        eventId: id,
        event: event,
        receiptId:
            ((ack['results'] as List).single as Map)['receipt_id'] as String?,
      );
    }
    if (due != null && due['ms'] is! int) issue('receipt_due_shape');
  }

  Future<void> adoptedDueRoot(
    V3State view,
    String id,
    Map<String, Object?> due,
  ) async {
    final poll = await view.read('adopted_receipt_poll:$id');
    final key = poll?['adoption_key'];
    final journalId = poll?['journal_event_id'];
    if (due['ms'] is! int ||
        key is! String ||
        journalId is! String ||
        !key.startsWith('superseded_adopted:') ||
        !key.endsWith(':$journalId')) {
      issue('adopted_receipt_due_origin_invalid');
      return;
    }
    final record = await view.read(key);
    final receipt = record?['receipt'];
    final origin = record?['head_id'];
    if (origin is! String ||
        origin == id ||
        receipt is! Map ||
        !validReportStateReceipt(receipt) ||
        receipt['event_id'] != id ||
        receipt['state'] != 'parse_pending') {
      issue('adopted_receipt_due_origin_invalid');
      return;
    }
    final tracking = await validatedV3ServerSuperseded(view, origin);
    final event = tracking?['event'];
    final binding = tracking?['binding'];
    final content = receipt['content'] as Map;
    if (event is! Map ||
        binding is! Map ||
        record?['binding'] is! Map ||
        !sameNormalBinding(record!['binding'] as Map, binding) ||
        event['source_report_id'] != record['source_id'] ||
        event['source_revision'] != record['head_revision'] ||
        (event['raw'] as Map)['sha256'] != content['raw_sha256'] ||
        event['supplement_sha256'] != content['supplement_sha256'] ||
        event['client_observation_sha256'] != receipt['client_observation_sha256']) {
      issue('adopted_receipt_due_origin_invalid');
    }
  }

  Future<void> completionRoot(String scope, String key) async {
    final view = _FrozenReadState(db, scope, this), ref = await view.read(key);
    if (ref == null ||
        ref['origin_key'] is! String ||
        ref['receipt_key'] is! String ||
        ref['source_id'] is! String) {
      issue('completion_reference_shape');
      return;
    }
    final head = await view.read('head:${ref['source_id']}');
    final headEvent = head?['event'];
    // A stale pointer is historical data, not current success. Private P
    // append leaves the native head unchanged, so it does not change this test.
    if (head == null ||
        headEvent is Map &&
            headEvent['source_revision'] is int &&
            ref['source_revision'] is int &&
            (headEvent['source_revision'] as int) >
                (ref['source_revision'] as int)) {
      inactive++;
      return;
    }
    final origin = ref['origin_key'] as String;
    if (origin.startsWith('batch:')) {
      await bodyRoot(scope, origin, false);
    } else if (origin.startsWith('tracking:')) {
      await trackingRoot(scope, origin.substring(9));
    } else {
      issue('unsupported_completion_origin');
      return;
    }
    final original = await view.read(origin);
    if (original == null || !tables.contains('source_journal')) {
      issue('completion_origin_missing');
      return;
    }
    final journal = await rows('source_journal', 'event_id=?', [
      ref['journal_event_id'],
    ]);
    if (journal.length != 1) {
      issue('completion_journal_missing');
      return;
    }
    final j = journal.single, owner = original['account_id'];
    if (owner is! String ||
        j['project_namespace'] is! String ||
        j['local_dataset_id'] is! String ||
        j['dataset_key'] is! String ||
        j['consent_grant_id'] is! String) {
      issue('completion_scope_shape');
      return;
    }
    final uploadScope = ShareUploadScope(
      projectNamespace: j['project_namespace'] as String,
      ownerId: owner,
      datasetKey: j['dataset_key'] as String,
      localDatasetId: j['local_dataset_id'] as String,
      consentGrantId: j['consent_grant_id'] as String,
    );
    final obsRows = await db.rawQuery(
      'SELECT $normalObservationColumns FROM source_journal j WHERE event_id=?',
      [ref['journal_event_id']],
    );
    final observation = obsRows.length == 1
        ? NormalObservation.tryRead(obsRows.single)
        : null;
    if (observation == null ||
        !await validateNormalCompletionReference(
          db: db,
          state: view,
          scope: uploadScope,
          observation: observation,
          reference: ref,
        )) {
      issue('completion_origin_mismatch');
      return;
    }
    // The original validator uses this bounded lineage predicate. Future
    // personal revisions lie OUTSIDE its interval and do not invalidate F.
    final originalObservation = await view.read(
      'observation:${ref['origin_event_id']}',
    );
    if (originalObservation?['journal_revision'] is int) {
      await rows(
        'source_journal',
        "project_namespace=? AND local_dataset_id=? AND dataset_key=? AND contributor_fingerprint=? AND consent_grant_id=? AND source_report_id=? AND source_revision>? AND source_revision<=? AND personal_save_state<>'failed' AND (json_extract(raw_event_json,'\$.raw.sha256') IS NOT ? OR json_extract(raw_event_json,'\$.supplement_sha256') IS NOT ?)",
        [
          ...normalJournalArgs(uploadScope),
          ref['source_id'],
          originalObservation!['journal_revision'],
          ref['journal_revision'],
          ref['raw_sha256'],
          ref['supplement_sha256'],
        ],
        columns: ['event_id', 'source_revision'],
      );
    }
  }

  Future<void> originalReferenceRoot(String scope, String key) async {
    final view = _FrozenReadState(db, scope, this),
        value = await view.read(key);
    if (value == null || value['_v3_decode_error'] != null) {
      issue('orphan_reference_invalid');
      return;
    }
    final id = key.startsWith('observation:') || key.startsWith('quarantined:')
        ? key.substring(key.indexOf(':') + 1)
        : value['event_id'];
    if (id is! String || id.isEmpty) {
      issue('orphan_reference_invalid');
      return;
    }
    final body =
        await view.read('batch:$id') ??
        await view.read('qbatch:$id') ??
        await view.read('superseded:$id') ??
        await view.read('renewal:$id');
    final tracking = await view.read('tracking:$id');
    if (body != null || tracking != null) {
      return; // inspected by its original root
    }
    final source = value['source_report_id'] ?? value['source_id'];
    final head = source is String ? await view.read('head:$source') : null;
    if ((head?['event'] as Map?)?['event_id'] != id) {
      issue('unsupported_orphan_reference');
    }
  }

  Future<bool> remainingReference(
    String scope,
    String key,
    Map<String, Object?> value,
  ) async {
    final view = _FrozenReadState(db, scope, this);
    if (key.startsWith('late_ack:') || key.startsWith('late_receipt:')) {
      final isAck = key.startsWith('late_ack:');
      final resultRows = value['results'];
      final id =
          isAck &&
              resultRows is List &&
              resultRows.length == 1 &&
              resultRows.single is Map
          ? (resultRows.single as Map)['event_id']
          : value['event_id'];
      if (id is! String ||
          key !=
              '${isAck ? 'late_ack' : 'late_receipt'}:$id:${v3Hash(value)}') {
        issue('late_result_identity_invalid');
        return true;
      }
      final body =
          await view.read('batch:$id') ??
          await view.read('qbatch:$id') ??
          await view.read('superseded:$id');
      final tracking = await view.read('tracking:$id');
      final event = body == null
          ? (tracking?['event'] as Map?)?.cast<String, Object?>()
          : v3SingleFrozenEvent(body);
      if (event == null) {
        issue('unsupported_late_origin_missing');
        return true;
      }
      if (isAck) {
        final expected =
            body ??
            {
              'request_id': tracking?['request_id'],
              'events': [event],
            };
        final digest = body == null
            ? (tracking?['request_digest'])
            : v3HashForRequest(body);
        if (digest is! String) {
          issue('unsupported_late_origin_missing');
          return true;
        }
        try {
          validateV3Ack(value, expected, digest);
        } on FormatException catch (error) {
          issue(
            error.message == 'ack_unknown'
                ? 'unsupported_late_ack_protocol'
                : 'late_ack_invalid',
          );
        }
      } else {
        final ack =
            await view.read('ack:$id') ??
            await view.read('qack:$id') ??
            (tracking?['ack'] as Map?)?.cast<String, Object?>();
        final ackRows = ack?['results'];
        if (ackRows is! List || ackRows.length != 1 || ackRows.single is! Map) {
          issue('unsupported_late_receipt_origin_missing');
          return true;
        }
        validateV3ReceiptEvidence(
          value,
          eventId: id,
          event: event,
          receiptId: (ackRows.single as Map)['receipt_id'] as String?,
        );
      }
      return true;
    }
    if (key.startsWith('binding_recovery:')) {
      final id = key.substring('binding_recovery:'.length);
      final original =
          await view.read('batch:$id') ??
          await view.read('superseded:$id') ??
          await view.read('qbatch:$id') ??
          await v3HeldOriginal(view, id);
      if (original == null) issue('unsupported_binding_origin_missing');
      return true; // original body root performs the shared receipt checks
    }
    if (key.startsWith(v3WriteAttempt) ||
        key.startsWith(v3OwnershipUnconfirmed) ||
        key.startsWith('ownership_conflict:')) {
      final id = key.substring(key.indexOf(':') + 1);
      final renewal = await view.read('renewal:$id');
      final original =
          await view.read('batch:$id') ??
          await view.read('qbatch:$id') ??
          (renewal?['body'] as Map?)?.cast<String, Object?>();
      final identity = original == null ? null : v3WriteIdentity(id, original);
      if (identity == null ||
          !v3SameWrite(value, identity) ||
          (key.startsWith(v3WriteAttempt) &&
              !const {'prepared', 'possible'}.contains(value['phase'])) ||
          (key.startsWith('ownership_conflict:') &&
              v3RefusalRevision(value['write_refusal'], original!) == null)) {
        issue('ownership_original_evidence_invalid');
      }
      return true;
    }
    if (key == 'receipt_due_backfilled') {
      if (value.length != 1 || value['v'] != 1) {
        issue('unsupported_receipt_migration_marker');
      }
      return true;
    }
    if (key == 'retry') {
      if (value.length != 1 ||
          value['after_ms'] is! int ||
          (value['after_ms'] as int) < 0) {
        issue('retry_state_invalid');
      }
      return true;
    }
    if (key == 'ownership_receipt_note') {
      if (value['code'] != 'ownership_excluded' || value['source'] != 'ack') {
        issue('unsupported_ownership_note');
      }
      return true;
    }
    if (key.startsWith('unavailable_exhausted:')) {
      if (value['source_id'] !=
              key.substring('unavailable_exhausted:'.length) ||
          value['retries'] is! int ||
          (value['retries'] as int) < 1 ||
          value['at_ms'] is! int) {
        issue('source_retry_notice_invalid');
      }
      return true;
    }
    if (key.startsWith('reupload_event:')) {
      final id = value['event_id'];
      if (id is! String || await view.read('observation:$id') == null) {
        issue('unsupported_reupload_origin_missing');
      }
      return true;
    }
    if (key.startsWith('qguard:') || key.startsWith('qintent:')) {
      final id = value['quarantined_event_id'];
      if (id is! String || id.isEmpty) {
        issue('quarantine_barrier_invalid');
        return true;
      }
      final barrier = readV3QuarantineBarrier(id, value);
      final guard = quarantineGuardKey(
        sourceReportId: barrier['source_report_id'] as String,
        rawSha256: barrier['raw_sha256'],
        supplementSha256: barrier['supplement_sha256'],
        connectionId: barrier['connection_id'],
        consentGrantId: barrier['consent_grant_id'],
        writerEpoch: barrier['writer_epoch'],
      );
      if (key !=
          (key.startsWith('qguard:') ? guard : '${v3IntentPrefix(guard)}$id')) {
        issue('quarantine_barrier_identity_invalid');
        return true;
      }
      if (value['guard_version'] != null && value['guard_version'] != 2) {
        issue('unsupported_quarantine_version');
        return true;
      }
      final marker = await view.read('quarantined:$id');
      if (marker == null) {
        issue('unsupported_quarantine_origin_missing');
        return true;
      }
      return true;
    }
    if (key.startsWith('repair:')) {
      final id = key.substring(7),
          marker = await view.read('quarantined:${key.substring(7)}');
      if (marker == null) {
        issue('unsupported_repair_origin_missing');
        return true;
      }
      if (value['event_id'] != id || value['requested'] != true) {
        issue('repair_reference_invalid');
      }
      return true;
    }
    if (key.startsWith('blocked:') || key.startsWith('protocol_wait:')) {
      final id = key.substring(key.indexOf(':') + 1);
      if (!((key.startsWith('blocked:')
              ? ['raw_too_large', 'envelope_too_large']
              : ['response_invalid', 'response_too_large'])
          .contains(value['code']))) {
        issue('unsupported_wait_reason');
        return true;
      }
      final original =
          await view.read('batch:$id') ??
          await view.read('qbatch:$id') ??
          await view.read('superseded:$id') ??
          await view.read('tracking:$id');
      if (original == null) {
        issue('unsupported_wait_origin_missing');
        return true;
      }
      if (value['request_id'] != null &&
          value['request_id'] != original['request_id']) {
        issue('wait_request_invalid');
      }
      return true;
    }
    if (key.startsWith('capture_retry:')) {
      final id = value['journal_event_id'];
      if (id is! String ||
          !key.endsWith(':$id') ||
          value['source_id'] is! String ||
          value['retries'] is! int ||
          (value['retries'] as int) < 1 ||
          value['next_retry_ms'] is! int ||
          value['reason'] is! String) {
        issue('capture_retry_invalid');
        return true;
      }
      final journal = await rows('source_journal', 'event_id=?', [id]);
      if (journal.length != 1 ||
          journal.single['source_report_id'] != value['source_id']) {
        issue('unsupported_capture_retry_origin_missing');
      }
      return true;
    }
    if (key.startsWith('capture_link:')) {
      final journalId = value['journal_event_id'];
      if (journalId is! String || !key.endsWith(':$journalId')) {
        issue('capture_link_invalid');
        return true;
      }
      final journal = await rows('source_journal', 'event_id=?', [journalId]);
      if (journal.length != 1) {
        issue('unsupported_capture_origin_missing');
        return true;
      }
      final computed = await db.rawQuery(
        'SELECT $normalObservationColumns FROM source_journal j WHERE event_id=?',
        [journalId],
      );
      final observation = NormalObservation.tryRead(computed.single);
      if (observation == null) {
        issue('capture_link_invalid');
        return true;
      }
      final expected = normalCaptureLinkObservationFields(observation);
      if (expected.keys.any(
            (field) =>
                canonicalV3(value[field]) != canonicalV3(expected[field]),
          ) ||
          value['scope'] is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['scope'] as String)) {
        issue('capture_link_invalid');
        return true;
      }
      final completion = value['completion_key'], item = value['queue_item_id'];
      final ownershipHold = value['ownership_unconfirmed_event_id'];
      if (ownershipHold != null) {
        final hold = ownershipHold is String
            ? await view.read('$v3OwnershipUnconfirmed$ownershipHold')
            : null;
        final tracking = ownershipHold is String
            ? await view.read('tracking:$ownershipHold')
            : null;
        final original = ownershipHold is String
            ? await v3HeldOriginal(view, ownershipHold, includeAwaiting: true)
            : null;
        final witness = hold ?? (tracking?['observation'] as Map?);
        if (ownershipHold is! String ||
            completion != null ||
            item != null ||
            (original == null && tracking == null) ||
            witness?['journal_event_id'] != observation.eventId ||
            witness?['journal_revision'] != observation.revision ||
            witness?['raw_sha256'] != observation.rawSha ||
            witness?['supplement_sha256'] != observation.wireSupplementSha) {
          issue('ownership_capture_original_invalid');
        }
        return true;
      }
      final superseded = value['server_superseded_event_id'];
      if (superseded != null) {
        final j = journal.single;
        final resolved = value['resolved_queue_item_id'];
        final tracking = superseded is String
            ? await validatedV3ServerSuperseded(view, superseded)
            : null;
        final owner = tracking?['account_id'];
        if (superseded is! String ||
            owner is! String ||
            completion != null ||
            item != null ||
            (resolved != null && resolved is! String) ||
            j['project_namespace'] is! String ||
            j['dataset_key'] is! String ||
            j['local_dataset_id'] is! String ||
            j['consent_grant_id'] is! String ||
            j['contributor_fingerprint'] != normalContributor(owner)) {
          issue('server_superseded_capture_invalid');
          return true;
        }
        final uploadScope = ShareUploadScope(
          projectNamespace: j['project_namespace'] as String,
          ownerId: owner,
          datasetKey: j['dataset_key'] as String,
          localDatasetId: j['local_dataset_id'] as String,
          consentGrantId: j['consent_grant_id'] as String,
        );
        if (scope !=
                v3StateScope(
                  owner: owner,
                  dataset: uploadScope.datasetKey,
                  local: uploadScope.localDatasetId,
                ) ||
            value['scope'] != normalObligationScope(uploadScope) ||
            await normalSupersededEventForObservation(
                  view,
                  uploadScope,
                  observation,
                  originalEventId: superseded,
                ) !=
                superseded) {
          issue('server_superseded_capture_invalid');
        }
        if (resolved is String) {
          final queueScope = key.substring(
            'capture_link:'.length,
            key.length - journalId.length - 1,
          );
          final queue = await rows(
            'v3_source_queue',
            'scope=? AND item_id=?',
            [queueScope, resolved],
            columns: ['source_id', 'identity', 'delivery'],
          );
          if (queue.isNotEmpty &&
              (queue.single['source_id'] != observation.sourceId ||
                  queue.single['delivery'] != 'superseded' ||
                  queue.single['identity'] !=
                      v3SourceIdentity(
                        sourceId: observation.sourceId,
                        state: 'ready',
                        rawSha256: observation.rawSha,
                        supplementSha256: observation.wireSupplementSha,
                      ))) {
            issue('server_superseded_capture_invalid');
          }
        }
        return true;
      }
      if (completion is String) {
        if (!completion.startsWith('completion_ref:') ||
            await view.read(completion) == null) {
          issue('unsupported_capture_completion_missing');
        }
      }
      if (item is String) {
        final queueScope = key.substring(
          'capture_link:'.length,
          key.length - journalId.length - 1,
        );
        final q = await rows(
          'v3_source_queue',
          'scope=? AND item_id=?',
          [queueScope, item],
          columns: [
            'scope',
            'item_id',
            'source_id',
            'identity',
            'source_state',
          ],
        );
        if (q.isNotEmpty &&
            (q.single['source_id'] != observation.sourceId ||
                q.single['identity'] !=
                    v3SourceIdentity(
                      sourceId: observation.sourceId,
                      state: 'ready',
                      rawSha256: observation.rawSha,
                      supplementSha256: observation.wireSupplementSha,
                    ))) {
          issue('capture_queue_invalid');
        }
        if (q.isEmpty) {
          final link = await view.read(
            'intent_item:${v3Hash(queueScope)}:$item',
          );
          if (link == null) issue('unsupported_capture_queue_missing');
        }
      }
      if (completion is! String && item is! String) {
        issue('capture_link_invalid');
      }
      return true;
    }
    if (key.startsWith('handoff:')) {
      final saved = V3Settlement.fromJson(value);
      if (!saved.durable ||
          key !=
              'handoff:${saved.eventId}:${v3Hash(saved.scope)}:${saved.itemId}') {
        issue('handoff_identity_invalid');
        return true;
      }
      if (saved.observation.state == 'ready') {
        if (saved.kind == 'serverSuperseded' &&
            !await matchesV3ServerSupersededSettlement(view, saved)) {
          issue('server_superseded_handoff_invalid');
          return true;
        }
        final original = await view.read(saved.reference);
        Map<String, Object?>? event;
        if (original?['event'] is Map) {
          event = (original!['event'] as Map).cast<String, Object?>();
        }
        if (original?['events'] is List) event = v3SingleFrozenEvent(original!);
        if (event == null) {
          for (final prefix in ['batch:', 'qbatch:', 'superseded:']) {
            final body = await view.read('$prefix${saved.eventId}');
            if (body?['events'] is List) {
              event = v3SingleFrozenEvent(body!);
              break;
            }
          }
        }
        if (event == null) {
          issue('unsupported_handoff_origin_missing');
          return true;
        }
        if (event['event_id'] != saved.eventId ||
            !saved.observation.matches(event)) {
          issue('handoff_event_invalid');
        }
      } else if (!v3FinalSourceStates.contains(saved.observation.state) ||
          saved.kind != 'finalNonDelivery' ||
          saved.reference != 'source:${saved.identity}') {
        issue('handoff_source_invalid');
      }
      return true;
    }
    return false;
  }

  Future<void> preparedRoot(String scope, String key) async {
    final view = _FrozenReadState(db, scope, this), head = await view.read(key);
    if (head == null) {
      issue('prepared_head_missing');
      return;
    }
    final event = (head['event'] as Map?)?.cast<String, Object?>();
    if (event == null ||
        event['source_report_id'] is! String ||
        event['event_id'] is! String ||
        event['source_revision'] is! int ||
        head['revision'] != event['source_revision']) {
      issue('prepared_head_shape');
      return;
    }
    if ((event['metadata'] as Map?)?['collection_purpose'] == 'campaign') {
      inactive++;
    }
    validateV3RawEvents({
      'events': [event],
    });
    final source = event['source_report_id'] as String;
    await sourceReferences(
      view,
      event,
      headNamespace: key.substring(5, key.length - source.length),
    );
  }

  Future<RecoveryFrozenSnapshot> inspect() async {
    try {
      secureInventory();
      await authorityTuple();
      await captureUseHistory();
      await retainedEvidenceInventory();
      statePresent = tables.contains('v3_client_state');
      if (statePresent) {
        final columns = await db.rawQuery('PRAGMA table_info(v3_client_state)');
        if (!{
          'scope',
          'key',
          'value',
        }.every((n) => columns.any((c) => c['name'] == n))) {
          issue('unsupported_state_schema');
        } else {
          if ((await db.rawQuery(
            "SELECT 1 FROM v3_client_state WHERE scope IS NULL OR key IS NULL OR scope='' OR key='' OR typeof(scope)<>'text' OR typeof(key)<>'text' LIMIT 1",
          )).isNotEmpty) {
            issue('state_address_invalid');
          }
          rowCount =
              (await db.rawQuery(
                    'SELECT COUNT(*) n FROM v3_client_state',
                  )).single['n']
                  as int;
          var afterScope = '', afterKey = '';
          while (true) {
            final page = await db.rawQuery(
              "SELECT scope,key FROM v3_client_state WHERE (scope>? OR (scope=? AND key>?)) ORDER BY scope,key LIMIT 20",
              [afterScope, afterScope, afterKey],
            );
            if (page.isEmpty) break;
            for (final row in page) {
              final scope = row['scope'] as String, key = row['key'] as String;
              if (scope.isEmpty || key.isEmpty) {
                await _FrozenReadState(db, scope, this).read(key);
                continue;
              }
              try {
                if (key.startsWith('batch:') ||
                    key.startsWith('adopted_batch:') ||
                    key.startsWith('qbatch:') ||
                    key.startsWith('superseded:') ||
                    key.startsWith('renewal:') ||
                    key.startsWith('renewal_history:')) {
                  await bodyRoot(scope, key, key.startsWith('renewal'));
                } else if (key.startsWith('receipt_due:') ||
                    key.startsWith('tracking:') ||
                    key.startsWith('ack:') ||
                    key.startsWith('qack:') ||
                    key.startsWith('receipt:')) {
                  final id = key.substring(key.indexOf(':') + 1);
                  final view = _FrozenReadState(db, scope, this);
                  final value = await view.read(key);
                  if (key.startsWith('receipt_due:') &&
                      value?['report_state'] == true) {
                    await adoptedDueRoot(view, id, value!);
                    continue;
                  }
                  if (await view.read('batch:$id') == null &&
                      await view.read('renewal:$id') == null &&
                      await view.read('qbatch:$id') == null &&
                      await view.read('superseded:$id') == null) {
                    await trackingRoot(scope, id);
                  }
                } else if (key.startsWith('quarantined:') ||
                    key.startsWith('observation:') ||
                    key.startsWith('intent_item:') ||
                    key.startsWith('settlement:')) {
                  await originalReferenceRoot(scope, key);
                } else if (key.startsWith('head:')) {
                  await preparedRoot(scope, key);
                } else if (key.startsWith('completion_ref:')) {
                  await completionRoot(scope, key);
                }
              } on FormatException {
                issue('frozen_correlation_invalid');
              } on TypeError {
                issue('frozen_shape_invalid');
              }
            }
            afterScope = page.last['scope'] as String;
            afterKey = page.last['key'] as String;
          }
          afterScope = '';
          afterKey = '';
          while (true) {
            final page = await db.rawQuery(
              'SELECT scope,key FROM v3_client_state WHERE scope>? OR (scope=? AND key>?) ORDER BY scope,key LIMIT 20',
              [afterScope, afterScope, afterKey],
            );
            if (page.isEmpty) break;
            for (final row in page) {
              final scope = row['scope'] as String, key = row['key'] as String;
              final referenceId = _id('v3_client_state', 'scope=? AND key=?', [
                scope,
                key,
              ], null);
              if (refs.containsKey(referenceId)) continue;
              final value = await _FrozenReadState(db, scope, this).read(key);
              if (value == null || value['_v3_decode_error'] != null) {
                issue('remaining_state_invalid', referenceId);
              } else {
                try {
                  if (!await remainingReference(scope, key, value)) {
                    issue('unsupported_remaining_state', referenceId);
                  }
                } on FormatException {
                  issue('remaining_reference_invalid', referenceId);
                } on TypeError {
                  issue('remaining_reference_invalid', referenceId);
                }
              }
            }
            afterScope = page.last['scope'] as String;
            afterKey = page.last['key'] as String;
          }
        }
      }
      await retainedQueueInventory();
    } on FormatException {
      issue('source_format_invalid');
    } catch (_) {
      issue('source_unreadable');
    }
    final kind = issues.any((i) => i.code == 'source_unreadable')
        ? RecoveryFrozenDisposition.unreadable
        : issues.any((i) => i.code.startsWith('unsupported'))
        ? RecoveryFrozenDisposition.unsupported
        : issues.isNotEmpty
        ? RecoveryFrozenDisposition.invalid
        : unknown > 0
        ? RecoveryFrozenDisposition.remoteUnknown
        : refs.isEmpty &&
              useRows == 0 &&
              secure!._raw.values.every((v) => v == null)
        ? RecoveryFrozenDisposition.empty
        : RecoveryFrozenDisposition.coherent;
    return RecoveryFrozenSnapshot._(
      sourceRevision: newUuidV4(),
      disposition: kind,
      authorityDigest: authority,
      frozenDigest: v3Hash({
        'secure': secureDigests,
        for (final e
            in (refs.entries.toList()..sort((a, b) => a.key.compareTo(b.key))))
          e.key: e.value.digest,
      }),
      references: refs,
      secureReferenceDigests: secureDigests,
      bounds: bounds,
      bodies: bodies,
      issues: issues,
      stateTablePresent: statePresent,
      frozenRequestCount: requests,
      remoteUnknownCount: unknown,
      preservedInactiveCount: inactive,
      observedStateRowCount: rowCount,
      observedUseTraceRows: useRows,
    );
  }
}
