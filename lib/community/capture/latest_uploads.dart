// Shared report-level scope for the panel and connection-delay notice.
// Keep history as evidence; count only the latest saved, eligible report.
const latestUploadFrom =
    ' FROM report_latest l JOIN source_journal j ON j.event_id=l.event_id'
    ' LEFT JOIN outbox o ON o.event_id=j.event_id'
    ' WHERE l.local_dataset_id=? AND j.local_dataset_id=l.local_dataset_id'
    ' AND j.source_report_id=l.source_report_id AND j.project_namespace=?'
    ' AND j.dataset_key IS ? AND j.contributor_fingerprint IS ?'
    " AND j.consent_grant_id IS ? AND j.eligible=1 AND j.personal_save_state='saved'";
