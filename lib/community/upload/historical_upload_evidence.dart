import 'package:sqflite/sqflite.dart';
import '../v3/normal_observation.dart';
import '../v3/persistence.dart';
import 'share_upload_service.dart';

/// Read-only classification, never a receipt/ACK or permission. Released v3
/// queues lacked grant/namespace identity. Such a row is not silently complete
/// just because the new queue is empty. A known other-grant/retired origin is
/// outside this job; a current normal journal classifies its source separately.
/// The old row/body is preserved. No raw body leaves SQLite and no personal ID
/// scan, queue production, network or scheduling occurs here.
Future<int> unconfirmedHistoricalSources(
  DatabaseExecutor db,
  ShareUploadScope scope,
) async {
  final tables = (await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('v3_source_queue','v3_client_state')",
  )).map((r) => r['name']).toSet();
  if (tables.isEmpty) return 0;
  final hasState = tables.contains('v3_client_state'),
      hasQueue = tables.contains('v3_source_queue');
  final proof = hasState
      ? '''SELECT json_extract(value,'\$.events[0].source_report_id') source_id,json_extract(value,'\$.consent_grant_id') grant_id,json_extract(value,'\$.purpose') purpose
      FROM v3_client_state WHERE scope=? AND key GLOB 'batch:*' AND json_valid(value)
        AND json_extract(value,'\$.account_id')=? AND json_extract(value,'\$.dataset_key')=?
      UNION ALL SELECT json_extract(value,'\$.event.source_report_id'),json_extract(value,'\$.binding.consent_grant_id'),json_extract(value,'\$.purpose')
      FROM v3_client_state WHERE scope=? AND key GLOB 'tracking:*' AND json_valid(value)
        AND json_extract(value,'\$.account_id')=? AND json_extract(value,'\$.dataset_key')=?'''
      : 'SELECT NULL source_id,NULL grant_id,NULL purpose WHERE 0';
  final legacy = hasQueue
      ? "SELECT source_id FROM v3_source_queue WHERE scope=? AND delivery IN ('pending','delivered')"
      : 'SELECT NULL source_id WHERE 0';
  // Materialize the raw proofs once and aggregate them per source exactly once.
  // Reusing an inlined proof CTE inside four correlated EXISTS made every
  // historical row rescan and JSON-parse v3_client_state (O(N²), ~58s for
  // 3,268 rows). The aggregate keeps the same row-level contract while the
  // main scan is a single O(N) LEFT JOIN over the materialized sets.
  final rows = await db.rawQuery(
    '''WITH proofs_raw AS MATERIALIZED ($proof),
    proofs AS MATERIALIZED (
      SELECT source_id,
        MAX(grant_id IS NOT NULL AND grant_id<>?) has_other_grant,
        MAX(grant_id=? AND purpose='upload') has_current_upload,
        MAX(purpose='campaign') has_campaign,
        MAX(purpose='upload') has_any_upload
      FROM proofs_raw WHERE source_id IS NOT NULL GROUP BY source_id
    ), historical AS (
      $legacy UNION SELECT source_id FROM proofs_raw WHERE grant_id=? AND purpose='upload'
    ) SELECT COUNT(*) n FROM historical h
      LEFT JOIN proofs p ON p.source_id=h.source_id
      WHERE typeof(h.source_id)='text' AND h.source_id<>''
      AND NOT EXISTS(SELECT 1 FROM source_journal j WHERE $normalJournalScope AND j.source_report_id=h.source_id)
      AND NOT (COALESCE(p.has_other_grant,0) AND NOT COALESCE(p.has_current_upload,0))
      AND NOT (COALESCE(p.has_campaign,0) AND NOT COALESCE(p.has_any_upload,0))''',
    [
      if (hasState) ...[
        v3StateScope(
          owner: scope.ownerId,
          dataset: scope.datasetKey,
          local: scope.localDatasetId,
        ),
        scope.ownerId,
        scope.datasetKey,
        v3StateScope(
          owner: scope.ownerId,
          dataset: scope.datasetKey,
          local: scope.localDatasetId,
        ),
        scope.ownerId,
        scope.datasetKey,
      ],
      scope.consentGrantId,
      scope.consentGrantId,
      if (hasQueue)
        '${scope.ownerId}/${scope.datasetKey}/${scope.localDatasetId}',
      scope.consentGrantId,
      ...normalJournalArgs(scope),
    ],
  );
  return rows.single['n'] as int;
}
