# optlink-4.3 — Q1 fixed source coverage

Read RECOVERY-QA.md Q1 coverage rules first. This is the normative complete subsource
catalog; JSON twin intake-source-coverage.json is consumed by schema/tooling. Source
refs O=OWNER,U=UPLOAD,D=CONTROL Dart,K=Kotlin. Heads/actual file SHA are in JSON;
worktree code can include ongoing changes, so SHA records the bytes read, not a claim
all producer implementations already satisfy this contract. No production code edited.

| Aggregate read key (wire version1) | Required sources / exact locations |
|---|---|
| `canonicalUuid` | `sql.uuid`: community.meta:db_incarnation |
| `personalAccountChangePhase` | `personal.phase`: personal.sync_meta:official_account_change_phase_v1; `personal.restart`: personal.sync_meta:official_account_restart_required |
| `personalAccountChangePending` | `personal.pending`: personal.sync_meta:official_account_change_pending; `meta.shared_change`: community.meta:official_account_change_shared_scope_v1 |
| `sharedJournal` | `sql.source_journal`: community.sql:source_journal; `sql.outbox`: community.sql:outbox; `sql.report_latest`: community.sql:report_latest; `sql.report_latest_staging`: community.sql:report_latest_staging; `sql.detail_status`: community.sql:detail_status; `sql.upload_runs`: community.sql:upload_runs; `sql.schedule_runs`: community.sql:schedule_runs; `sql.rebuild_jobs`: community.sql:rebuild_jobs; `sql.rebuild_items`: community.sql:rebuild_items; `sql.upload_control`: community.sql:upload_control; `sql.raw_backfill_items`: community.sql:raw_backfill_items; `sql.raw_backfill_supplements`: community.sql:raw_backfill_supplements; `sql.raw_body_blobs`: community.sql:raw_body_blobs; `sql.v3_batch_head`: community.v3_client_state:batch:*,qbatch:*,superseded:*,renewal:*,head:* including quarantined/retired signed campaign bodies;ALL scopes; `sql.v3_queue`: community.v3_source_queue:all rows/scopes; `sql.v3_cursor`: community.v3_source_cursor:all scopes; `sql.legacy_outbox_disposition`: community.sql:legacy_outbox_disposition;all old scopes; `sql.legacy_outbox_handoff`: community.sql:legacy_outbox_handoff;all old scopes; `sql.legacy_outbox_handoff_items`: community.sql:legacy_outbox_handoff_items;all old scopes; `sql.legacy_outbox_deferred_scan`: community.sql:legacy_outbox_deferred_scan;all old scopes; `sql.legacy_outbox_scan`: community.sql:legacy_outbox_scan;all old scopes; `meta.capture_processing`: meta:raw_backfill,raw_backfill_retry,raw_login_manual,raw_login_pauses,offline_capture,ingest_status,raw_contract_scope,writer_reconnect_pending_v1,consent_catchup:*,ccm:*,v3_status:*,manifest_scope,fine_estimate_resend_*,rebuild_* |
| `sharedReceipt` | `sql.legacy_outbox_history`: community.sql:legacy_outbox_history;all versions/scopes; `sql.legacy_outbox_resolution`: community.sql:legacy_outbox_resolution;all versions/scopes; `sql.v3_ack_receipt`: v3_client_state:ack:*,qack:*,late_ack:*,receipt:*,receipt_due:*,tracking:*,completion_ref:*;orphan references also included; `meta.receipts`: community.meta:raw_receipt:*,deletion_pending:* |
| `sharedContext` | `sql.context`: community.sql:context(all ids); `secure.connection`: secure:community_connection_v1 |
| `sharedAuthAuthority` | `sql.auth_authority`: community.sql:auth_authority; `sql.auth_preparation`: community.sql:auth_transition_preparation |
| `sharedAccessEvidence` | `secure.consent_history`: secure:community_consent_history_v1:* (all accounts); `secure.session`: secure:community_session_v1; `secure.pending_login`: secure:community_pending_login_v1; `secure.consumed_callback`: secure:community_consumed_callback_v1; `secure.attestation_pending`: secure:community_v3_attestation_pending;raw SINGLE {scope,value} slot per key;all namespaces; `secure.upload_session`: secure:community_v3_upload_session;raw SINGLE {scope,value} slot per key;all namespaces; `secure.session_wait`: secure:community_v3_session_wait_*;raw SINGLE {scope,value} slot per key;all namespaces; `secure.session_rejected`: secure:community_v3_session_rejected_*;raw SINGLE {scope,value} slot per key;all namespaces; `prefs.shared_access`: prefs:community_gate_cache_v1,community_processing_identity_v1,community_access_revision_v1,community_server_consent_lock,community_client_account_lock_v1,communityOwnerQuarantined;(D249) sharing_had_valid_consent_v1,setup_progress.last,setup_progress.done,setup_progress.rejected,attestation_issue_v3:*,v3_corr:*,diagnostics_last_attempt:*,diagnostics_retry:*,diagnostics_quota:*,diagnostics_health_pending:*,diagnostics_health_override:* (owner segment ≠ unbound); `meta.access`: meta:access_explicit_denial_v1,access_denial_revision_v1,revoke_pending,work_generation,source_generation,sharing_capture_origin_v1; `meta.progress`: meta:progress_report.last,progress_report.maintenance,progress_report.result,client_notice |
| `exchangeHistory` | `file.exchange`: personal DB .exchange.json/.tmp,.exchange-good-*,.exchange-recovery*;owner account-change referenced recovery artifacts; `meta.dataset_exchange`: community.meta:dataset_history,next_revision;personal sync_meta:pc_import_current:*,legacy_reset,change receipts/witnesses |
| `recoveryHistory` | `sql.shared_leases`: community.sql:leases; `sql.retired_campaign`: supported old campaign_runs/attempts/attempt_items/attempt_source/campaign_reconcile_rec;old control-feature SQL/state; `sql.v3_remaining`: v3_client_state:ALL keys not assigned batch/head/ACK/receipt/tracking groups;all scopes; `inventory.unclassified`: whole community SQL catalog/meta + secure community_* remaining keys (OWNER namespaces only) |
| `creatorReceipt` | `owner.creation`: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; `native.creation`: native control first-creation/publication/recovery lineage markers in native namespace |
| `activationTrace` | `file.control_history`: native control original family/quarantine manifests/.new/.bak/.complete/intake/recovery journal and stage histories; `owner.activation`: CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; `native.activation`: native original activation/approved candidate/source approval lineage; `native.attestation_key`: AndroidKeyStore community_attestation_ec_v1(+supported app storage namespace aliases); `native.sequence_inventory`: noBackup/community_attestation/sequence-* ALL scopes + .bak/.new/.creation.json*/.unacknowledged-*; `native.issuance_probe`: files/attestation_spike.{config.json,outbox.json,result.json,token,hash};prefs attestation_spike/work_id; `native.shared_work`: [transferable,D247] community_native_work prefs definition:*/schema:*/result/task rows/diagnostics_last_engine;[noBackup,D2D-decisive] known community-task WorkManager registrations in androidx.work.workdb; `native.shared_worklogs`: work_logs/state.json(+bak/new),YYYY-MM-DD.jsonl:explicit sharing/attestation/task categories only; `native.original_control_rows`: original control SQLite participant/permit/barrier/operation_receipt/request_head/request_stream/request_producer/intent/delivery/unit_retry/pending_outcome/evaluation_event BEFORE ProcessGone clearing; `native.unclassified`: remaining original native control/attestation/shared-work namespaces; unknown files/aliases/unsupported remnants |
| `currentGenerationTrace` | `owner.current_generation`: CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent; `native.current_generation`: native original creator/recovery/candidate version/epoch intake markers |
| `nativeValidControlRow` | `native.control_valid_row`: original control main+committed WAL supported row1(snapshot for iOS) |

## Exhaustive subsource inventory and predicates

| Source ID → aggregate | Original source / reader | Positive evidence; neutral creation distinction | Code references |
|---|---|---|---|
| `sql.uuid` → canonicalUuid | community.meta:db_incarnation / OWNER | **positive:** any valid existing canonical UUID; **neutral:** supported virgin schema with no UUID; missing required-existing UUID is malformed; (optlink-4.9 D246) the single meta.db_incarnation written by this device's own failed v2.7.5 bootstrap, under ALL CREATION-SCOPE §5.2 conditions, is reported absent; any other lineage/trace → present | O:lib/services/control_bootstrap_inspection.dart:234; D:lib/community/auth/auth_commit_fence.dart:332 |
| `personal.phase` → personalAccountChangePhase | personal.sync_meta:official_account_change_phase_v1 / OWNER | **positive:** valid nonempty phase/op/target, including completed retained receipt; **neutral:** key truly absent only | O:lib/services/local_db_service.dart:570 |
| `personal.restart` → personalAccountChangePhase | personal.sync_meta:official_account_restart_required / OWNER | **positive:** actual restart-required transition marker; **neutral:** absent or supported false/no-operation default only | O:lib/services/local_db_service.dart:551 |
| `personal.pending` → personalAccountChangePending | personal.sync_meta:official_account_change_pending / OWNER | **positive:** nonempty supported pending; **neutral:** absent only | O:lib/services/local_db_service.dart:552 |
| `sql.source_journal` → sharedJournal | community.sql:source_journal / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:29 |
| `sql.outbox` → sharedJournal | community.sql:outbox / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:41 |
| `sql.report_latest` → sharedJournal | community.sql:report_latest / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:47 |
| `sql.report_latest_staging` → sharedJournal | community.sql:report_latest_staging / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:51 |
| `sql.detail_status` → sharedJournal | community.sql:detail_status / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:54 |
| `sql.upload_runs` → sharedJournal | community.sql:upload_runs / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:59 |
| `sql.schedule_runs` → sharedJournal | community.sql:schedule_runs / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:65 |
| `sql.rebuild_jobs` → sharedJournal | community.sql:rebuild_jobs / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:73 |
| `sql.rebuild_items` → sharedJournal | community.sql:rebuild_items / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:81 |
| `sql.upload_control` → sharedJournal | community.sql:upload_control / UPLOAD pure reader | **positive:** any valid retained capture/attempt/reference/job/control row; not proof native ever bound; **neutral:** empty supported table/schema only | U:lib/community/community_store.dart:108 |
| `sql.raw_backfill_items` → sharedJournal | community.sql:raw_backfill_items / UPLOAD pure reader | **positive:** any retained backfill/capture artifact row; malformed or orphan linkage rejects; **neutral:** empty supported table only | U:lib/community/backfill_store.dart:6 |
| `sql.raw_backfill_supplements` → sharedJournal | community.sql:raw_backfill_supplements / UPLOAD pure reader | **positive:** any retained backfill/capture artifact row; malformed or orphan linkage rejects; **neutral:** empty supported table only | U:lib/community/backfill_store.dart:9 |
| `sql.raw_body_blobs` → sharedJournal | community.sql:raw_body_blobs / UPLOAD pure reader | **positive:** any retained backfill/capture artifact row; malformed or orphan linkage rejects; **neutral:** empty supported table only | U:lib/community/backfill_store.dart:10 |
| `sql.v3_batch_head` → sharedJournal | community.v3_client_state:batch:*,qbatch:*,superseded:*,renewal:*,head:* including quarantined/retired signed campaign bodies;ALL scopes / UPLOAD pure reader | **positive:** signed/frozen body or event/head reference; unknown/decode-error rejects; **neutral:** no matching rows; positively decoded unsigned-local drafts are not F but remain captured use where other sources show it | U:lib/community/v3/persistence.dart:261; U:lib/community/v3/upload.dart:768; U:lib/community/v3/upload.dart:788; U:lib/community/v3/recovery_frozen_snapshot.dart:576 |
| `sql.v3_queue` → sharedJournal | community.v3_source_queue:all rows/scopes / UPLOAD pure reader | **positive:** event-bound/handoff/delivered/ACK/grant/original-proof reference or actual retained capture row; **neutral:** empty table; mere table declaration not use | U:lib/community/v3/source_queue.dart:263 |
| `sql.v3_cursor` → sharedJournal | community.v3_source_cursor:all scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/source_queue.dart:263; U:lib/community/v3/source_queue.dart:297 |
| `sql.legacy_outbox_disposition` → sharedJournal | community.sql:legacy_outbox_disposition;all old scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:221; U:lib/community/v3/legacy_outbox.dart:1372; U:lib/community/v3/legacy_outbox.dart:1617 |
| `sql.legacy_outbox_handoff` → sharedJournal | community.sql:legacy_outbox_handoff;all old scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:224; U:lib/community/v3/legacy_outbox.dart:1372; U:lib/community/v3/legacy_outbox.dart:1617 |
| `sql.legacy_outbox_handoff_items` → sharedJournal | community.sql:legacy_outbox_handoff_items;all old scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:1596; U:lib/community/v3/legacy_outbox.dart:1372; U:lib/community/v3/legacy_outbox.dart:1617 |
| `sql.legacy_outbox_deferred_scan` → sharedJournal | community.sql:legacy_outbox_deferred_scan;all old scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:228; U:lib/community/v3/legacy_outbox.dart:1372; U:lib/community/v3/legacy_outbox.dart:1617 |
| `sql.legacy_outbox_scan` → sharedJournal | community.sql:legacy_outbox_scan;all old scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:227; U:lib/community/v3/legacy_outbox.dart:1372; U:lib/community/v3/legacy_outbox.dart:1617; U:lib/community/v3/legacy_outbox.dart:1429; U:lib/community/v3/legacy_outbox.dart:1450 |
| `sql.legacy_outbox_history` → sharedReceipt | community.sql:legacy_outbox_history;all versions/scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:225 |
| `sql.legacy_outbox_resolution` → sharedReceipt | community.sql:legacy_outbox_resolution;all versions/scopes / UPLOAD pure reader | **positive:** any retained cursor/sweep/classification/handoff/history row produced by actual shared scan/capture/outbox processing, even unsigned and without signature,event_bound or ACK; attempt/history,not proof past bound; **neutral:** supported empty schema and row absent ONLY; no code-proven initialization-only row sentinel exists; unknown provenance/format rejects | U:lib/community/v3/legacy_outbox.dart:226 |
| `sql.v3_ack_receipt` → sharedReceipt | v3_client_state:ack:*,qack:*,late_ack:*,receipt:*,receipt_due:*,tracking:*,completion_ref:*;orphan references also included / UPLOAD pure reader | **positive:** any ACK/receipt/tracking/debt/reference, including inactive old scope; **neutral:** no matching rows; never hide old scope or inactive marker | U:lib/community/v3/metadata.dart:65; U:lib/community/v3/upload.dart:768; U:lib/community/v3/recovery_frozen_snapshot.dart:868 |
| `meta.receipts` → sharedReceipt | community.meta:raw_receipt:*,deletion_pending:* / UPLOAD pure reader | **positive:** actual acknowledgement/deletion obligation; **neutral:** no matching rows | U:lib/community/raw_backfill_runtime.dart:1090; U:lib/community/capture/server_completed.dart:145 |
| `sql.context` → sharedContext | community.sql:context(all ids) / OWNER | **positive:** any actual active/inactive context/binding history row; (Q1) NO context row at all is also a trace (v2.7.5 consent-revoke deletes it); **neutral:** no rows; schema alone not context; (D250) ONLY the single id=1 inactive row with every identity column NULL and inactive_reason in creationScope49.intakeValueRules; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent | U:lib/community/community_store.dart:23; O:lib/community/auth/shared_scope_assessment.dart:206 |
| `sql.auth_authority` → sharedAuthAuthority | community.sql:auth_authority / OWNER | **positive:** any supported authority row, including logged_out/reauth/transitioning/last_completed; **neutral:** absence allowed only by supported virgin schema; required-existing missing is malformed; (S2 round 2, D252) the single login-stable row of creationScope49.intakeValueRules.consentedNotLinked.loginResidue.authAuthority, ONLY under its condition | D:lib/community/auth/auth_commit_fence.dart:322 |
| `sql.auth_preparation` → sharedAuthAuthority | community.sql:auth_transition_preparation / OWNER | **positive:** any preparation op/descriptor/generation row even without auth_authority; **neutral:** empty/normal not-yet-created table for supported version only; (S2 round 2, D252) the single row paired with that authority row (loginResidue.authPreparation) | D:lib/community/auth/auth_product_lifecycle.dart:164; O:lib/services/control_bootstrap_inspection.dart:264 |
| `meta.shared_change` → personalAccountChangePending | community.meta:official_account_change_shared_scope_v1 / OWNER | **positive:** change_id/target/remote disposition or retained change receipt; must not ignore when personal phase absent; **neutral:** absent only | O:lib/services/control_bootstrap_inspection.dart:292; O:lib/community/auth/shared_scope_assessment.dart:13 |
| `secure.consent_history` → sharedAccessEvidence | secure:community_consent_history_v1:* (all accounts) / OWNER | **positive:** any valid consent/denial/revoke/grant history slot; **neutral:** no matching keys only; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent | U:lib/community/consent_history.dart:25 |
| `secure.session` → sharedAccessEvidence | secure:community_session_v1 / OWNER | **positive:** any valid retained session/login/callback record (not a native-bound assertion); **neutral:** raw key absent only; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent | O:lib/services/app_prefs_keys.dart:54; O:lib/services/community_auth_service.dart:155 |
| `secure.pending_login` → sharedAccessEvidence | secure:community_pending_login_v1 / OWNER | **positive:** any valid retained session/login/callback record (not a native-bound assertion); **neutral:** raw key absent only; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent; (S2) present per intakeValueRules.pendingLogin | O:lib/services/app_prefs_keys.dart:54; O:lib/services/community_auth_service.dart:155 |
| `secure.consumed_callback` → sharedAccessEvidence | secure:community_consumed_callback_v1 / OWNER | **positive:** any valid retained session/login/callback record (not a native-bound assertion); **neutral:** raw key absent only; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent; (S2 round 2) present per intakeValueRules.consumedCallback | O:lib/services/app_prefs_keys.dart:54; O:lib/services/community_auth_service.dart:155 |
| `secure.connection` → sharedContext | secure:community_connection_v1 / OWNER | **positive:** any supported connection record; **neutral:** raw key absent only | U:lib/community/gate/community_gate.dart:411 |
| `secure.attestation_pending` → sharedAccessEvidence | secure:community_v3_attestation_pending;raw SINGLE {scope,value} slot per key;all namespaces / UPLOAD pure reader | **positive:** any valid slot even different scope; pending request = nonempty remoteUnknown; invalid slot rejects; **neutral:** raw key absent only; do not load(currentScope),discard or recoverReadErrors | U:lib/community/v3/persistence.dart:14; U:lib/community/v3/persistence.dart:905; U:lib/community/v3/persistence.dart:947 |
| `secure.upload_session` → sharedAccessEvidence | secure:community_v3_upload_session;raw SINGLE {scope,value} slot per key;all namespaces / UPLOAD pure reader | **positive:** any valid slot even different scope; pending request = nonempty remoteUnknown; invalid slot rejects; **neutral:** raw key absent only; do not load(currentScope),discard or recoverReadErrors | U:lib/community/v3/persistence.dart:14; U:lib/community/v3/persistence.dart:905; U:lib/community/v3/persistence.dart:947 |
| `secure.session_wait` → sharedAccessEvidence | secure:community_v3_session_wait_*;raw SINGLE {scope,value} slot per key;all namespaces / OWNER | **positive:** any valid slot even different scope; pending request = nonempty remoteUnknown; invalid slot rejects; **neutral:** raw key absent only; do not load(currentScope),discard or recoverReadErrors | U:lib/community/v3/persistence.dart:14; U:lib/community/v3/persistence.dart:905; U:lib/community/v3/persistence.dart:947 |
| `secure.session_rejected` → sharedAccessEvidence | secure:community_v3_session_rejected_*;raw SINGLE {scope,value} slot per key;all namespaces / OWNER | **positive:** any valid slot even different scope; pending request = nonempty remoteUnknown; invalid slot rejects; **neutral:** raw key absent only; do not load(currentScope),discard or recoverReadErrors | U:lib/community/v3/persistence.dart:14; U:lib/community/v3/persistence.dart:905; U:lib/community/v3/persistence.dart:947 |
| `prefs.shared_access` → sharedAccessEvidence | prefs:community_gate_cache_v1,community_processing_identity_v1,community_access_revision_v1,community_server_consent_lock,community_client_account_lock_v1,communityOwnerQuarantined;(D249) sharing_had_valid_consent_v1,setup_progress.last,setup_progress.done,setup_progress.rejected,attestation_issue_v3:*,v3_corr:*,diagnostics_last_attempt:*,diagnostics_retry:*,diagnostics_quota:*,diagnostics_health_pending:*,diagnostics_health_override:* (owner segment ≠ unbound) / OWNER | **positive:** valid actual binding/decision/tombstone/denial or positive revision/lock; retained revoke counts; (D249) any recorded setup-progress stage/rejection, valid-consent history, per-account attestation issue, v3 run correlation, per-account diagnostics state; (D250) any gate-cache/access-revision value outside creationScope49.intakeValueRules; **neutral:** absent/supported zero revision or false default only; invalid cache not absence; (D250) ONLY the exact gate-cache/access-revision values in creationScope49.intakeValueRules; (D249) diagnostics keys whose owner segment is 'unbound'; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent | U:lib/community/gate/access_evidence.dart:17; U:lib/community/gate/community_gate.dart:2012; O:lib/services/app_prefs_keys.dart:63; U:lib/community/sharing/sharing_status.dart:257; U:lib/community/report/setup_progress_reporter.dart:17; U:lib/community/attestation/attestation_issue.dart:40; U:lib/community/v3/run_identity.dart:450; U:lib/community/diagnostics/diagnostics_delivery.dart:171; prefs-key-classification.json |
| `meta.access` → sharedAccessEvidence | meta:access_explicit_denial_v1,access_denial_revision_v1,revoke_pending,work_generation,source_generation,sharing_capture_origin_v1,ownership_upload:<hex64>,ownership_upload:<hex64>:snapshot,ownership_upload:<hex64>:snapshot_meta / OWNER | **positive:** actual denial/revoke/bound capture origin or advanced generation; a stored revocation tombstone is history even if LocalCaptureOrigin.none for current-use API; (S2 round 2) any ownership upload control/snapshot other than the initial allowed/revision-0/empty shape; **neutral:** absent/valid zero numeric revision or proven initial unbound-local default ONLY; revocation tombstone is NOT absent; (D250) access_explicit_denial_v1=kakao_required with its access_denial_revision_v1 integer pair, per creationScope49.intakeValueRules; (D252) the consented-not-linked values in creationScope49.intakeValueRules.consentedNotLinked, ONLY while every link/upload/revoke trace reads absent; (S2 round 2, D252) the three initial ownership_upload values of loginResidue.ownershipUpload, ONLY under its condition | U:lib/community/gate/access_evidence.dart:21; U:lib/community/soft_reset.dart:164; U:lib/community/sharing/sharing_status.dart:20; U:lib/community/sharing/sharing_status.dart:111; U:lib/community/sharing/sharing_assembly.dart:378; U:lib/community/ownership/admission.dart:9 |
| `meta.capture_processing` → sharedJournal | meta:raw_backfill,raw_backfill_retry,raw_login_manual,raw_login_pauses,offline_capture,ingest_status,raw_contract_scope,writer_reconnect_pending_v1,consent_catchup:*,ccm:*,v3_status:*,manifest_scope,fine_estimate_resend_*,rebuild_* / UPLOAD pure reader | **positive:** actual job/status/attempt/scope/reconnect/debt with referenced records; old scopes included; **neutral:** absent; only exact supported no-job initialized state with no reference may be neutral; (S2 round 2, D252) ingest_status of exactly the cachedIngestStatus shape in loginResidue.ingestStatus, ONLY under its condition | U:lib/community/capture/reconnect_outbox.dart:6; U:lib/community/capture/fine_estimate_resend.dart:21; U:lib/community/consent_catchup.dart:145; U:lib/community/raw_backfill_runtime.dart:145 |
| `meta.progress` → sharedAccessEvidence | meta:progress_report.last,progress_report.maintenance,progress_report.result,client_notice / UPLOAD pure reader | **positive:** actual sharing/progress/report request/result/maintenance obligation or server notice; **neutral:** absent; exact no-work default only when code format proves it, no generic empty JSON fallback | U:lib/community/report/progress_reporter.dart:19; U:lib/community/client_notice.dart:93 |
| `file.exchange` → exchangeHistory | personal DB .exchange.json/.tmp,.exchange-good-*,.exchange-recovery*;owner account-change referenced recovery artifacts / OWNER | **positive:** actual publish/rollback/recovery intent,target/hash/result or orphan original op; **neutral:** no artifacts; automatic ordinary pre-upgrade personal backup alone excluded | O:lib/services/local_database_exchange.dart:46; O:lib/services/local_database_exchange.dart:103; O:lib/services/local_database_exchange.dart:201 |
| `meta.dataset_exchange` → exchangeHistory | community.meta:dataset_history,next_revision;personal sync_meta:pc_import_current:*,legacy_reset,change receipts/witnesses / OWNER | **positive:** nonempty dataset rotation/history,advanced source revision,actual imported/changed dataset or change receipt/witness; **neutral:** initial dataset_history=[],next_revision=1,plain personal owner/login/report rows not shared-use evidence | U:lib/community/community_store.dart:233; O:lib/services/local_db_service.dart:523; O:lib/services/local_db_service.dart:527; O:lib/services/official_account_change.dart:524 |
| `sql.shared_leases` → recoveryHistory | community.sql:leases / OWNER | **positive:** recognized shared/consent/upload/change/recovery lease or its pending obligation; **neutral:** empty table; proven pure personal_sync lease not sharing trace but actual owner exclusion still enforced; unknown lease role rejects | U:lib/community/community_store.dart:72; U:lib/community/consent_history.dart:41 |
| `sql.retired_campaign` → recoveryHistory | supported old campaign_runs/attempts/attempt_items/attempt_source/campaign_reconcile_rec;old control-feature SQL/state / UPLOAD pure reader | **positive:** any retained execution/rec/proof/outcome/reference row; retained does not reactivate removed features; **neutral:** empty supported old schema only; unknown retired format rejects | U:lib/community/campaign/campaign_store.dart:121; U:lib/community/campaign/reconcile_rec_store.dart:18 |
| `sql.v3_remaining` → recoveryHistory | v3_client_state:ALL keys not assigned batch/head/ACK/receipt/tracking groups;all scopes / UPLOAD pure reader | **positive:** known ownership/hold/quarantine/resume/signing/request/debt/old campaign state row; **neutral:** no rows; unsupported key/value rejects rather than empty | U:lib/community/v3/persistence.dart:261; U:lib/community/v3/upload.dart:154 |
| `file.control_history` → activationTrace | native control original family/quarantine manifests/.new/.bak/.complete/intake/recovery journal and stage histories / Kotlin native inventory | **positive:** prior actual recovery/quarantine/intake/commit/generation trace,including old op; corrupt inventory rejects; **neutral:** no prior artifacts; exact present recovery own op excluded only by original pre-side-effect snapshot | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryJournal.kt:56; K:packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/QuarantineManifest.kt:153 |
| `owner.creation` → creatorReceipt | OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent / OWNER | **positive:** any supported original receipt/creator/publication/install-bound genesis/activation lineage is present and blocks D228;present alone is NOT FreshCreation or proof of native bound; **neutral:** absent ONLY after complete implemented writer-version/path inventory successfully reads actual absence;known historical no-writer source may be absent only under CREATION-SCOPE.md §6;unfixed path/incomplete read never absent | O:lib/community/community_creation.dart:41; O:packages/app_file_storage/lib/src/database_storage.dart:129; O:packages/app_file_storage/lib/src/publication_journal.dart:67; O:packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/PublishNoReplace.kt:184; O:lib/services/control_bootstrap_inspection.dart:755; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeInstallation.kt:10; CREATION-SCOPE.md:1 |
| `native.creation` → creatorReceipt | native control first-creation/publication/recovery lineage markers in native namespace / Kotlin native inventory | **positive:** native original creation receipt/current creator trace; **neutral:** no original marker; own current candidate excluded only by exact original intake snapshot | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryModels.kt:94 |
| `owner.activation` → activationTrace | CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent / OWNER | **positive:** any supported original receipt/creator/publication/install-bound genesis/activation lineage is present and blocks D228;present alone is NOT FreshCreation or proof of native bound; **neutral:** absent ONLY after complete implemented writer-version/path inventory successfully reads actual absence;known historical no-writer source may be absent only under CREATION-SCOPE.md §6;unfixed path/incomplete read never absent | O:lib/community/community_creation.dart:41; O:packages/app_file_storage/lib/src/database_storage.dart:129; O:packages/app_file_storage/lib/src/publication_journal.dart:67; O:packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/PublishNoReplace.kt:184; O:lib/services/control_bootstrap_inspection.dart:755; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeInstallation.kt:10; CREATION-SCOPE.md:1 |
| `native.activation` → activationTrace | native original activation/approved candidate/source approval lineage / Kotlin native inventory | **positive:** original activation/approval evidence; original snapshot not current self-adoption; **neutral:** no original activation evidence | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryCandidate.kt:25; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryModels.kt:96 |
| `native.attestation_key` → activationTrace | AndroidKeyStore community_attestation_ec_v1(+supported app storage namespace aliases) / Kotlin native inventory | **positive:** existing P256 key/certificate or issuance attempt,not proof native was bound; **neutral:** all relevant aliases successfully enumerated/checked absent; no ensureKey/create | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/AttestationRuntime.kt:26; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/AttestationRuntime.kt:98 |
| `native.sequence_inventory` → activationTrace | noBackup/community_attestation/sequence-* ALL scopes + .bak/.new/.creation.json*/.unacknowledged-* / Kotlin native inventory | **positive:** any prior counter or allocation/creation artifact (even0/aborted),not native-bound proof; corrupt/unknown marker rejects; **neutral:** entire inventory successfully read absent; F empty never skips this reader; (S2 round 2) an existing EMPTY community_attestation directory (created when the attestation runtime is constructed, V275 AttestationRuntime.kt:27 / app_file_storage NativeStorage.kt:23) is an absent inventory | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/AttestationRuntime.kt:79 |
| `native.issuance_probe` → activationTrace | files/attestation_spike.{config.json,outbox.json,result.json,token,hash};prefs attestation_spike/work_id / Kotlin native inventory | **positive:** retained signed/issued/probe/work attempt artifact; no secret values exported; **neutral:** no artifacts; directory/lock alone neutral | K:packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/NativeStorage.kt:78; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/AttestationSpikeWorker.kt:33 |
| `native.shared_work` → activationTrace | [transferable,D247] community_native_work prefs definition:*/schema:*/result/task rows/diagnostics_last_engine;[noBackup,D2D-decisive] known community-task WorkManager registrations in androidx.work.workdb / Kotlin native inventory | **positive:** (D251) any value outside creationScope49.intakeValueRules.nativeWork: an executed run, any other task/unique name (upload/campaign/attestation/retry chains), an unknown definition/outcome; retired task rows still history; **neutral:** empty prefs; (D251) ONLY the exact v2.7.5 app-start values in creationScope49.intakeValueRules.nativeWork (three task registrations, their definitions/schema markers, retire flag, diagnostics admission time, no-op run outcomes); WorkManager DB existence not shared-use proof; (S2) community-diagnostics-next-v2:<ms> one-offs | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CommunityBackgroundWorker.kt:37; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CommunityBackgroundWorker.kt:63; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CommunityBackgroundWorker.kt:111; V275:lib/main.dart:137; V275:lib/main.dart:262; V275:lib/services/work_log.dart:173; V275:lib/services/background_login_check.dart:406 |
| `native.shared_worklogs` → activationTrace | work_logs/state.json(+bak/new),YYYY-MM-DD.jsonl:explicit sharing/attestation/task categories only / Kotlin native inventory | **positive:** actual explicit shared/attestation task/issued operation row; parse original RO,not loader-repair; **neutral:** generic personal work-log rows/initialized stream headers alone not sharing evidence; unknown/unreadable domain rejects; (S2) schedule/schedule rows with result in intakeValueRules.nativeWork.workLogs.neutralResults (completed = trace) | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeWorkLogStore.kt:45; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeWorkLogStore.kt:156 |
| `owner.current_generation` → currentGenerationTrace | CONSERVATIVE DUPLICATE of owner.creation: OWNER raw meta.creation_receipt(v1 historical,v2 required new creator) + fixed PublishPaths original target publication inventory(formats1/2) + original OWNER no-backup genesis/activation record; CREATION-SCOPE.md optlink-4.9 defines strict install-existing pairing; no-backup basename unresolved until OWNER fixes resolver,not absent / OWNER | **positive:** any supported original receipt/creator/publication/install-bound genesis/activation lineage is present and blocks D228;present alone is NOT FreshCreation or proof of native bound; **neutral:** absent ONLY after complete implemented writer-version/path inventory successfully reads actual absence;known historical no-writer source may be absent only under CREATION-SCOPE.md §6;unfixed path/incomplete read never absent | O:lib/community/community_creation.dart:41; O:packages/app_file_storage/lib/src/database_storage.dart:129; O:packages/app_file_storage/lib/src/publication_journal.dart:67; O:packages/app_file_storage/android/src/main/kotlin/com/fentanest/app_file_storage/PublishNoReplace.kt:184; O:lib/services/control_bootstrap_inspection.dart:755; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeInstallation.kt:10; CREATION-SCOPE.md:1 |
| `native.current_generation` → currentGenerationTrace | native original creator/recovery/candidate version/epoch intake markers / Kotlin native inventory | **positive:** original known current-version attempt/generation marker; **neutral:** no original marker; exact new current recovery records distinguished by op,never blanket ignored | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryModels.kt:94 |
| `native.control_valid_row` → nativeValidControlRow | original control main+committed WAL supported row1(snapshot for iOS) / Kotlin native inventory | **positive:** valid original native control row; **neutral:** proven absent in original empty/supported partial input; malformed/unreadable never absent; (optlink-4.9 D244) a row whose immutable legacyRowFingerprint is v275_app_start_shape with CREATION-SCOPE §5.1 conditions (1)–(2) still holding is reported absent — no existing-use evidence; any later stamp → present | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignControl.kt:98 |
| `inventory.unclassified` → recoveryHistory | whole community SQL catalog/meta + secure community_* remaining keys (OWNER namespaces only) / OWNER + UPLOAD strict inventory | **positive:** never infer positive history from unknown format; UNKNOWN IS A REJECT STATUS; **neutral:** no unclassified entries after full supported inventory; known defaults/exclusions listed below | D:lib/community/community_store.dart:218 |
| `native.original_control_rows` → activationTrace | original control SQLite participant/permit/barrier/operation_receipt/request_head/request_stream/request_producer/intent/delivery/unit_retry/pending_outcome/evaluation_event BEFORE ProcessGone clearing / Kotlin native inventory | **positive:** any prior owned/control-request/execution/debt row; malformed rows reject; does NOT prove DB ever bound; **neutral:** supported empty tables/schema only; never inspect after startup deletes history; (S2 round 2, D252/D257, R8-1) on a BOUND (R1) ledger only: those rows absent (cleared at every v2.7.5 start) or only the Released barrier / Closed community_prepare permit residue, barrierGeneration >= the barrier row count (loginResidue.controlRows) | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryProbe.kt:12; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/CampaignLedger.kt:84 |
| `native.unclassified` → activationTrace | remaining original native control/attestation/shared-work namespaces; unknown files/aliases/unsupported remnants / Kotlin native inventory | **positive:** never infer positive history from unknown format; UNKNOWN IS A REJECT STATUS; **neutral:** no unclassified entries after full supported inventory; known defaults/exclusions listed below | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/ControlRecoveryProbe.kt:12 |

## Intentionally neutral / excluded from positive-use classification

| Source | Why it is not sufficient use evidence | References |
|---|---|---|
| sqlite schema declarations/indexes/android_metadata/pragma user_version | empty supported schema/system metadata is creation,not use; unsupported schema/read error still rejects | U:lib/community/community_store.dart:218 |
| meta schema_version,initial local_dataset_id,next_revision=1,dataset_history=[],legacy_db_instance | normal initialize writes these before binding; neutral only with valid initial values; advanced next_revision/nonempty history assigned exchangeHistory | U:lib/community/community_store.dart:225; U:lib/community/v3/legacy_outbox.dart:233 |
| prefs secureStorageV10Migrated/secureStorageV11Initialized and default personal UI/config | migration/initial setup,not proof of sharing; no positive use from mere presence | O:lib/services/control_bootstrap_inspection.dart:450; O:lib/services/app_prefs_keys.dart:23 |
| personal reports/watchlist/geocode/login credentials/kakao_member_id alone | personal app functionality occurs without sharing; account-change phase/pending/actual exchange witness are separately required | O:lib/services/local_db_service.dart:549 |
| community_install.id and ordinary owner/runtime lock files/directories only | installation/locking also used by generic work logs; not sharing/binding proof; corrupt required identity/lock ownership still fails | K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeInstallation.kt:14; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeWorkLogStore.kt:45 |
| supported empty cursor/classification schema and absent row ONLY | Supported empty schema and an absent cursor are neutral. A retained cursor/sweep/classification row produced by an actual shared scan/capture is positive attempt/history even without signature, event_bound or ACK. A specific initialization-only sentinel may be neutral only when its actual pre-use producer and exact immutable shape are documented; unknown provenance/format rejects. Lack of a bound reference does not prove lack of prior shared use. | U:lib/community/v3/source_queue.dart:263; U:lib/community/v3/source_queue.dart:297; U:lib/community/v3/legacy_outbox.dart:1429 |
| ordinary automatic personal DB pre-upgrade backups; unrelated generic personal work logs | not shared history by existence; explicit exchange/change/ref/shared task rows read separately; opaque/unclassifiable records reject | O:lib/services/local_db_service.dart:1604; K:packages/community_attestation/android/src/main/kotlin/com/fentanest/community_attestation/NativeWorkLogStore.kt:218 |

## Ownership / strict inspection

OWNER reads personal/meta/context/auth/secure inventory raw; UPLOAD supplies pure SQL
frozen/legacy validators and private two-slot RecoveryFrozenSecureReadSet outside SQL.
Native reads ORIGINAL control/creator namespace plus all attestation key/counter/
issuance/work traces before startup/ProcessGone wipes any rows. Native namespace facts
stay native: its four-field nativeIntake v1 activationTrace is conservative native
execution/issuance/recovery HISTORY, not proof ever bound/activated. Other native
creator/current-generation facts remain in their respective fields. OWNER combines
its own results conservatively, never treats native absence as OWNER coverage. Per-
source native audit stays in native journal; OWNER audit links same intake/digest.

No CommunityStore.open/migrate, normal SqlV3State current-scope entries, native
WorkLogStore loader repair/truncation, Worker.status runCatching-to-null,
SecureAttestationPending.load/currentScope/recoverReadErrors/discard,
LegacyOutbox.initialize/reservationsFor(default allowMigration=true), or
LocalCaptureOrigin.none/revocation tombstone may substitute for strict history read.

Every unsupported/unclassified residual is a rejecting status, not missing/empty.
Rows across old accounts/projects/inactive scopes matter. Scan/catalog/secure raw
enumeration failures reject. Missing optional lazy tables count absent only after
successful catalog/schema proof of a supported never-created state; required table
loss or unreadable is not that state. Actual unsigned cursor/classification rows are positive scan/capture attempt history.
Only supported empty schema and absent rows are neutral; no initialization-only
sentinel is currently code-proven. They never by themselves prove F0. No data is deleted/rewritten to inspect.

## optlink-4.3 exclusion6 correction

Supported empty schema and an absent cursor are neutral. A retained cursor/sweep/classification row produced by an actual shared scan/capture is positive attempt/history even without signature, event_bound or ACK. A specific initialization-only sentinel may be neutral only when its actual pre-use producer and exact immutable shape are documented; unknown provenance/format rejects. Lack of a bound reference does not prove lack of prior shared use.

## optlink-4.5 L3 — one additional personal retry reader

`file.capture_retry` → sharedJournal,CONTROL Dart raw reader:Documents/community_capture_retry
.json plus .events-v1 add/ack records and incomplete publication remnants. sync_engine:
1689 records BEFORE hasKnownGrant;rating_service:248–259 and maintenance_service:278–292
can queue reasons without sharing. Supported personal intent frames are neutral,
including capture_pending/photo_backfill_capture_failed/rating_confirmed_refetch.
Unknown binding fields/format/reason or unreadable/malformed rejects. Read all raw
records,never fold pending IDs/retire ACKs. Source catalog now68;previous67 unchanged.
Neutral exclusion8 is this personal retry file,NOT a neutral exception for shared cursors.

| Source / aggregate | Read scope | Classification | Producer evidence |
|---|---|---|---|
| file.capture_retry → sharedJournal | legacy list + entire events-v1 add/ack/publication remnants,raw-only | recognized personal retry neutral;unknown binding/frame/reason/read failure rejects;no current exclusive shared-positive format | D sync_engine:1689 before grant;capture_retry_store:219;rating_service:248–259;maintenance_service:278–292 |

## optlink-4.7 — OWNER3 rows / actual namespace correction

owner.creation uses raw meta.creation_receipt(v1 creator/operation/created_at);
control_creation_v1 has NO writer and any such row is unsupported/malformed,not
an alternate receipt. owner.activation/current_generation conservatively DUPLICATE
this same immutable original inventory;no independent activation/generation store.
Any retained supported receipt/publication lineage is present for all3,never proof
of native bound/fresh/activation. All mandatory raw reads must succeed and prove
actual absence before absent. Unlocated namespace/failed read never defaults absent.
Prefs native_config_generation stays configurationRevision,not receipt/native link.

Audited OWNER59077fb8:CommunityStore.open resolves supplied original path or
getDatabasesPath()/community.db(:191–193),checks `<target>.publish-journal`(:243).
PublicationJournal.read(:48–105) supports EXACT format1 fields format/op/stage/target/
dev/ino/hash/epoch/strategy/phase;phases PLANNED,TARGET_DURABLE,PUBLISHED. Writer
PublishNoReplace.kt:151–207 uses journal + `.tmp`;stage name is original record.stage,
NOT a guessed suffix. DatabaseStorage PublishEntry:57 defaults target suffix but
DatabaseBridge:249–269 accepts custom same-parent journal. Thus enumeration of custom
paths is NOT fixed by a suffix-only reader. Raw inspection MUST NOT call common open
which can resume publication,or mutation writer/loader. PUBLISHED is history even
when stage is legitimately absent;accepted Q2 published identity rules stay.

No concrete writer/path for planned no-backup creator scope/activation operation
journal,complete custom-journal registry or new format2 programRef is supplied by
this audited commit. Those mandatory portions are UNSUPPORTED/UNKNOWN until OWNER
fixes exact paths/shape/binding;do not invent names or return empty inventory. Live
PublishOwnerProof wrappers persist no history and do not prove complete enumeration.
Catalog ownerCreatorInventory47 is the exact shared mapping/unresolved list. Native
intake remains independent;no new writer or broad port is requested here.

## optlink-4.9 — D241 creation-scope precedence (scoped; engine4.8 independent)

CREATION-SCOPE.md is normative for §3.6 minimum implementation:reuse native install
ID via NEW strict read-existing;separate OWNER no-backup original write-ahead record
paired with SQL-v2 receipt/fixed publication journal;SQL+external ACTIVATED BEFORE
first native bind,original generation pinned,stale prepared rollback0. No second
creation-scope nonce,no fresh from receipt/install ID alone. This replaces4.7's
custom-journal/format2 unknown where OWNER14f1ff50 actually fixed PublishPaths and
format2. Retain old inventory audit as history only. The no-backup record basename
and native-source lease wiring are NOT fixed by that code and must remain unknown
until implementation. Current raw receipt/lineage remains present and blocks D228.

Historical no-writer source can be successfully absent ONLY when exact compiled
writer/version/current+legacy namespace inventory is fixed and actual reads all
succeed;not a public oldVersion bool or assumption. A/C restored receipt cannot be
stamped with newly minted ID;healthy ExistingVerified continues independently of
missing receipt. D228 actual legacy + all reads + no other traces only. New CS01–13
vertical artifact tests are separate from frozen60,not runtime PASS from fixtures. [E9: +case61, see CREATION-SCOPE F7]

## Android D370 original-source adoption

For a verified same-owner Android original DB, readable present history is
reported as present and does not by itself block never-bound adoption. Mandatory
read failures, current account transitions, mismatched binding/identity and F6
remain rejecting. This exception applies only to intakeReadSet version 2.
Legacy retry readers / writers retain their existing storage meaning.

## Retained writer records audited for 2.7.9

The ordinary reader and the D370 projection validate the same retained writer
records. Bootstrap folds this evidence into its existing `meta_access` item.
The catalog lists the exact families under `creationScope49.retainedWriterAudit`.

- A valid UTC `last_status_work_at` is neutral. A valid `v3_activation` is shared
  history, including the older format containing only `since`.
- An official-account-change receipt belongs to the operation UUID in its key.
  Its lease owner, work generation, effect sequence, and continuous before/after
  snapshots must match writer grammar. The separate fence change ID is not an
  operation ID.
- Historical catchup metadata, auth generation, the auth refresh lease, and
  terminal challenge rows retain evidence. The challenge queue requires the
  original column and primary-key shape, and each row requires the stored ACK
  in its own scope. Incomplete challenges, auth transitions, and unresolved
  capture preparation hold adoption. A remaining upload migration table also
  blocks.
- Unlink throttling, the secure unlink probe, and the secure registration block
  retain their access semantics. Bootstrap and intake do not consume these
  records.

## Same-connection reapproval after D422 has completed

A completed D422 installation may explicitly confirm its original live
connection after a later `kakao_required` denial. The original approval and
native pin establish the lineage. The current official account, authenticated
Kakao session, personal database owner and both current denial revisions are
checked before issuing a new access proof. The request for the exact connection
uses uncached status and requires the same session binding, dataset and epoch.
Protocol 1 selects the requested writer by connection ID and authenticated
user. The response may omit the writer ID and the nested dataset. The
official-account dataset must match, and V3 session eligibility must confirm
that the requested writer belongs to the authenticated user's official binding.
When the response includes either nested field it must also match.
This path grants no account, connection, consent or deletion mutation.

[`post-bind-meta.json`](post-bind-meta.json) lists local keys for this phase. The
progress row binds the original approval digest, confirmation and attempt IDs,
database, tagged session, connection and writer epoch, SQL and preferences
denial revisions, and prior and activated context times. Activation and the row
share a transaction. The row and explicit denial are removed together after
the final proof publication checks. A partial attempt stays denied and needs a
new foreground confirmation and status request. The fixed original-source
catalog does not classify this key. Its presence during legacy intake remains
rejecting and supplies no authority for original-source adoption. The
application metadata inventory checks the exact writer against this registry.

An independent post-binding path can confirm the same active writer when the
current access proof is invalid, both denial revisions agree and the denial row
is absent. It verifies the original D422 seal and completed binding, the
unchanged files, the installed principal and the current writer and capture
scope. Prior post-binding success and a prior preferences confirmation ID are
optional. The user explicitly selects the same connection, then the app
verifies the official credentials, Kakao session and fresh scoped status.

The v2 progress row uses the same registered key. It binds the attempt to the
original approval, current files, stable session/storage, both revisions,
context, origin and queue scope. It is committed before preferences
publication. Ordinary work and retained access are blocked until the same
row is removed by compare-and-delete after the publication checks. An
interrupted attempt requires a new explicit confirmation and fresh status.
The active context, capture origin and original approval bytes remain intact.
No completion record, connection mutation or synthetic denial is created.

## Writer status verification after binding

The status-verification registry identifies a local decision generation written
by AccessEvidence. A pending generation or a local probe wait suspends sending
in foreground, headless and cached paths. It preserves the historical context,
capture origin, processing identity and access-denial revisions. Fresh scoped
success replaces the generation, and completed work retains its receipt and
retry identifiers. A local probe loser may record a wait bound to the observed
generation, which the already-running probe can settle. An actual failure
advances the generation. A durable server deadline remains authoritative.
Status generations are written only when a stable auth authority is bound to
the same database incarnation. A legacy connection row and incarnation can
exist before adoption and confer no authority to write this key. Legacy
adoption and its bootstrap inventory still read the original footprint.

For D422, [`status-verification-meta.json`](status-verification-meta.json)
classifies these exact rows as operational state. D422 checks the stored
format and excludes the row from all SQL baseline projections. It accepts a
pending or probe-wait generation while reading approval evidence. A live
connection check must succeed before the approval can verify sending and
publish its own generation. Earlier D421 and D370 intake retain their fixed
catalog and pin verification.

The legacy inactive cloud state has a separate read-only recovery path for
completed D422. It requires the original approval and the prior verified
access proof to match the exact active scope saved in offline_capture. A fresh
status for the same connection and session supplies the only automatic
publication authority. The pending generation protects both stores while the
SQL context is restored and the current proof is published. A cleared hold
never supplies an intake, adoption or write permit by itself.

## Acknowledged same-account sharing hold

The pre-binding account-change flow reads the original fence and every account
change receipt as a separate operation. A server check and explicit user choice
can close that one sharing obligation without mutating its source. The sealed
receipt is described in [account-change-recovery-meta.json](account-change-recovery-meta.json).

Only the [D370 same-owner projection](CREATION-SCOPE.md#android-d370-alias-recovery)
and first-login binding may consume this
receipt before normal access exists. The reader first verifies the installation,
original native pin, both file identities, current official dataset, same
existing session and direct personal owner. It checks complete original bytes
and both denial revisions, then still requires positive current journal
ownership. The ordinary intake catalog and native original pin remain fixed.
The record alone supplies no data-collection or upload proof. After binding,
the ordinary gate still checks writer, grant and current consent. Connection
replacement remains a separate sharing-start choice.

## Confirmed cleanup of a different official account

A separate install-sealed state records the exact conditional server request,
the original fence/receipts and old journal scope, and the result of the
previous-account cleanup. A prepared state preserves the operation ID for
lookup after response loss. Server execution is never retried from a stored
prepared state without looking up that operation. A same-account receipt is
outside this schema.

If the conditional server receipt matches, the SQLite application blocks only
the proven previous-account journal and outbox, clears its manifest records,
rotates that local dataset once, and retires the old capture origin. The old
scope and original receipts stay byte-exact. The applied state is durable
before the conditional removal of the old connection secret. A replacement
secret is preserved. A completed state can participate in D370 and first-login
binding after verifying the same original files, owner and server receipt.
The completed state is no substitute for an ordinary sharing start and a
fresh writer and capture proof.

## Account-change inquiry display

The earlier official ID is stored separately on the phone for a new actual
change. It is linked to that change ID and is display-only. Confirmation masks
it and the current ID. The inquiry screen can show the linked IDs locally.
Neither display value authorizes a lookup or cleanup, and neither enters
sharing exports, server requests, logs, issue titles or public form inputs.
If the earlier ID is unknown, show that fact without deriving an ID.

The client measures the account-change confirmation window from receipt of a
fresh HTTP response. It uses the larger of the monotonic and wall-clock
elapsed times so suspension still counts, and rejects wall-clock rollback.
Neither device clock is compared with the server clock. The server timestamps
establish the window length (exactly 300 seconds for a same-account check,
positive and at most 300 seconds for a finish confirmation). The finish token
must carry the same expiry. The server still enforces that expiry when
executing the request. A receipt for a submitted operation may arrive after
the local confirmation window. The receipt's time ordering is checked against
other server timestamps. The B receipt records the confirmation on that same
time axis by adding the elapsed local duration to the server's check time.
