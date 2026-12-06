import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

// Shared report-level scope for the panel and connection-delay notice.
// Keep history as evidence; count the latest saved report of any status.
// D528·D542: 비완료 신고도 서버 백업 대상이므로 eligible 로 거르지 않는다.
const latestUploadFrom =
    ' FROM report_latest l JOIN source_journal j ON j.event_id=l.event_id'
    ' LEFT JOIN outbox o ON o.event_id=j.event_id'
    ' WHERE l.local_dataset_id=? AND j.local_dataset_id=l.local_dataset_id'
    ' AND j.source_report_id=l.source_report_id AND j.project_namespace=?'
    ' AND j.dataset_key IS ? AND j.contributor_fingerprint IS ?'
    " AND j.consent_grant_id IS ? AND j.personal_save_state='saved'";

/// SQL suffix for legacy outbox counts using the `o` alias.
/// A handoff can retain a terminal row, and SQLite can reuse its physical ID.
Future<String> legacyTerminalOutboxExclusion(DatabaseExecutor db) async {
  final table = await db.rawQuery(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='legacy_outbox_disposition'",
  );
  if (table.isEmpty) return '';
  const event =
      "json_extract(CASE WHEN json_valid(d.value) "
      "THEN d.value END,'\$.descriptor.event_id')";
  return " AND o.event_id NOT IN (SELECT $event "
      "FROM legacy_outbox_disposition d "
      "WHERE d.decision IN ('sealed','closed_stored','closed_unsent') "
      "AND $event IS NOT NULL)";
}
