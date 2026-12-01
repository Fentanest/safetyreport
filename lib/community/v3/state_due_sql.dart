import 'metadata.dart';
import 'persistence.dart';
import 'ownership_pending.dart';

// A receipt-less result has no receipt to schedule even if its local evidence
// is damaged. Only the Dart evidence validator can authorize settlement.
const _serverSupersededCandidate = '''COALESCE(
  json_extract(t.value,'\$.disposition')='serverSuperseded'
  OR (json_extract(t.value,'\$.ack.results[0].status')='superseded'
    AND json_extract(t.value,'\$.ack.results[0].receipt_id') IS NULL),0)''';

final _receiptPollingFinished = '''COALESCE(
  json_type(r.value,'\$._validated')='true' AND (
    json_extract(r.value,'\$.state') IN (${v3NonPollingReceiptStates.map((state) => "'$state'").join(',')})
    OR (json_extract(r.value,'\$.state')='published' AND json_type(r.value,'\$.attested')='true')
  ),0)''';

/// Aggregate compact receipt facts in SQLite. Full raw heads never enter Dart
/// just to decide when a timer should wake. This is not upload authority.
Future<DateTime?> sqlV3HeadDue(V3State state, DateTime now) async {
  final sql = state as SqlBacked;
  final heads =
      '''WITH heads AS (
    SELECT json_extract(h.value,'\$.event.event_id') id,
      COALESCE(a.value,json_extract(t.value,'\$.ack')) ack_json,r.value receipt_json,c.key recovery_key
    FROM v3_client_state h
    LEFT JOIN v3_client_state a ON a.scope=h.scope AND a.key='ack:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state t ON t.scope=h.scope AND t.key='tracking:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state r ON r.scope=h.scope AND r.key='receipt:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state c ON c.scope=h.scope AND c.key='binding_recovery:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state q ON q.scope=h.scope AND q.key='quarantined:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state s ON s.scope=h.scope AND s.key='superseded:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state b ON b.scope=h.scope AND b.key='blocked:'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state u ON u.scope=h.scope AND u.key='$v3OwnershipUnconfirmed'||json_extract(h.value,'\$.event.event_id')
    LEFT JOIN v3_client_state n ON n.scope=h.scope AND n.key='renewal:'||json_extract(h.value,'\$.event.event_id')
    WHERE h.scope=? AND h.key>='head:' AND h.key<'head;' AND h.key NOT GLOB 'head:campaign:*'
      AND length(CAST(h.value AS BLOB))<=3145728 AND json_type(h.value,'\$.event')='object'
      AND COALESCE(json_extract(h.value,'\$.event.metadata.collection_purpose'),'')<>'campaign'
      AND COALESCE(json_extract(t.value,'\$.purpose'),'')<>'campaign'
      AND q.key IS NULL AND s.key IS NULL AND b.key IS NULL AND u.key IS NULL
      AND NOT COALESCE(json_extract(n.value,'\$.code') IN ('ownership_blocked','ownership_rebuild_required','ownership_refresh_required'),0)
      AND NOT $_serverSupersededCandidate
      AND NOT $_receiptPollingFinished
      AND NOT COALESCE(json_array_length(COALESCE(a.value,json_extract(t.value,'\$.ack')),'\$.results')=1 AND json_extract(COALESCE(a.value,json_extract(t.value,'\$.ack')),'\$.results[0].status')='rejected',0)
  ) ''';
  final rows = await sql.executor.rawQuery(
    '''${heads}SELECT MIN(CASE WHEN ack_json IS NULL THEN ? ELSE COALESCE(json_extract(receipt_json,'\$._next_poll_ms'),?) END) due
    FROM heads WHERE NOT(ack_json IS NULL AND recovery_key IS NOT NULL)''',
    [sql.stateScope, now.millisecondsSinceEpoch, now.millisecondsSinceEpoch],
  );
  int? due = rows.single['due'] as int?;
  // ACK-less C needs its original immutable body/digest + the SAME receipt
  // validator as normal completion. It is rare and remains bounded by pages.
  var after = '';
  while (true) {
    final page = await sql.executor.rawQuery(
      "${heads}SELECT DISTINCT id FROM heads WHERE ack_json IS NULL AND recovery_key IS NOT NULL AND id>? ORDER BY id LIMIT 200",
      [sql.stateScope, after],
    );
    if (page.isEmpty) break;
    for (final row in page) {
      final id = row['id'].toString(),
          body = await state.read('batch:${row['id']}');
      if (body == null ||
          validatedRecoveredReceipt(
                body,
                await state.read('binding_recovery:$id'),
                id,
              ) ==
              null) {
        final at = now.millisecondsSinceEpoch;
        if (due == null || at < due) due = at;
      }
    }
    after = page.last['id'].toString();
  }
  return due == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(due, isUtc: true);
}

Future<DateTime?> sqlV3ReceiptDue(SqlBacked state, DateTime now) async {
  final rows = await state.executor.rawQuery(
    '''SELECT MIN(COALESCE(json_extract(d.value,'\$.ms'),?)) due
    FROM v3_client_state d
    LEFT JOIN v3_client_state r ON r.scope=d.scope AND r.key='receipt:'||substr(d.key,13)
    LEFT JOIN v3_client_state t ON t.scope=d.scope AND t.key='tracking:'||substr(d.key,13)
    LEFT JOIN v3_client_state q ON q.scope=d.scope AND q.key='quarantined:'||substr(d.key,13)
    LEFT JOIN v3_client_state s ON s.scope=d.scope AND s.key='superseded:'||substr(d.key,13)
    WHERE d.scope=? AND d.key>='receipt_due:' AND d.key<'receipt_due;'
      AND q.key IS NULL AND s.key IS NULL
      AND COALESCE(json_extract(d.value,'\$.report_state'),0)<>1
      AND NOT $_serverSupersededCandidate
      AND COALESCE(json_extract(t.value,'\$.purpose'),'')<>'campaign'
      AND COALESCE(json_extract(r.value,'\$._head_namespace'),'') NOT LIKE 'campaign:%'
      AND NOT $_receiptPollingFinished''',
    [now.millisecondsSinceEpoch, state.stateScope],
  );
  final due = rows.single['due'] as int?;
  return due == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(due, isUtc: true);
}

/// Candidate IDs only, no raw head/tracking maps. The caller rechecks every
/// mutation through its original common writer. A pass repairs at most 200.
Future<List<String>> sqlV3ReceiptRepairs(SqlBacked state) async {
  final rows = await state.executor.rawQuery('''WITH ids AS (
      SELECT substr(key,9) id FROM v3_client_state WHERE scope=? AND key>='receipt:' AND key<'receipt;'
      UNION SELECT substr(key,10) FROM v3_client_state WHERE scope=? AND key>='tracking:' AND key<'tracking;'
    ), evidence AS (
      SELECT i.id,d.key due_key,
        (q.key IS NOT NULL OR s.key IS NOT NULL OR c.key IS NOT NULL
          OR $_serverSupersededCandidate
          OR COALESCE(json_extract(t.value,'\$.purpose')='campaign',0)
          OR COALESCE(json_extract(r.value,'\$._head_namespace') LIKE 'campaign:%',0)
          OR $_receiptPollingFinished
          OR COALESCE(json_array_length(t.value,'\$.ack.results')=1 AND json_extract(t.value,'\$.ack.results[0].status')='rejected',0)) terminal,
        (json_type(t.value,'\$.event')='object' OR json_type(r.value,'\$._source_report_id')='text') usable
      FROM ids i
      LEFT JOIN v3_client_state r ON r.scope=? AND r.key='receipt:'||i.id
      LEFT JOIN v3_client_state t ON t.scope=? AND t.key='tracking:'||i.id
      LEFT JOIN v3_client_state d ON d.scope=? AND d.key='receipt_due:'||i.id
      LEFT JOIN v3_client_state q ON q.scope=? AND q.key='quarantined:'||i.id
      LEFT JOIN v3_client_state s ON s.scope=? AND s.key='superseded:'||i.id
      LEFT JOIN v3_client_state c ON c.scope=? AND c.key='campaign_target_for:'||i.id
      WHERE COALESCE(json_extract(d.value,'\$.report_state'),0)<>1
    ) SELECT id FROM evidence WHERE (terminal AND due_key IS NOT NULL) OR (NOT terminal AND due_key IS NULL AND usable)
    ORDER BY id LIMIT 200''', List.filled(8, state.stateScope));
  return [for (final row in rows) row['id'] as String];
}

/// Ordered bounded pages for receipt polling. The caller still applies all
/// original origin/ACK/ownership checks before allocating one of its 20 slots.
Stream<MapEntry<String, Map<String, Object?>>> sqlV3ReceiptDueEntries(
  SqlBacked state, {
  required int nowMs,
  required Set<String> freshIds,
}) async* {
  int? lastMs;
  var after = '';
  final fresh = [for (final id in freshIds.take(20)) 'receipt_due:$id'];
  while (true) {
    final page = await state.executor.rawQuery(
      '''SELECT key,COALESCE(json_extract(value,'\$.ms'),0) ms FROM v3_client_state
      WHERE scope=? AND key>='receipt_due:' AND key<'receipt_due;'
      AND COALESCE(json_extract(value,'\$.report_state'),0)<>1
      AND (COALESCE(json_extract(value,'\$.ms'),0)<=? ${fresh.isEmpty ? '' : 'OR key IN (${List.filled(fresh.length, '?').join(',')})'})
      ${lastMs == null ? '' : "AND (COALESCE(json_extract(value,'\$.ms'),0)>? OR (COALESCE(json_extract(value,'\$.ms'),0)=? AND key>?))"}
      ORDER BY ms,key LIMIT 200''',
      [
        state.stateScope,
        nowMs,
        ...fresh,
        if (lastMs != null) ...[lastMs, lastMs, after],
      ],
    );
    if (page.isEmpty) return;
    for (final row in page) {
      yield MapEntry(row['key'] as String, {'ms': row['ms']});
    }
    after = page.last['key'] as String;
    lastMs = page.last['ms'] as int;
  }
}
