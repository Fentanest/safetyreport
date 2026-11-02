// GR-N: exact normal-lane tracking + durable ACK + published bound receipt.
library;

import 'package:sqflite/sqflite.dart';
import '../v3/wire.dart' show v3Hash, validateV3Ack;
import '../v3/metadata.dart' show compactV3Ack;
import 'reconcile_gc_schema.dart';
import 'reconcile_gc_rules.dart';
import 'reconcile_gc.dart';

/// Only this SQL verifier can construct a normal proof. A raw GcEvidence or
/// flags-only test adapter cannot confer content resolution authority.
final class VerifiedNormalProof extends GcEvidence {
  const VerifiedNormalProof._(Map<String, Object?> ref) : super('GR-N', ref);
}

class V3ReceiptGcEvidence implements GcNormalEvidence {
  const V3ReceiptGcEvidence();
  Future<Map<String, Object?>?> _row(
    DatabaseExecutor tx,
    String scope,
    String key,
  ) async {
    final rows = await tx.query(
      gcStateTable,
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
    return rows.isEmpty
        ? null
        : decodeGcObject(rows.single['value'] as String).value;
  }

  Future<bool> _present(DatabaseExecutor tx, String scope, String key) async =>
      (await tx.query(
        gcStateTable,
        columns: ['key'],
        where: 'scope=? AND key=?',
        whereArgs: [scope, key],
      )).isNotEmpty;
  @override
  Future<GcEvidence?> verify(
    DatabaseExecutor tx,
    String scope,
    String eventId,
    GcTuple tuple,
  ) => verifyPinned(tx, scope, eventId, tuple);
  Future<VerifiedNormalProof?> verifyPinned(
    DatabaseExecutor tx,
    String scope,
    String eventId,
    GcTuple tuple, {
    Map<String, Object?>? pinned,
  }) async {
    final raw = (await tx.query(
      gcStateTable,
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'qbatch:$eventId'],
    ));
    final marker = (await tx.query(
      gcStateTable,
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'quarantined:$eventId'],
    ));
    if (raw.isEmpty || marker.isEmpty) return null;
    final t = decodeQuarantineTarget(
      stateScope: scope,
      eventId: eventId,
      qbatchRaw: raw.single['value'] as String,
      markerRaw: marker.single['value'] as String,
    );
    if (t == null ||
        tuple.sourceReportKey != t.sourceKey ||
        tuple.contentRevision != t.sourceRevision ||
        tuple.raw != t.rawSha256 ||
        tuple.supp != t.supplementSha256) {
      return null;
    }
    if (pinned != null && !isUuid4(pinned['e2_event_id'])) return null;
    final tracks = await tx.query(
      gcStateTable,
      columns: ['key', 'value'],
      where: pinned == null
          ? "scope=? AND substr(key,1,9)='tracking:'"
          : 'scope=? AND key=?',
      whereArgs: pinned == null
          ? [scope]
          : [scope, 'tracking:${pinned['e2_event_id']}'],
      orderBy: 'key',
    );
    for (final row in tracks) {
      final id = (row['key'] as String).substring(9);
      if (!isUuid4(id) || id == eventId) continue;
      final tr = decodeGcObject(row['value'] as String).value;
      if (tr == null) continue;
      final ackRow = validGcTracking(tr, t, id, normal: true);
      if (ackRow == null) continue;
      if (await _present(tx, scope, 'quarantined:$id') ||
          await _present(tx, scope, 'superseded:$id')) {
        continue;
      }
      final fullAck = await _row(tx, scope, 'ack:$id');
      if (fullAck == null || !gcSchemaValid('ack.schema.json', fullAck)) {
        continue;
      }
      try {
        validateV3Ack(fullAck, {
          'request_id': tr['request_id'],
          'events': [tr['event']],
        }, tr['request_digest'] as String);
      } on FormatException {
        continue;
      }
      if (v3Hash(compactV3Ack(fullAck)) !=
          v3Hash(compactV3Ack(tr['ack'] as Map))) {
        continue;
      }
      final receipt = await _row(tx, scope, 'receipt:$id');
      if (receipt == null ||
          !gcSchemaValid('receipt-query-response.schema.json', {
            'protocol': 3,
            'results': [receipt],
          })) {
        continue;
      }
      final content = gcObject(receipt['content']);
      if (receipt['_validated'] != true ||
          receipt['_ack_bound'] != true ||
          receipt['attested'] != true ||
          receipt['state'] != 'published' ||
          receipt['event_id'] != id ||
          !isUuid(receipt['receipt_id']) ||
          receipt['receipt_id'] != ackRow['receipt_id'] ||
          !isHex64(receipt['_binding']) ||
          receipt['_binding'] != v3Hash(tr['binding']) ||
          !receipt.containsKey('_head_namespace') ||
          receipt['_head_namespace'] != '' ||
          content == null ||
          !isPosInt(content['content_revision']) ||
          !isHex64(content['source_report_key']) ||
          !isHex64(content['raw_sha256']) ||
          !isHex64(content['supplement_sha256']) ||
          v3Hash(content) != v3Hash(ackRow['content'])) {
        continue;
      }
      final ref = <String, Object?>{
        'e2_event_id': id,
        'request_id': tr['request_id'],
        'request_digest': tr['request_digest'],
        'ack_digest': v3Hash(tr['ack']),
        'receipt_id': receipt['receipt_id'],
        'receipt_content_digest': v3Hash(content),
        'binding_digest': v3Hash(tr['binding']),
        'tracking_digest': v3Hash({
          for (final f in [
            'event_id',
            'event',
            'account_id',
            'dataset_key',
            'binding',
            'request_id',
            'request_digest',
            'purpose',
            'head_namespace',
          ])
            f: tr[f],
        }),
      };
      if (pinned != null &&
          (pinned.length != ref.length ||
              ref.entries.any((e) => pinned[e.key] != e.value))) {
        return null;
      }
      return VerifiedNormalProof._(Map.unmodifiable(ref));
    }
    return null;
  }
}
