// D539 Part 2A: recapture the current personal data as a new saved journal
// revision without writing the personal database.
//
// The upload loop and the foreground photo/rating paths share this module:
// - [resyncRawObservationMismatches] repairs `raw_observation_mismatch` /
//   `personal_snapshot_changed` obligations inside the upload run.
// - [recaptureSupplementForId] is the single-report entry for the source
//   fixes (photo count, rating change).
//
// A successful recapture writes only the community source journal (and its
// outbox row) inside one transaction. It never writes `v3_client_state`; the
// previous `capture_retry:*` obligation drops out because a newer
// `source_revision` exists. Failures and backoff are written only through
// [RecaptureOutcomeRecorder] (`NormalCaptureBridge.recordRecaptureOutcome`).
//
// The personal database proves the exact bytes: `beforeWrite` re-reads
// `report_detail_raw.raw_sha256` and the supplement hash from
// `LocalDbService.readReparseBase` inside the publishing transaction. If the
// personal row moved between the snapshot load and the commit, the write is
// refused with [PersonalSnapshotMovedException]. A `compact` row additionally
// rechecks the personal commit lineage (`sync_meta`).
import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../../models/report.dart';
import '../../services/community_auth_config.dart';
import '../../services/local_db_service.dart';
import '../../services/safepeople_adapter.dart';
import '../../services/standalone_parser.dart' show parseJsonToReport;
import '../../services/sync_engine.dart';
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../sharing/sharing_status.dart';
import '../upload/share_upload_service.dart';
import '../upload_hooks.dart';
import '../v3/capture_retry_policy.dart';
import '../v3/normal_observation.dart';
import '../v3/persistence.dart';
import '../v3/source_queue.dart';
import 'community_capture.dart';
import 'observation_rules.dart' show payloadEligible;
import 'original_observation_scope.dart';
import 'raw_capture_source.dart';
import 'raw_ingest.dart';
import 'report_adapter.dart';

/// The personal row changed between the snapshot load and the publishing
/// transaction. The old snapshot must not be written.
class PersonalSnapshotMovedException implements Exception {
  const PersonalSnapshotMovedException();
  @override
  String toString() => 'PersonalSnapshotMovedException';
}

/// The recapture is temporarily blocked (rebuild in progress or sharing
/// origin unavailable). The caller keeps its retry intent.
class SupplementRecaptureBlocked implements Exception {
  const SupplementRecaptureBlocked();
  @override
  String toString() => 'SupplementRecaptureBlocked';
}

/// The exact personal bytes are not readable right now; the next attempt
/// retries instead of writing a partial observation.
class SupplementRecapturePending implements Exception {
  const SupplementRecapturePending([
    this.reason = 'supplement_recapture_pending',
  ]);
  final String reason;
  @override
  String toString() => 'SupplementRecapturePending($reason)';
}

/// Writes a recapture failure/backoff verdict into the existing
/// `capture_retry:*` JSON. Implemented by
/// [NormalCaptureBridge.recordRecaptureOutcome].
typedef RecaptureOutcomeRecorder =
    Future<bool> Function(
      String sourceId,
      String eventId,
      String reason,
      DateTime at, {
      int? recaptureAttempts,
      String? lastError,
      DateTime? nextRetryAt,
      bool onlyIfStillLatest,
      bool? ineligibleVerified,
    });

/// Fail-closed foreground rebuild decision: a missing callback or a throwing
/// callback blocks recapture. Never treats "unknown" as clear.
Future<bool> foregroundRecaptureBlocked() async {
  final blocks = SyncEngine.rebuildBlocks;
  if (blocks == null) return true;
  try {
    return await blocks();
  } catch (_) {
    return true;
  }
}

/// True when `community.db` has an unfinished rebuild job. Checked in
/// addition to [isRebuildBlocked] so a background isolate with a no-op block
/// callback still cannot recapture during a rebuild.
Future<bool> hasActiveRebuildJob(DatabaseExecutor db) async {
  try {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='rebuild_jobs'",
    );
    if (tables.isEmpty) return false;
    final rows = await db.rawQuery(
      "SELECT 1 FROM rebuild_jobs WHERE state NOT IN "
      "('completed','completed_with_gaps','abandoned') LIMIT 1",
    );
    return rows.isNotEmpty;
  } catch (_) {
    // An unreadable rebuild table is treated as blocked, not clear.
    return true;
  }
}

Future<bool> _recaptureBlocked(
  DatabaseExecutor db,
  Future<bool> Function() isRebuildBlocked,
) async {
  bool blocked;
  try {
    blocked = await isRebuildBlocked();
  } catch (_) {
    blocked = true;
  }
  if (blocked) return true;
  return hasActiveRebuildJob(db);
}

void _emitSkippedBlocked() {
  RuntimeDiagnostics.emit(
    RuntimeDiagEvent.uploadRun,
    RuntimeDiagStage.result,
    phase: 'supplement_recapture',
    code: 'recapture_skipped_rebuild_blocked',
  );
}

/// The offline snapshot parser shared with `raw_backfill_runtime.dart`.
Report reportFromStoredSnapshot(
  String id,
  Map<String, Object?> row,
  Map<String, Object?> snapshot,
) {
  final body = (snapshot['raw'] as Map)['body'] as String;
  final envelope = jsonDecode(body) as Map;
  return parseJsonToReport(
    {
      'C_NO': id,
      'C_A_TITLE': row['신고명'],
      'C_DATE': row['신고일'],
      'STTEMNT_NO': row['신고번호'],
    },
    (envelope['result'] as Map).cast<String, dynamic>(),
    nativeSupplementCompletion: nativeSupplementCompletionFromEnvelope(
      envelope.cast<String, dynamic>(),
    ),
    supplementFiles: supplementAttachmentFiles(
      envelope.cast<String, dynamic>(),
    ),
  );
}

/// Personal commit lineage for a compact journal revision. A row without the
/// legacy witness is allowed; a present witness must decode, belong to the
/// same local dataset and prove saved journal lineage.
Future<bool> compactPersonalLineageProven(
  DatabaseExecutor journal,
  ShareUploadScope scope,
  String sourceId, {
  DatabaseExecutor? personal,
}) async {
  final p = personal ?? await LocalDbService.db;
  final rows = await p.query(
    'sync_meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [personalCaptureCommitKey(sourceId)],
  );
  if (rows.isEmpty) return true;
  final encoded = rows.single['value'];
  if (encoded is! String) return false;
  Object? decoded;
  try {
    decoded = jsonDecode(encoded);
  } on FormatException {
    return false;
  }
  if (decoded is! Map) return false;
  final witness = decoded.cast<Object?, Object?>();
  if (witness['local_dataset_id'] != scope.localDatasetId) return false;
  final witnessEvent = witness['event_id'];
  if (witnessEvent is! String) return false;
  final observation = await readNormalObservation(journal, scope, sourceId);
  if (observation == null) return false;
  return matchesNormalJournalLineage(
    journal,
    scope,
    observation,
    witnessEvent,
    requireSavedOrigin: true,
  );
}

/// Re-verifies the exact personal bytes inside the capture transaction.
Future<void> verifySupplementSnapshotBeforeWrite({
  required DatabaseExecutor journal,
  required ShareUploadScope scope,
  required String sourceId,
  required Map<String, Object?> snapshot,
  required bool isCompact,
}) async {
  final personal = await LocalDbService.db;
  final rawRows = await personal.query(
    'report_detail_raw',
    columns: ['raw_sha256'],
    where: 'ID=?',
    whereArgs: [sourceId],
  );
  final expectedRaw = (snapshot['raw'] as Map)['sha256'];
  if (rawRows.isEmpty || rawRows.single['raw_sha256'] != expectedRaw) {
    throw const PersonalSnapshotMovedException();
  }
  final base = await LocalDbService.readReparseBase(sourceId);
  if (base == null) throw const PersonalSnapshotMovedException();
  final supplement = rawSnapshot('{"result":{}}', '', '', base);
  if (supplement['supplement_sha256'] != snapshot['supplement_sha256']) {
    throw const PersonalSnapshotMovedException();
  }
  if (isCompact &&
      !await compactPersonalLineageProven(journal, scope, sourceId)) {
    throw const PersonalSnapshotMovedException();
  }
}

String _projectNamespace() {
  try {
    return projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl);
  } on ArgumentError {
    return 'unconfigured';
  }
}

ShareUploadScope? _scopeForOrigin(
  LocalCaptureOrigin origin,
  String projectNamespace,
) {
  final owner = origin.ownerId;
  final dataset = origin.datasetKey;
  final local = origin.localDatasetId;
  final grant = origin.consentGrantId;
  if (owner == null ||
      dataset == null ||
      local == null ||
      grant == null ||
      owner.isEmpty ||
      dataset.isEmpty ||
      local.isEmpty ||
      grant.isEmpty) {
    return null;
  }
  return ShareUploadScope(
    projectNamespace: projectNamespace,
    ownerId: owner,
    datasetKey: dataset,
    localDatasetId: local,
    consentGrantId: grant,
  );
}

/// Recapture one report from the current personal data. Returns null when no
/// event is needed (already current, or nothing shareable). Throws
/// [SupplementRecapturePending] / [SupplementRecaptureBlocked] so the caller
/// keeps its retry intent.
Future<CaptureResult?> recaptureSupplementForId(
  String id, {
  CommunityStore? store,
  String? projectNamespaceOverride,
  required SharingStatusService sharing,
  required Future<bool> Function() isRebuildBlocked,
  DateTime? now,
}) async {
  final s = store ?? await CommunityStore.open();
  final gate = sharing;
  if (!await gate.mayQueryServer()) return null;
  final origin = await gate.readLocalCaptureOrigin();
  if (origin.kind == LocalCaptureOriginKind.unavailable) {
    throw const SupplementRecapturePending('origin_unavailable');
  }
  if (!origin.isKnownGrant) return null;
  final anchor = await s.db.rawQuery(
    'SELECT project_namespace FROM source_journal '
    'WHERE local_dataset_id=? AND source_report_id=? '
    "AND project_namespace <> 'unconfigured' "
    'ORDER BY source_revision DESC LIMIT 1',
    [origin.localDatasetId, id],
  );
  if (anchor.isEmpty) return null;
  final scope = _scopeForOrigin(
    origin,
    projectNamespaceOverride ??
        (anchor.first['project_namespace'] as String? ?? _projectNamespace()),
  );
  if (scope == null) return null;
  final ctx = await s.activeContext();
  final local = await s.localDatasetId();
  final same =
      ctx != null &&
      sameGrantObservationScope(
        observation: {
          'local_dataset_id': local,
          'dataset_key': ctx['dataset_key'],
          'contributor_fingerprint': ctx['contributor_fingerprint'],
          'consent_grant_id': ctx['consent_grant_id'],
        },
        localDatasetId: origin.localDatasetId ?? '',
        context: {
          'dataset_key': origin.datasetKey,
          'contributor_fingerprint':
              origin.contributorFingerprint ?? origin.ownerId,
          'consent_grant_id': origin.consentGrantId,
        },
      );
  if (!same) return null;
  if (await _recaptureBlocked(s.db, isRebuildBlocked)) {
    _emitSkippedBlocked();
    throw const SupplementRecaptureBlocked();
  }
  final row = await readNormalJournalRow(s.db, scope, id);
  if (row == null) return null;
  final loaded = await loadStoredRawSnapshot(id);
  if (loaded.state == RawSnapshotState.unavailable) {
    throw const SupplementRecapturePending('personal_raw_unavailable');
  }
  if (loaded.state != RawSnapshotState.ready) return null;
  final snapshot = loaded.snapshot;
  final baseRow = await LocalDbService.readReparseBase(id);
  if (snapshot == null || baseRow == null) {
    throw const SupplementRecapturePending('personal_raw_unavailable');
  }
  final original = _decodeRawEvent(row['raw_event_json']);
  final isCompact = original?['compact'] == true;
  final originalRaw = (original?['raw'] as Map?)?['sha256'];
  final snapshotRaw = (snapshot['raw'] as Map)['sha256'];
  if (originalRaw != null && originalRaw != snapshotRaw) {
    // A changed byte body needs a fresh official fetch; that is the normal
    // sync/backfill path, not a supplement recapture.
    return null;
  }
  if (isCompact && !await compactPersonalLineageProven(s.db, scope, id)) {
    return null;
  }
  if (original != null &&
      original['supplement_sha256'] == snapshot['supplement_sha256']) {
    return null;
  }
  final report = reportFromStoredSnapshot(id, baseRow, snapshot);
  final input = buildReportAdapterInput(
    report,
    (baseRow['entry_value'] ?? '').toString(),
    photoFirstCapture: baseRow['사진_첫촬영'] as String?,
    photoLastCapture: baseRow['사진_끝촬영'] as String?,
  );
  final result = await capture(
    input,
    scope: await UploadScope.read(
      projectNamespace: projectNamespaceOverride ?? scope.projectNamespace,
      store: s,
    ),
    sourceReportId: id,
    trigger: supplementRecaptureTrigger,
    rawDetailSnapshot: snapshot,
    store: s,
    now: now,
    beforeWrite: (tx) => verifySupplementSnapshotBeforeWrite(
      journal: tx,
      scope: scope,
      sourceId: id,
      snapshot: snapshot,
      isCompact: isCompact,
    ),
  );
  if (result.eventId != null) {
    CommunityUploadHooks.wakeUploadNow('supplement_recapture');
  }
  return result;
}

Map<String, Object?>? _decodeRawEvent(Object? encoded) {
  if (encoded is! String) return null;
  try {
    final value = jsonDecode(encoded);
    return value is Map ? value.cast<String, Object?>() : null;
  } on FormatException {
    return null;
  }
}

/// Repairs stored `raw_observation_mismatch` / `personal_snapshot_changed`
/// obligations. Returns the number of new journal revisions issued.
///
/// Candidate order prevents a failing group of twenty from starving the rest:
/// untried rows first, then the oldest last-attempt time, then the oldest
/// revision.
Future<int> resyncRawObservationMismatches({
  required CommunityStore store,
  required ShareUploadScope scope,
  required Map<String, Object?> context,
  required Future<bool> Function() isRebuildBlocked,
  required RecaptureOutcomeRecorder recordOutcome,
  RecaptureBatchOutcomeRecorder? recordOutcomes,
  DateTime? now,
}) async {
  final at = now ?? DateTime.now();
  final pendingOutcomes = <RecaptureOutcomeEntry>[];
  final stateScope = v3StateScope(
    owner: scope.ownerId,
    dataset: scope.datasetKey,
    local: scope.localDatasetId,
  );
  final retryPrefix = 'capture_retry:${normalObligationScope(scope)}:';
  final queueScope = v3NormalQueueScope(
    namespace: scope.projectNamespace,
    owner: scope.ownerId,
    local: scope.localDatasetId,
    context: context,
  );
  final linkPrefix = 'capture_link:$queueScope:';
  final nowMs = at.millisecondsSinceEpoch;

  try {
    final scoped = store.db;
    final tables = (await scoped.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('v3_client_state','source_journal','v3_source_queue')",
    )).map((row) => row['name']).toSet();
    if (!tables.contains('v3_client_state') ||
        !tables.contains('source_journal')) {
      return 0;
    }
    final hasQueue = tables.contains('v3_source_queue');
    if (await _recaptureBlocked(scoped, isRebuildBlocked)) {
      _emitSkippedBlocked();
      return 0;
    }
    final recapturable = sqlStringList(recapturableCaptureRetryReasons);
    final unverified = unverifiedIneligibleSql;
    final openLink = hasQueue
        ? '''AND (
          l.key IS NULL
          OR (
            json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.completion_key') IS NULL
            AND NOT EXISTS(SELECT 1 FROM v3_source_queue ql WHERE ql.scope=?
              AND ql.item_id=json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.queue_item_id')
              AND ql.delivery='pending')
          )
        )'''
        : '''AND (
          l.key IS NULL
          OR json_extract(CASE WHEN json_valid(l.value) THEN l.value END,'\$.completion_key') IS NULL
        )''';
    final rows = await scoped.rawQuery(
      '''SELECT j.*, r.value AS retry_value
      FROM source_journal j
      JOIN v3_client_state r ON r.scope=? AND r.key=?||j.event_id
      LEFT JOIN v3_client_state l ON l.scope=? AND l.key=?||j.event_id
      WHERE $normalJournalScope
        AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
        AND j.raw_event_json IS NOT NULL
        AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE
          newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
          AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
          AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
          AND newer.source_revision>j.source_revision)
        AND json_valid(r.value)=1
        AND (json_extract(r.value,'\$.reason') IN ($recapturable) OR $unverified)
        AND (COALESCE(json_extract(r.value,'\$.recapture_attempts'),0)=0
          OR $unverified
          OR COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)<=?)
        $openLink
      ORDER BY CASE WHEN COALESCE(json_extract(r.value,'\$.recapture_attempts'),0)=0
          OR $unverified THEN 0 ELSE 1 END ASC,
        COALESCE(json_extract(r.value,'\$.recapture_last_attempt_ms'),0) ASC,
        j.source_revision ASC
      LIMIT 20''',
      [
        stateScope,
        retryPrefix,
        stateScope,
        linkPrefix,
        ...normalJournalArgs(scope),
        nowMs,
        if (hasQueue) queueScope,
      ],
    );
    if (rows.isEmpty) return 0;
    final uploadScope = await UploadScope.read(
      projectNamespace: scope.projectNamespace,
      store: store,
    );
    var recaptured = 0;
    for (final row in rows) {
      final sourceId = row['source_report_id'] as String;
      final eventId = row['event_id'] as String;
      final retry = _decodeRawEvent(row['retry_value']) ?? const {};
      final priorReason =
          (retry['reason'] as String?) ?? 'raw_observation_mismatch';
      final priorAttempts = (retry['recapture_attempts'] as int?) ?? 0;
      final original = _decodeRawEvent(row['raw_event_json']);
      final isCompact = original?['compact'] == true;
      final unverifiedIneligible =
          priorReason == unverifiedIneligibleReason &&
          retry[ineligibleVerifiedField] != true;

      Future<void> record(
        String reason, {
        int? attempts,
        String? lastError,
        DateTime? nextRetryAt,
        bool onlyIfStillLatest = true,
        bool? ineligibleVerified,
      }) async {
        final entry = RecaptureOutcomeEntry(
          sourceId: sourceId,
          eventId: eventId,
          reason: reason,
          at: at,
          recaptureAttempts: attempts,
          lastError: lastError,
          nextRetryAt: nextRetryAt,
          onlyIfStillLatest: onlyIfStillLatest,
          ineligibleVerified: ineligibleVerified,
        );
        if (recordOutcomes != null) {
          pendingOutcomes.add(entry);
          return;
        }
        await recordOutcome(
          sourceId,
          eventId,
          reason,
          at,
          recaptureAttempts: attempts,
          lastError: lastError,
          nextRetryAt: nextRetryAt,
          onlyIfStillLatest: onlyIfStillLatest,
          ineligibleVerified: ineligibleVerified,
        );
      }

      Future<void> transient(String errorCode) async {
        final nextAttempts = priorAttempts + 1;
        if (nextAttempts >= maxRecaptureAttempts) {
          await record(
            'recapture_failed_cap',
            attempts: nextAttempts,
            lastError: errorCode,
            nextRetryAt: at.add(const Duration(days: 1)),
          );
          return;
        }
        await record(
          priorReason,
          attempts: nextAttempts,
          lastError: errorCode,
          nextRetryAt: at.add(recaptureBackoff(nextAttempts)),
        );
      }

      try {
        final loaded = await loadStoredRawSnapshot(sourceId);
        final baseRow = await LocalDbService.readReparseBase(sourceId);
        if (loaded.state == RawSnapshotState.missing ||
            loaded.state == RawSnapshotState.corrupt ||
            loaded.state == RawSnapshotState.unsupported) {
          await record('personal_raw_${loaded.state.name}');
          continue;
        }
        final snapshot = loaded.snapshot;
        if (loaded.state == RawSnapshotState.unavailable ||
            snapshot == null ||
            baseRow == null) {
          await transient('personal_raw_unavailable');
          continue;
        }
        if (original == null) {
          await record('journal_raw_format_unrecognized');
          continue;
        }
        final originalRaw = (original['raw'] as Map?)?['sha256'];
        final snapshotRaw = (snapshot['raw'] as Map)['sha256'];
        if (originalRaw != snapshotRaw) {
          if (isCompact) {
            // A changed byte body under a compact digest cannot be recaptured.
            await record(
              'compact_raw_mismatch',
              nextRetryAt: at.add(const Duration(days: 1)),
            );
            continue;
          }
          await SyncEngine.queueCaptureRetry(
            sourceId,
            'raw_hash_changed_refetch',
          );
          final nextAttempts = priorAttempts + 1;
          await record(
            'raw_hash_changed_refetch',
            attempts: nextAttempts,
            lastError: 'raw_hash_changed_refetch',
            nextRetryAt: at.add(recaptureBackoff(nextAttempts)),
          );
          continue;
        }
        if (isCompact &&
            !await compactPersonalLineageProven(store.db, scope, sourceId)) {
          await record(
            'compact_personal_lineage_unproven',
            nextRetryAt: at.add(const Duration(days: 1)),
          );
          continue;
        }
        final report = reportFromStoredSnapshot(sourceId, baseRow, snapshot);
        final input = buildReportAdapterInput(
          report,
          (baseRow['entry_value'] ?? '').toString(),
          photoFirstCapture: baseRow['사진_첫촬영'] as String?,
          photoLastCapture: baseRow['사진_끝촬영'] as String?,
        );
        final currentEligible = payloadEligible(buildPayload(input));
        if (!currentEligible) {
          // The official status read from the stored raw is genuinely not a
          // completed answer. Seal the verdict so this row never wakes again.
          await record(
            unverifiedIneligibleReason,
            nextRetryAt: at.add(const Duration(days: 1)),
            ineligibleVerified: true,
          );
          continue;
        }
        late final CaptureResult result;
        try {
          result = await capture(
            input,
            scope: uploadScope,
            sourceReportId: sourceId,
            trigger: supplementRecaptureTrigger,
            rawDetailSnapshot: snapshot,
            store: store,
            now: at,
            // An unverified ineligible row was never really compared with the
            // current personal data. Force one fresh revision so the spurious
            // verdict is cleared even when the payload did not change.
            force: unverifiedIneligible,
            beforeWrite: (tx) => verifySupplementSnapshotBeforeWrite(
              journal: tx,
              scope: scope,
              sourceId: sourceId,
              snapshot: snapshot,
              isCompact: isCompact,
            ),
          );
        } on PersonalSnapshotMovedException {
          await transient('personal_snapshot_moved');
          continue;
        } on UploadScopeChanged {
          await transient('upload_scope_changed');
          continue;
        } on LocalDraftRevoked {
          await transient('upload_scope_revoked');
          continue;
        } on FormatException catch (error) {
          await transient(error.message);
          continue;
        }
        if (result.eventId != null) {
          recaptured++;
          continue;
        }
        // The payload is eligible, so a missing event is a guard or scoping
        // refusal, never a permanent ineligible status. Keep the prior retry
        // with backoff and the bounded attempt cap.
        await transient('recapture_guard_rejected');
      } catch (_) {
        // One unexpected row must not stop the rest of the batch without a
        // backoff: otherwise the same twenty rows would be due again forever.
        await transient('recapture_error');
      }
    }
    return recaptured;
  } catch (_) {
    return 0;
  } finally {
    // One owner write for the whole twenty-row pass (b43 write budget). The
    // fallback `recordOutcome` path above already wrote per row, so only a
    // supplied batch recorder is flushed here.
    if (recordOutcomes != null && pendingOutcomes.isNotEmpty) {
      try {
        await recordOutcomes(List<RecaptureOutcomeEntry>.unmodifiable(
          pendingOutcomes,
        ));
      } catch (_) {
        // A failed batch write keeps the rows due for the next pass.
      }
    }
  }
}
