import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../upload/share_upload_service.dart';
import 'metadata.dart';
import 'persistence.dart';
import 'wire.dart';

String normalObligationScope(ShareUploadScope scope) => v3Hash({
  'namespace': scope.projectNamespace,
  'owner': scope.ownerId,
  'dataset': scope.datasetKey,
  'local': scope.localDatasetId,
  'grant': scope.consentGrantId,
});
String normalContributor(String owner) => sha256
    .convert(utf8.encode('sr-community-account|v1|$owner'))
    .toString()
    .substring(0, 32);

const normalJournalScope = '''j.project_namespace=? AND j.local_dataset_id=?
  AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?''';
List<Object?> normalJournalArgs(ShareUploadScope scope) => [
  scope.projectNamespace,
  scope.localDatasetId,
  scope.datasetKey,
  normalContributor(scope.ownerId),
  scope.consentGrantId,
];

/// Hashes and original observation facts only; raw JSON remains in personal DB.
class NormalObservation {
  const NormalObservation({
    required this.sourceId,
    required this.eventId,
    required this.revision,
    required this.rawSha,
    required this.supplementSha,
    required this.capturedAt,
    required this.trigger,
    required this.binding,
    required this.fetchedAt,
    required this.rawSource,
  });
  final String sourceId, eventId, rawSha, supplementSha, capturedAt, trigger;
  final int revision;
  final Map<String, Object?> binding;
  final String fetchedAt, rawSource;
  factory NormalObservation.fromRow(Map<String, Object?> row) =>
      NormalObservation(
        sourceId: row['source_report_id'] as String,
        eventId: row['event_id'] as String,
        revision: row['source_revision'] as int,
        rawSha: row['raw_sha256'] as String,
        supplementSha: row['supplement_sha256'] as String,
        capturedAt: row['captured_at'] as String,
        trigger: row['capture_trigger'] as String,
        fetchedAt: row['raw_fetched_at'] as String,
        rawSource: row['raw_source'] as String,
        binding: {
          for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
            k: row[k],
        },
      );
}

/// Original immutable observation fields written by the normal capture link.
/// Shared with readonly history inspection; this contains no send permission.
Map<String, Object?> normalCaptureLinkObservationFields(
  NormalObservation observation,
) => {
  'journal_event_id': observation.eventId,
  'journal_revision': observation.revision,
  'source_id': observation.sourceId,
  'raw_sha256': observation.rawSha,
  'supplement_sha256': observation.supplementSha,
  'original_binding': observation.binding,
  'captured_at': observation.capturedAt,
  'capture_trigger': observation.trigger,
};

const normalObservationColumns =
    '''j.event_id,j.source_report_id,j.source_revision,
  j.captured_at,j.capture_trigger,j.connection_id,j.consent_grant_id,j.writer_epoch,
  json_extract(j.raw_event_json,'\$.raw.sha256') raw_sha256,
  json_extract(j.raw_event_json,'\$.raw.fetched_at') raw_fetched_at,
  json_extract(j.raw_event_json,'\$.raw.source') raw_source,
  json_extract(j.raw_event_json,'\$.supplement_sha256') supplement_sha256''';

Future<NormalObservation?> readNormalObservation(
  DatabaseExecutor db,
  ShareUploadScope scope,
  String source,
) async {
  final rows = await db.rawQuery(
    '''SELECT $normalObservationColumns,
      j.personal_save_state,j.eligible,j.blocked_reason
    FROM source_journal j WHERE $normalJournalScope AND j.source_report_id=?
    ORDER BY j.source_revision DESC LIMIT 1''',
    [...normalJournalArgs(scope), source],
  );
  if (rows.isEmpty) return null;
  final row = rows.single;
  if (row['personal_save_state'] != 'saved' ||
      row['blocked_reason'] != null ||
      row['raw_sha256'] == null ||
      row['raw_fetched_at'] == null ||
      row['raw_source'] == null ||
      row['supplement_sha256'] == null) {
    return null;
  }
  return NormalObservation.fromRow(row);
}

/// Do not search old equal-content ACKs. A->B->A is a new observation even if
/// the intermediate B never obtained an ACK. Failed personal saves are not B.
Future<bool> normalLineageChanged(
  DatabaseExecutor db,
  V3State state,
  ShareUploadScope scope,
  NormalObservation observation,
  String originEvent,
) async {
  final origin = await state.read('observation:$originEvent');
  final originalRevision = origin?['journal_revision'];
  if (originalRevision is! int) return true; // no inferred historical lineage
  if (originalRevision > observation.revision) return true;
  final originJournal = origin?['journal_event_id'];
  if (originJournal is! String ||
      (await db.rawQuery(
        'SELECT 1 FROM source_journal j WHERE $normalJournalScope AND j.event_id=? AND j.source_revision=? AND j.source_report_id=?',
        [
          ...normalJournalArgs(scope),
          originJournal,
          originalRevision,
          observation.sourceId,
        ],
      )).isEmpty) {
    return true;
  }
  final rows = await db.rawQuery(
    '''SELECT 1 FROM source_journal j WHERE
    $normalJournalScope AND j.source_report_id=? AND j.source_revision>?
    AND j.source_revision<=? AND j.personal_save_state<>'failed'
    AND (json_extract(j.raw_event_json,'\$.raw.sha256') IS NOT ?
      OR json_extract(j.raw_event_json,'\$.supplement_sha256') IS NOT ?) LIMIT 1''',
    [
      ...normalJournalArgs(scope),
      observation.sourceId,
      originalRevision,
      observation.revision,
      observation.rawSha,
      observation.supplementSha,
    ],
  );
  return rows.isNotEmpty;
}

/// Returns a POINTER to original evidence, not a new success/ACK/settlement.
/// Each call revalidates the origin, receipt, latest head and journal lineage.
Future<Map<String, Object?>?> normalCompletionReference({
  required DatabaseExecutor db,
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  bool reuploadRequired = false,
  bool excluded = false,
}) async {
  if (reuploadRequired || excluded) return null;
  final head = await state.read('head:${observation.sourceId}');
  final event = head?['event'];
  if (event is! Map ||
      event['event_id'] is! String ||
      event['raw'] is! Map ||
      event['source_report_id'] != observation.sourceId ||
      (event['raw'] as Map)['sha256'] != observation.rawSha ||
      event['supplement_sha256'] != observation.supplementSha ||
      event['source_revision'] != head?['revision']) {
    return null;
  }
  final id = event['event_id'] as String;
  final revision = (await state.read('rev:${observation.sourceId}'))?['max'];
  // Another lane may have observed newer content. An older normal head is
  // never the current source merely because today's bytes happen to match it.
  if (revision is! int || revision != event['source_revision']) return null;
  if (await v3IsInactive(state, id) ||
      await state.read('repair:$id') != null ||
      await state.read('blocked:$id') != null ||
      await normalLineageChanged(db, state, scope, observation, id)) {
    return null;
  }
  final witness = await state.read('observation:$id');
  final journalId = witness?['journal_event_id'];
  if (journalId is! String) return null;
  // The old producer's namespace/owner/dataset/local/grant must be evidenced,
  // not filled in from today's status. Exact binding is allowed to be older.
  final journal = await db.rawQuery(
    '''SELECT j.event_id FROM source_journal j WHERE
    $normalJournalScope AND j.event_id=? AND j.source_revision=?
    AND j.source_report_id=? AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
    AND json_extract(j.raw_event_json,'\$.raw.sha256')=?
    AND json_extract(j.raw_event_json,'\$.supplement_sha256')=?''',
    [
      ...normalJournalArgs(scope),
      journalId,
      witness?['journal_revision'],
      observation.sourceId,
      observation.rawSha,
      observation.supplementSha,
    ],
  );
  if (journal.isEmpty) return null;
  Map<String, Object?>? receipt;
  String originKey, receiptKey;
  Map<String, Object?> binding;
  String? requestId, digest;
  final tracking = await state.read('tracking:$id');
  if (tracking != null) {
    if (tracking['purpose'] != 'upload' ||
        tracking['account_id'] != scope.ownerId ||
        tracking['dataset_key'] != scope.datasetKey ||
        tracking['binding'] is! Map ||
        tracking['event'] is! Map) {
      return null;
    }
    binding = (tracking['binding'] as Map).cast<String, Object?>();
    final original = tracking['event'] as Map;
    if (original['event_id'] != id ||
        original['source_report_id'] != observation.sourceId ||
        (original['raw'] as Map?)?['sha256'] != observation.rawSha ||
        original['supplement_sha256'] != observation.supplementSha ||
        original['source_revision'] != event['source_revision']) {
      return null;
    }
    originKey = 'tracking:$id';
    receiptKey = 'receipt:$id';
    receipt = await state.read(receiptKey);
    requestId = tracking['request_id'] as String?;
    digest = tracking['request_digest'] as String?;
    final ack = tracking['ack'];
    if (ack is! Map ||
        ack['protocol'] != 3 ||
        ack['request_id'] != requestId ||
        ack['request_digest'] != digest ||
        ack['results'] is! List ||
        (ack['results'] as List).length != 1) {
      return null;
    }
    final row = (ack['results'] as List).single;
    if (row is! Map ||
        row['event_id'] != id ||
        row['durable'] != true ||
        row['attested'] != true ||
        row['receipt_id'] != receipt?['receipt_id'] ||
        ![
          'stored',
          'duplicate',
          'attestation_promoted',
        ].contains(row['status']) ||
        row['content'] is! Map ||
        (row['content'] as Map)['content_revision'] !=
            event['source_revision'] ||
        (row['content'] as Map)['raw_sha256'] != observation.rawSha ||
        (row['content'] as Map)['supplement_sha256'] !=
            observation.supplementSha ||
        (row['content'] as Map)['source_report_key'] !=
            v3SourceKey(observation.sourceId)) {
      return null;
    }
  } else {
    // C may have no ACK/tracking. The actual discovered receipt and immutable
    // original batch together are its origin evidence, never a synthetic ACK.
    final recovered = await state.read('binding_recovery:$id');
    final batch = await state.read('batch:$id');
    if (recovered == null ||
        batch == null ||
        recovered['receipt'] is! Map ||
        batch['account_id'] != scope.ownerId ||
        batch['dataset_key'] != scope.datasetKey ||
        batch['purpose'] != 'upload' ||
        recovered['request_digest'] != v3HashForRequest(batch) ||
        recovered['request_id'] != batch['request_id']) {
      return null;
    }
    binding = compactV3Binding(batch);
    receipt = validatedRecoveredReceipt(batch, recovered, id);
    if (receipt == null) return null;
    originKey = 'batch:$id';
    receiptKey = 'binding_recovery:$id';
    requestId = batch['request_id'] as String?;
    digest = recovered['request_digest'] as String?;
  }
  final content = receipt?['content'];
  if (binding['consent_grant_id'] != scope.consentGrantId ||
      requestId == null ||
      digest == null ||
      receipt?['_validated'] != true ||
      receipt?['attested'] != true ||
      !['published', 'not_public'].contains(receipt?['state']) ||
      receipt?['event_id'] != id ||
      receipt?['receipt_id'] is! String ||
      content is! Map ||
      content['source_report_key'] != v3SourceKey(observation.sourceId) ||
      content['raw_sha256'] != observation.rawSha ||
      content['supplement_sha256'] != observation.supplementSha ||
      content['content_revision'] != event['source_revision']) {
    return null;
  }
  return {
    'scope': normalObligationScope(scope),
    'source_id': observation.sourceId,
    'journal_event_id': observation.eventId,
    'journal_revision': observation.revision,
    'raw_sha256': observation.rawSha,
    'supplement_sha256': observation.supplementSha,
    'origin_event_id': id,
    'origin_key': originKey,
    'receipt_key': receiptKey,
    'receipt_id': receipt!['receipt_id'],
    'request_id': requestId,
    'request_digest': digest,
    'source_revision': event['source_revision'],
    'original_binding': binding,
  };
}

Future<bool> validateNormalCompletionReference({
  required DatabaseExecutor db,
  required V3State state,
  required ShareUploadScope scope,
  required NormalObservation observation,
  required Map<String, Object?> reference,
  bool reuploadRequired = false,
  bool excluded = false,
}) async {
  final live = await normalCompletionReference(
    db: db,
    state: state,
    scope: scope,
    observation: observation,
    reuploadRequired: reuploadRequired,
    excluded: excluded,
  );
  return live != null && jsonEncode(live) == jsonEncode(reference);
}
