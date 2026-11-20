import 'wire.dart' show v3SourceKey;
import 'package:sqflite/sqflite.dart';
import '../upload/share_upload_service.dart';
import 'normal_observation.dart';
import 'persistence.dart';

class NormalUploadBacklog {
  const NormalUploadBacklog({
    required this.owed,
    required this.completed,
    required this.published,
    required this.blocked,
    required this.awaitingPersonalSave,
    this.oldest,
    this.unconfirmed = 0,
  });
  final int owed, completed, published, blocked, awaitingPersonalSave;
  final int unconfirmed;
  final String? oldest;
  int get pending => owed - completed - blocked - unconfirmed;
}

/// Durable source obligations, not counts from the most recent HTTP run. A
/// read error propagates. Only compact hashes/IDs leave SQL in bounded pages.
/// Without a current authenticated owner, completion cannot be inferred.
Future<NormalUploadBacklog> readNormalUploadBacklog({
  required DatabaseExecutor db,
  required String namespace,
  required String local,
  required Map<String, Object?> context,
  String? owner,
  String? collectedJobKey,
}) async {
  final stateScope = owner == null
      ? null
      : v3StateScope(
          owner: owner,
          dataset: context['dataset_key'],
          local: local,
        );
  final hasState =
      stateScope != null &&
      (await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
      )).isNotEmpty;
  final state = hasState ? SqlV3State.readOnly(db, stateScope) : null;
  final scope = owner == null
      ? null
      : ShareUploadScope(
          projectNamespace: namespace,
          ownerId: owner,
          datasetKey: context['dataset_key'] as String,
          localDatasetId: local,
          consentGrantId: context['consent_grant_id'] as String,
        );
  var after = '',
      owed = 0,
      completed = 0,
      published = 0,
      blocked = 0,
      awaiting = 0,
      unconfirmed = 0;
  String? oldest;
  while (true) {
    final rows = await db.rawQuery(
      '''SELECT $normalObservationColumns,j.personal_save_state,j.blocked_reason
      FROM source_journal j WHERE j.project_namespace=? AND j.local_dataset_id=?
      AND j.dataset_key=? AND j.contributor_fingerprint=? AND j.consent_grant_id=?
      AND (? IS NULL OR EXISTS(SELECT 1 FROM meta cp JOIN source_journal witness
        ON json_valid(cp.value) AND witness.event_id=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_event_id')
        AND witness.source_revision=json_extract(CASE WHEN json_valid(cp.value) THEN cp.value ELSE '{}' END,'\$.journal_revision')
        AND witness.personal_save_state='saved' AND witness.source_report_id=j.source_report_id
        AND witness.project_namespace=j.project_namespace AND witness.local_dataset_id=j.local_dataset_id
        AND witness.dataset_key=j.dataset_key AND witness.contributor_fingerprint=j.contributor_fingerprint
        AND witness.consent_grant_id=j.consent_grant_id WHERE cp.key=?||j.source_report_id))
      AND j.source_report_id>? AND NOT EXISTS(SELECT 1 FROM source_journal newer
        WHERE newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
        AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
        AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
        AND newer.source_revision>j.source_revision)
      ORDER BY j.source_report_id COLLATE BINARY LIMIT 200''',
      [
        namespace,
        local,
        context['dataset_key'],
        context['contributor_fingerprint'],
        context['consent_grant_id'],
        collectedJobKey,
        collectedJobKey == null ? null : '$collectedJobKey:collected:',
        after,
      ],
    );
    if (rows.isEmpty) break;
    after = rows.last['source_report_id'] as String;
    for (final row in rows) {
      owed++;
      if (row['personal_save_state'] != 'saved') {
        awaiting++;
        continue;
      }
      if (row['blocked_reason'] != null) {
        blocked++;
        continue;
      }
      final captured = row['captured_at'] as String;
      var complete = false;
      final observation = NormalObservation.tryRead(row);
      if (state != null && scope != null && observation != null) {
        final reference = await normalCompletionReference(
          db: db,
          state: state,
          scope: scope,
          observation: observation,
        );
        complete = reference != null;
        if (reference != null) {
          final stored = await state.read(reference['receipt_key'] as String);
          final receipt =
              reference['receipt_key'].toString().startsWith(
                'binding_recovery:',
              )
              ? (stored?['receipt'])
              : stored;
          if (receipt is Map && receipt['state'] == 'published') published++;
        }
      }
      if (!complete && state != null && scope != null) {
        final pointer = await state.read(
          'completion_ref:${normalObligationScope(scope)}:${v3SourceKey(row['source_report_id'] as String)}',
        );
        if ((pointer != null &&
                pointer['journal_event_id'] == row['event_id'] &&
                pointer['journal_revision'] == row['source_revision'] &&
                pointer['raw_sha256'] == row['raw_sha256'] &&
                pointer['supplement_sha256'] == row['supplement_sha256']) ||
            (row['raw_sha256'] is String &&
                row['supplement_sha256'] is String &&
                row['raw_fetched_at'] is String &&
                row['raw_source'] is String &&
                (await normalSupersededEventForObservation(
                          state,
                          scope,
                          NormalObservation.fromRow(row),
                        ) !=
                        null ||
                    await normalOwnershipHoldForObservation(
                          state,
                          scope,
                          NormalObservation.fromRow(row),
                        ) !=
                        null))) {
          // The exact current observation once referenced evidence which can
          // no longer be validated. Keep K and expose confirmation required;
          // an obsolete pointer for a newer observation is just ordinary K.
          unconfirmed++;
        }
      }
      if (complete) {
        completed++;
      } else if (oldest == null || captured.compareTo(oldest) < 0) {
        oldest = captured;
      }
    }
  }
  return NormalUploadBacklog(
    owed: owed,
    completed: completed,
    published: published,
    blocked: blocked,
    awaitingPersonalSave: awaiting,
    unconfirmed: unconfirmed,
    oldest: oldest,
  );
}
