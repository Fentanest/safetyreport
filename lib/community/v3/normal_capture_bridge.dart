import 'dart:convert';
import 'dart:math' as math;

import '../capture/rebuild_helpers.dart' show mergeNormalRebuildStaging;
import 'normal_personal_commit.dart';

import 'package:sqflite/sqflite.dart';

import '../capture/raw_capture_source.dart';
import '../sharing/sharing_status.dart';
import '../upload/share_upload_service.dart';
import '../upload/upload_policy.dart' show isReceiptUuid;
import 'client.dart';
import 'capture_retry_policy.dart';
import 'normal_observation.dart';
import 'normal_due.dart';
import 'metadata.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'upload.dart' show maxV3SourceRevision;
import 'wire.dart';
import 'report_state.dart';
import 'frozen_read_validation.dart';
import 'binding_recovery.dart' show v3OriginalReceiptEvidence;
import '../community_store.dart' show newUuidV4;
import '../ownership/upload_gate.dart';
import 'retired_product_origins.dart';

part 'normal_superseded_recovery.dart';

/// Saved normal journal -> the one v3 queue, before any historical ID scan.
/// Receives the ORIGINAL admitted writer/tx from the queue. No writer fallback,
/// payload copy, new journal event or current-binding overwrite is made here.
class NormalCaptureBridge {
  NormalCaptureBridge({
    required this.queue,
    required this.source,
    required this.state,
    required this.stateIn,
    required this.scope,
    required this.context,
    required this.sharing,
    this.reuploadRequiredSourceKeys = const {},
    this.excludedSourceKeys = const {},
  }) {
    if (queue.writeExecutor == null) {
      throw ArgumentError('normal_queue_writer_required');
    }
    if (queue.scope !=
        v3NormalQueueScope(
          namespace: scope.projectNamespace,
          owner: scope.ownerId,
          local: scope.localDatasetId,
          context: context,
        )) {
      throw ArgumentError('normal_queue_scope_mismatch');
    }
  }
  final V3SourceQueue queue;
  final V3StoredSource source;
  final SqlV3State state;
  final SqlV3State Function(Transaction) stateIn;
  final ShareUploadScope scope;
  final Map<String, Object?> context;
  final SharingStatusService sharing;
  final Set<String> reuploadRequiredSourceKeys;
  final Set<String> excludedSourceKeys;
  String get linkPrefix => 'capture_link:${queue.scope}:';
  String get retryPrefix => 'capture_retry:${normalObligationScope(scope)}:';
  String completionKey(String id) =>
      'completion_ref:${normalObligationScope(scope)}:${v3SourceKey(id)}';

  Future<void> _active() async {
    if (!await sharing.isSharingActiveForUpload()) {
      throw const V3Failure('sharing_not_allowed', retryable: false);
    }
    if (!await source.current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  Future<T> _write<T>(Future<T> Function(Transaction) action) =>
      queue.writeExecutor!<T>((tx) async {
        if (!await queue.current(tx)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        final result = await action(tx);
        if (!await queue.current(tx)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        return result;
      });

  Future<void> initialize() async {
    await _active();
    await _write<void>((tx) async {
      await queue.initialize(executor: tx);
      await stateIn(tx).initialize();
      await tx.execute(
        'CREATE INDEX IF NOT EXISTS normal_journal_source ON source_journal(project_namespace,local_dataset_id,dataset_key,contributor_fingerprint,consent_grant_id,source_report_id,source_revision DESC)',
      );
      await tx.execute(
        'CREATE INDEX IF NOT EXISTS normal_journal_recent ON source_journal(project_namespace,local_dataset_id,dataset_key,contributor_fingerprint,consent_grant_id,personal_save_state,source_revision DESC)',
      );
      await mergeNormalRebuildStaging(tx, scope);
    });
  }

  /// Legacy receipt evidence bounds new revisions for this writer. It never
  /// completes a V3 observation.
  Future<int> legacyRevisionFloor(
    String sourceId,
    Map<String, Object?> binding, {
    DatabaseExecutor? executor,
  }) async {
    final connection = binding['connection_id'];
    final grant = binding['consent_grant_id'];
    final epoch = binding['writer_epoch'];
    if (!isReceiptUuid(connection) ||
        !isReceiptUuid(grant) ||
        epoch is! int ||
        epoch < 1 ||
        epoch > maxV3SourceRevision ||
        grant != scope.consentGrantId ||
        !sameNormalBinding(binding, context)) {
      return 0;
    }
    final rows = await (executor ?? queue.db).rawQuery(
      '''SELECT j.source_revision,j.receipt_id FROM source_journal j
      WHERE $normalJournalScope AND j.source_report_id=?
        AND j.connection_id=? AND j.writer_epoch=?
        AND (j.ack_status IN ('stored','accepted','transferred','no_change','stale_ignored')
          OR (j.ack_status='duplicate' AND EXISTS (
            SELECT 1 FROM meta m WHERE m.key='raw_receipt:'||j.event_id
              AND m.value IN ('stored','accepted','transferred','no_change'))))
        AND typeof(j.source_revision)='integer' AND j.source_revision BETWEEN 1 AND ?
      ORDER BY j.source_revision DESC''',
      [
        ...normalJournalArgs(scope),
        sourceId,
        connection,
        epoch,
        maxV3SourceRevision,
      ],
    );
    for (final row in rows) {
      if (isReceiptUuid(row['receipt_id'])) return row['source_revision'] as int;
    }
    return 0;
  }

  Future<List<Map<String, Object?>>> candidates({
    int limit = 20,
    required int nowMs,
  }) async {
    if (limit < 1 || limit > 20) throw ArgumentError('normal_candidate_limit');
    // Keep both revision slots available to untried rows when holds come due.
    Future<List<Map<String, Object?>>> page(
      String order,
      int cap,
    ) => queue.db.rawQuery(
      '''SELECT $normalObservationColumns,j.personal_save_state,j.blocked_reason,j.ack_status
      FROM source_journal j LEFT JOIN v3_client_state r ON r.scope=? AND r.key=?||j.event_id
      WHERE $normalJournalScope AND j.personal_save_state='saved'
      AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
      AND COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)<=?
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE
        newer.project_namespace=j.project_namespace AND newer.local_dataset_id=j.local_dataset_id
        AND newer.dataset_key=j.dataset_key AND newer.contributor_fingerprint=j.contributor_fingerprint
        AND newer.consent_grant_id=j.consent_grant_id AND newer.source_report_id=j.source_report_id
        AND newer.source_revision>j.source_revision)
      AND NOT EXISTS(SELECT 1 FROM v3_client_state link
        WHERE link.scope=? AND link.key=?||j.event_id
          AND (j.capture_trigger<>'fine_estimate_resend'
            OR json_extract(link.value,'\$.client_observation_sha256')=j.payload_sha256))
      ORDER BY r.key IS NOT NULL, j.source_revision $order LIMIT ?''',
      [
        state.scope,
        retryPrefix,
        ...normalJournalArgs(scope),
        nowMs,
        state.scope,
        linkPrefix,
        cap,
      ],
    );
    final newest = await page('DESC', limit);
    if (limit == 1 || newest.length < limit) return newest;
    final oldest = await page('ASC', 1);
    if (oldest.isEmpty) return newest;
    final first = newest.take(limit - 1).toList();
    if (!first.any((r) => r['event_id'] == oldest.single['event_id'])) {
      first.add(oldest.single);
    }
    if (first.length < limit) first.add(newest.last);
    return first;
  }

  Future<bool> _samePersonal(
    DatabaseExecutor journal,
    NormalObservation observation, {
    bool exactSave = false,
  }) => matchesPersonalObservation(
    source.db,
    observation,
    journal: journal,
    scope: scope,
    exactSave: exactSave,
  );

  /// A result can arrive after this binding's alias was queued. Recheck the
  /// original evidence and the exact capture link before retiring the alias.
  Future<int> recoverCompletionAliases() async {
    await _active();
    final rows = await queue.db.rawQuery(
      '''SELECT q.item_id,q.identity,$normalObservationColumns FROM v3_source_queue q
      JOIN source_journal j ON j.source_report_id=q.source_id
      WHERE q.scope=? AND q.delivery='pending' AND q.source_state='ready' AND $normalJournalScope
        AND j.personal_save_state='saved' AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
        AND EXISTS(SELECT 1 FROM v3_client_state l WHERE l.scope=? AND l.key=?||j.event_id
          AND json_extract(l.value,'\$.queue_item_id')=q.item_id)
        AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=j.local_dataset_id
          AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
      ORDER BY q.priority DESC,q.position LIMIT 20''',
      [queue.scope, ...normalJournalArgs(scope), state.scope, linkPrefix],
    );
    final prepared =
        <
          ({
            Map<String, Object?> row,
            NormalObservation observation,
            Map<String, Object?>? completion,
            String? superseded,
          })
        >[];
    for (final row in rows) {
      final observation = NormalObservation.tryRead(row);
      if (observation == null) continue;
      if (reuploadRequiredSourceKeys.contains(
        v3SourceKey(observation.sourceId),
      )) {
        continue;
      }
      final reference = await normalCompletionReference(
        db: queue.db,
        state: state,
        scope: scope,
        observation: observation,
        adoptionBinding: context,
        personal: source.db,
        excluded: excludedSourceKeys.contains(
          v3SourceKey(observation.sourceId),
        ),
      );
      final completion =
          reference != null &&
              (reference['receipt_key'] as String).startsWith(
                'binding_recovery:',
              )
          ? reference
          : null;
      final superseded = completion == null
          ? await normalSupersededEventForObservation(state, scope, observation)
          : null;
      if (completion == null && superseded == null) continue;
      final loaded = await source.load(observation.sourceId);
      if (loaded.state != RawSnapshotState.ready ||
          loaded.snapshot == null ||
          (loaded.snapshot!['raw'] as Map)['sha256'] != observation.rawSha ||
          loaded.snapshot!['supplement_sha256'] != observation.supplementSha) {
        continue;
      }
      prepared.add((
        row: row,
        observation: observation,
        completion: completion,
        superseded: superseded,
      ));
    }
    if (prepared.isEmpty) return 0;
    return _write((tx) async {
      final durable = stateIn(tx);
      var count = 0;
      for (final p in prepared) {
        final latest = await readNormalObservation(
          tx,
          scope,
          p.observation.sourceId,
        );
        if (latest == null ||
            latest.eventId != p.observation.eventId ||
            latest.revision != p.observation.revision ||
            !await _samePersonal(tx, latest)) {
          continue;
        }
        final key = '$linkPrefix${latest.eventId}',
            link = await durable.read('$linkPrefix${latest.eventId}');
        if (link == null || link['queue_item_id'] != p.row['item_id']) continue;
        final completion = p.completion, superseded = p.superseded;
        if (completion != null) {
          if (!await validateNormalCompletionReference(
            db: tx,
            state: durable,
            scope: scope,
            observation: latest,
            reference: completion,
            adoptionBinding: context,
            personal: source.db,
          )) {
            continue;
          }
        } else {
          final fields = normalCaptureLinkObservationFields(latest);
          if (superseded == null ||
              link['scope'] != normalObligationScope(scope) ||
              link['client_observation_sha256'] !=
                  latest.clientObservationSha ||
              fields.entries.any(
                (field) => v3Hash(link[field.key]) != v3Hash(field.value),
              ) ||
              await durable.read(
                    'intent_item:${v3Hash(queue.scope)}:${p.row['item_id']}',
                  ) !=
                  null ||
              await normalSupersededEventForObservation(
                    durable,
                    scope,
                    latest,
                  ) !=
                  superseded ||
              await validatedV3ServerSuperseded(durable, superseded) == null) {
            continue;
          }
        }
        final identity = v3SourceIdentity(
          sourceId: latest.sourceId,
          state: 'ready',
          rawSha256: latest.rawSha,
          supplementSha256: latest.wireSupplementSha,
        );
        if (identity != p.row['identity']) continue;
        final changed = await tx.rawUpdate(
          "UPDATE v3_source_queue SET delivery='superseded' WHERE scope=? AND item_id=? AND identity=? AND delivery='pending'",
          [queue.scope, p.row['item_id'], identity],
        );
        if (changed != 1) continue;
        if (completion != null) {
          await durable.write(completionKey(latest.sourceId), completion);
          await durable.write(key, {
            ...link,
            'completion_key': completionKey(latest.sourceId),
            'resolved_queue_item_id': p.row['item_id'],
          });
        } else {
          await durable.write(key, {
            ...normalCaptureLinkObservationFields(latest),
            'scope': normalObligationScope(scope),
            if (latest.clientObservationSha != null)
              'client_observation_sha256': latest.clientObservationSha,
            'server_superseded_event_id': superseded,
            'resolved_queue_item_id': p.row['item_id'],
          });
        }
        count++;
      }
      return count;
    });
  }

  Future<int> link({DateTime? now, int pageBudget = 5}) async {
    await _active();
    if (pageBudget < 1 || pageBudget > 5) {
      throw ArgumentError('normal_page_budget');
    }
    final at = now ?? DateTime.now();
    await recoverPending(now: at);
    var linked = await _recoverClosedUnlinkedLinks(at);
    linked += await recoverCompletionAliases();
    for (var page = 0; page < pageBudget; page++) {
      final rows = await candidates(nowMs: at.millisecondsSinceEpoch);
      if (rows.isEmpty) break;
      // At most twenty bodies are alive. Nothing is duplicated into community DB.
      final prepared =
          <
            (
              Map<String, Object?>,
              NormalObservation?,
              Map<String, Object?>?,
              String?,
            )
          >[];
      for (final row in rows) {
        final observation = NormalObservation.tryRead(row);
        if (observation == null) {
          prepared.add((row, null, null, 'journal_raw_format_unrecognized'));
          continue;
        }
        final loaded = await source.load(observation.sourceId);
        final snapshot = loaded.snapshot;
        final reason = loaded.state != RawSnapshotState.ready
            ? (observation.isCompact
                  ? 'personal_raw_${loaded.state.name}'
                  : loaded.state.name)
            : snapshot == null
            ? 'personal_raw_unavailable'
            : (snapshot['raw'] as Map)['sha256'] != observation.rawSha ||
                  snapshot['supplement_sha256'] != observation.supplementSha
            ? 'raw_observation_mismatch'
            : null;
        prepared.add((
          row,
          observation,
          reason == null ? snapshot : null,
          reason,
        ));
      }
      linked += await _write<int>((tx) async {
        final durable = stateIn(tx);
        var count = 0;
        for (final (row, observation, snapshot, reason) in prepared) {
          final sourceId = row['source_report_id'] as String;
          final eventId = row['event_id'] as String;
          final latest = await readNormalJournalRow(tx, scope, sourceId);
          if (latest == null ||
              latest.entries.any((field) => row[field.key] != field.value)) {
            continue;
          }
          final key = '$linkPrefix$eventId';
          final oldLink = await durable.read(key);
          if (oldLink != null &&
              (observation?.clientObservationSha == null ||
                  oldLink['client_observation_sha256'] ==
                      observation!.clientObservationSha)) {
            continue;
          }
          if (observation == null ||
              reason != null ||
              !await _samePersonal(tx, observation)) {
            await _hold(
              durable,
              sourceId,
              eventId,
              reason ??
                  (observation?.isCompact == true
                      ? 'compact_personal_lineage_unproven'
                      : 'personal_snapshot_changed'),
              at,
            );
            continue;
          }
          final reuploadRequired = reuploadRequiredSourceKeys.contains(
            v3SourceKey(observation.sourceId),
          );
          final reference = await normalCompletionReference(
            db: tx,
            state: durable,
            scope: scope,
            observation: observation,
            reuploadRequired: reuploadRequired,
            excluded: excludedSourceKeys.contains(v3SourceKey(sourceId)),
            personal: source.db,
            adoptionBinding: context,
          );
          final complete = normalAdoptedCompletion(reference) ? null : reference;
          final Map<String, Object?> link = {
            ...normalCaptureLinkObservationFields(observation),
            'scope': normalObligationScope(scope),
            if (observation.alternateWireSupplementSha != null)
              'wire_hash_checked': true,
            if (observation.clientObservationSha != null)
              'client_observation_sha256': observation.clientObservationSha,
          };
          final superseded = complete != null || reuploadRequired
              ? null
              : await normalSupersededEventForObservation(
                  durable,
                  scope,
                  observation,
                );
          final held =
              complete != null || reuploadRequired || superseded != null
              ? null
              : await normalOwnershipHoldForObservation(
                  durable,
                  scope,
                  observation,
                );
          if (complete != null) {
            await durable.write(completionKey(observation.sourceId), complete);
            link['completion_key'] = completionKey(observation.sourceId);
          } else if (superseded != null) {
            if (await validatedV3ServerSuperseded(durable, superseded) ==
                null) {
              await durable.write('$retryPrefix${observation.eventId}', {
                'source_id': observation.sourceId,
                'journal_event_id': observation.eventId,
                'retries': (row['retries'] as int) + 1,
                'reason': 'original_ack_unconfirmed',
                'next_retry_ms': at
                    .add(const Duration(minutes: 1))
                    .millisecondsSinceEpoch,
              });
              continue;
            }
            link['server_superseded_event_id'] = superseded;
          } else if (held != null) {
            link['ownership_unconfirmed_event_id'] = held;
          } else {
            if (observation.isCompact && row['ack_status'] == 'quarantined') {
              await _hold(
                durable,
                sourceId,
                eventId,
                'legacy_ack_quarantined',
                at,
              );
              continue;
            }
            final item = V3SourceItem(
              observation.sourceId,
              'ready',
              v3ReadyInput(
                observation.sourceId,
                snapshot!,
                observation.isCompact
                    ? at
                    : DateTime.parse(observation.capturedAt),
              ),
            );
            final queued = await queue.enqueueIn(
              tx,
              item,
              priority: observation.isCompact ? 0 : observation.revision,
              retryDelivered: true,
            );
            link['queue_item_id'] = queued.itemId;
          }
          await durable.write(key, link);
          await durable.remove('$retryPrefix${observation.eventId}');
          count++;
        }
        return count;
      });
      if (rows.length < 20) break;
    }
    return linked;
  }

  /// Older releases delivered the wire event without its journal witness.
  /// Reuse only matching frozen evidence. A failed match gets a new queue item
  /// from the exact still-saved personal bytes, never a rewritten old receipt.
  ///
  /// Verification order is fixed. The nine-fold frozen evidence chain is
  /// checked first, so a row that is already complete finishes with zero
  /// network even when the personal copy changed afterwards. Only a failed
  /// chain compares the personal snapshot and re-queues the current bytes.
  Future<int> _recoverClosedUnlinkedLinks(DateTime at) async {
    final rows = await queue.db.rawQuery(
      '''SELECT $normalObservationColumns,q.item_id $normalClosedHashCandidates
      AND COALESCE(json_extract(r.value,'\$.next_retry_ms'),0)<=?
      ORDER BY j.source_revision LIMIT 20''',
      [
        ...normalClosedHashArgs(state.scope, queue.scope, scope),
        at.millisecondsSinceEpoch,
      ],
    );
    // Load every body before entering the write transaction. The whole page
    // then shares one owner write permit instead of one per row.
    final prepared =
        <
          ({
            Map<String, Object?> row,
            NormalObservation observation,
            RawSnapshotState state,
            Map<String, Object?>? snapshot,
          })
        >[];
    for (final row in rows) {
      final original = NormalObservation.tryRead(row);
      if (original == null) continue;
      final loaded = await source.load(original.sourceId);
      prepared.add((
        row: row,
        observation: original,
        state: loaded.state,
        snapshot: loaded.snapshot,
      ));
    }
    if (prepared.isEmpty) return 0;
    return _write<int>((tx) async {
      final durable = stateIn(tx);
      var count = 0;
      for (final p in prepared) {
        final row = p.row;
        final original = p.observation;
        final snapshot = p.snapshot;
        final latest = await readNormalObservation(
          tx,
          scope,
          original.sourceId,
        );
        if (latest == null ||
            latest.eventId != original.eventId ||
            latest.revision != original.revision ||
            latest.wireSupplementSha != original.wireSupplementSha) {
          continue;
        }
        final key = '$linkPrefix${latest.eventId}';
        final link = await durable.read(key);
        if (link == null ||
            link['unlinked_evidence_checked'] != null ||
            link['completion_key'] != null ||
            link['queue_item_id'] != row['item_id'] ||
            link['scope'] != normalObligationScope(scope) ||
            link['client_observation_sha256'] != latest.clientObservationSha ||
            normalCaptureLinkObservationFields(latest).entries.any(
              (field) => v3Hash(link[field.key]) != v3Hash(field.value),
            )) {
          continue;
        }
        final queued = await tx.query(
          'v3_source_queue',
          columns: ['source_id', 'delivery'],
          where: 'scope=? AND item_id=?',
          whereArgs: [queue.scope, row['item_id']],
        );
        if (queued.isEmpty ||
            queued.single['source_id'] != latest.sourceId ||
            queued.single['delivery'] != 'delivered') {
          continue;
        }
        if (excludedSourceKeys.contains(v3SourceKey(latest.sourceId))) {
          await _hold(
            durable,
            latest.sourceId,
            latest.eventId,
            'ownership_excluded',
            at,
          );
          continue;
        }
        final reupload = reuploadRequiredSourceKeys.contains(
          v3SourceKey(latest.sourceId),
        );
        final reference = await normalCompletionReference(
          db: tx,
          state: durable,
          scope: scope,
          observation: latest,
          reuploadRequired: reupload,
          adoptionBinding: context,
          personal: source.db,
        );
        final complete = normalAdoptedCompletion(reference) ? null : reference;
        final updated = {
          ...link,
          'unlinked_evidence_checked': true,
          'wire_hash_checked': true,
        };
        if (complete != null) {
          final completion = completionKey(latest.sourceId);
          await durable.write(completion, complete);
          updated['completion_key'] = completion;
          await durable.write(key, updated);
          await durable.remove('$retryPrefix${latest.eventId}');
          count++;
          continue;
        }
        // The nine-fold evidence did not match. Only now compare the exact
        // personal snapshot and re-queue the still-saved bytes for delivery.
        if (p.state != RawSnapshotState.ready ||
            snapshot == null ||
            (snapshot['raw'] as Map)['sha256'] != latest.rawSha ||
            v3Hash(snapshot['supplement']) != latest.wireSupplementSha ||
            !await _samePersonal(tx, latest)) {
          await _hold(
            durable,
            latest.sourceId,
            latest.eventId,
            p.state == RawSnapshotState.ready
                ? 'personal_snapshot_changed'
                : 'personal_raw_${p.state.name}',
            at,
          );
          continue;
        }
        final superseded = reupload
            ? null
            : await normalSupersededEventForObservation(
                durable,
                scope,
                latest,
              );
        if (superseded != null) {
          if (await validatedV3ServerSuperseded(durable, superseded) == null) {
            await _hold(
              durable,
              latest.sourceId,
              latest.eventId,
              'original_ack_unconfirmed',
              at,
            );
            continue;
          }
        } else {
          final oldSettlement = await durable.read(
            'settlement:${v3Hash(queue.scope)}:${row['item_id']}',
          );
          if (!reupload && oldSettlement?['kind'] == 'serverSuperseded') {
            await _hold(
              durable,
              latest.sourceId,
              latest.eventId,
              'original_ack_unconfirmed',
              at,
            );
            continue;
          }
          final item = V3SourceItem(
            latest.sourceId,
            'ready',
            v3ReadyInput(
              latest.sourceId,
              snapshot,
              latest.isCompact ? at : DateTime.parse(latest.capturedAt),
            ),
          );
          final retry = await queue.enqueueIn(
            tx,
            item,
            priority: latest.isCompact ? 0 : latest.revision,
            retryDelivered: true,
          );
          updated['queue_item_id'] = retry.itemId;
          updated.remove('completion_key');
        }
        await durable.write(key, updated);
        await durable.remove('$retryPrefix${latest.eventId}');
        count++;
      }
      return count;
    });
  }

  /// Exact raw recovery of the personal-save -> saved marker crash cut.
  /// Original journal scope/binding/timestamp are never rewritten.
  Future<int> recoverPending({required DateTime now}) async {
    await _active();
    final rows = await queue.db.rawQuery('''SELECT $normalObservationColumns
      FROM source_journal j WHERE $normalJournalScope
      AND j.personal_save_state='pending'
      AND j.capture_trigger IN ($recoverablePendingTriggersSql)
      AND j.blocked_reason IS NULL AND j.raw_event_json IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE
        newer.local_dataset_id=j.local_dataset_id AND newer.source_report_id=j.source_report_id
        AND newer.source_revision>j.source_revision)
      ORDER BY j.source_revision DESC LIMIT 20''', normalJournalArgs(scope));
    final matching = <NormalObservation>[];
    for (final row in rows) {
      final observation = NormalObservation.tryRead(row);
      final metadata = observation?.rawMetadata;
      if (observation == null || metadata == null) continue;
      final loaded = await source.load(observation.sourceId);
      if (loaded.state == RawSnapshotState.ready &&
          loaded.snapshot != null &&
          (loaded.snapshot!['raw'] as Map)['sha256'] == observation.rawSha &&
          loaded.snapshot!['supplement_sha256'] == observation.supplementSha &&
          (loaded.snapshot!['raw'] as Map)['fetched_at'] ==
              metadata.fetchedAt &&
          (loaded.snapshot!['raw'] as Map)['source'] == metadata.source) {
        matching.add(observation);
      }
    }
    if (matching.isEmpty) return 0;
    return _write<int>((tx) async {
      var fixed = 0;
      for (final observation in matching) {
        if (!await _samePersonal(tx, observation, exactSave: true)) continue;
        // Same original candidate, still latest; no external status string test.
        fixed += await tx.rawUpdate(
          '''UPDATE source_journal SET personal_save_state='saved'
          WHERE event_id=? AND source_revision=? AND personal_save_state='pending'
          AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=?
            AND newer.source_report_id=? AND newer.source_revision>?)''',
          [
            observation.eventId,
            observation.revision,
            scope.localDatasetId,
            observation.sourceId,
            observation.revision,
          ],
        );
      }
      return fixed;
    });
  }

  /// Part 2A recapture outcome writer. It only touches the existing
  /// `capture_retry:*` JSON so `v3_client_state` keeps its frozen key set.
  /// The required fields (`journal_event_id`, `source_id`, `retries`,
  /// `next_retry_ms`, `reason`) are preserved; the recapture attempt details
  /// and the `ineligible_verified` seal are optional fields inside the same
  /// JSON object.
  Future<bool> recordRecaptureOutcome(
    String sourceId,
    String eventId,
    String reason,
    DateTime at, {
    int? recaptureAttempts,
    String? lastError,
    DateTime? nextRetryAt,
    bool onlyIfStillLatest = true,
    bool? ineligibleVerified,
  }) async =>
      await recordRecaptureOutcomes([
            RecaptureOutcomeEntry(
              sourceId: sourceId,
              eventId: eventId,
              reason: reason,
              at: at,
              recaptureAttempts: recaptureAttempts,
              lastError: lastError,
              nextRetryAt: nextRetryAt,
              onlyIfStillLatest: onlyIfStillLatest,
              ineligibleVerified: ineligibleVerified,
            ),
          ]) ==
          1;

  /// Writes a whole recapture verdict batch in one owner write transaction.
  /// Returns how many entries were actually written (stale `event_id`s are
  /// skipped, exactly like the single-row writer).
  Future<int> recordRecaptureOutcomes(
    List<RecaptureOutcomeEntry> entries,
  ) async {
    if (entries.isEmpty) return 0;
    return _write<int>((tx) async {
      final durable = stateIn(tx);
      var written = 0;
      for (final entry in entries) {
        if (entry.onlyIfStillLatest) {
          final latest = await tx.rawQuery(
            'SELECT j.event_id FROM source_journal j WHERE $normalJournalScope '
            'AND j.source_report_id=? ORDER BY j.source_revision DESC LIMIT 1',
            [...normalJournalArgs(scope), entry.sourceId],
          );
          if (latest.isEmpty || latest.single['event_id'] != entry.eventId) {
            continue;
          }
        }
        final key = '$retryPrefix${entry.eventId}';
        final prior = await durable.read(key);
        final priorAttempts = prior?['recapture_attempts'];
        final attempts =
            entry.recaptureAttempts ??
            (priorAttempts is int ? priorAttempts : 0);
        final priorRetries = prior?['retries'];
        final retries = priorRetries is int && priorRetries >= 1
            ? priorRetries
            : 1;
        final priorNext = prior?['next_retry_ms'];
        final nextMs =
            entry.nextRetryAt?.millisecondsSinceEpoch ??
            (priorNext is int ? priorNext : null) ??
            entry.at
                .add(recaptureBackoff(attempts < 1 ? 1 : attempts))
                .millisecondsSinceEpoch;
        await durable.write(key, {
          'source_id': entry.sourceId,
          'journal_event_id': entry.eventId,
          'retries': retries,
          'reason': entry.reason,
          'next_retry_ms': nextMs,
          'recapture_attempts': ?entry.recaptureAttempts,
          if (entry.recaptureAttempts != null)
            'recapture_last_attempt_ms': entry.at.millisecondsSinceEpoch,
          'recapture_last_error': ?entry.lastError,
          if (entry.ineligibleVerified != null)
            ineligibleVerifiedField: entry.ineligibleVerified,
        });
        written++;
      }
      return written;
    });
  }

  Future<void> _hold(
    SqlV3State durable,
    String sourceId,
    String eventId,
    String reason,
    DateTime at,
  ) async {
    final key = '$retryPrefix$eventId';
    final prior = await durable.read(key);
    final retries = prior == null ? 0 : prior['retries'] as int;
    // A journal hold stays pending, so keep checking even at the daily cap.
    final delay = retries >= 7
        ? const Duration(days: 1)
        : Duration(minutes: 15 * (1 << retries));
    await durable.write(key, {
      'source_id': sourceId,
      'journal_event_id': eventId,
      'retries': retries + 1,
      'reason': reason,
      'next_retry_ms': at.add(delay).millisecondsSinceEpoch,
    });
  }

  /// An already linked compact row still owes its original content when the
  /// personal copy changes or goes missing between queueing and draining.
  Future<bool> holdLinkedCompact(
    String sourceId,
    String itemId,
    String reason,
  ) async {
    final row = await readNormalJournalRow(queue.db, scope, sourceId);
    if (row?['raw_compact_type'] != 'true') return false;
    return _write((tx) async {
      final latest = await readNormalJournalRow(tx, scope, sourceId);
      if (latest?['raw_compact_type'] != 'true') return false;
      final eventId = latest!['event_id'] as String;
      final durable = stateIn(tx);
      final link = await durable.read('$linkPrefix$eventId');
      if (link?['queue_item_id'] != itemId) return false;
      await _hold(durable, sourceId, eventId, reason, DateTime.now());
      return true;
    });
  }

  Future<Map<String, Object?>> inputFor(
    String id,
    Map<String, Object?> snapshot,
  ) async {
    final row = await readNormalJournalRow(queue.db, scope, id);
    final observation = row == null ? null : NormalObservation.tryRead(row);
    if (observation == null ||
        (snapshot['raw'] as Map)['sha256'] != observation.rawSha ||
        snapshot['supplement_sha256'] != observation.supplementSha) {
      throw const V3Failure('normal_observation_changed', retryable: true);
    }
    if (observation.isCompact) {
      if (row!['ack_status'] == 'quarantined') {
        throw const V3Failure(
          'normal_observation_changed',
          reason: 'legacy_ack_quarantined',
          retryable: true,
        );
      }
      if (!await _samePersonal(queue.db, observation)) {
        throw const V3Failure(
          'normal_observation_changed',
          reason: 'compact_personal_lineage_unproven',
          retryable: true,
        );
      }
      final retryKey = '$retryPrefix${observation.eventId}';
      if (await state.read(retryKey) != null) {
        await _write((tx) => stateIn(tx).remove(retryKey));
      }
      if (observation.clientObservationSha == null) {
        return v3ReadyInput(id, snapshot, DateTime.now());
      }
    }
    final input = v3ReadyInput(
      id,
      snapshot,
      DateTime.parse(observation.capturedAt),
    );
    final sameBinding = [
      'connection_id',
      'consent_grant_id',
      'writer_epoch',
    ].every((key) => observation.binding[key] == context[key]);
    final comparison = observation.clientObservationSha == null
        ? const <String, Object?>{}
        : await _resendComparison(observation);
    return {
      ...input,
      ...comparison,
      'metadata': {
        'collection_purpose': sameBinding && comparison.isEmpty
            ? 'sync'
            : 'recovery',
        'freshly_fetched':
            sameBinding &&
            {'realtime', 'rebuild'}.contains(observation.trigger),
        'original_client_version': null,
        'collected_at': (snapshot['raw'] as Map)['fetched_at'],
      },
    };
  }

  Future<Map<String, Object?>> _resendComparison(
    NormalObservation observation,
  ) async {
    final rows = await queue.db.query(
      'source_journal',
      columns: ['payload_json'],
      where: 'event_id=?',
      whereArgs: [observation.eventId],
    );
    if (rows.isNotEmpty) {
      try {
        final payload = jsonDecode(rows.single['payload_json'] as String);
        if (payload is Map &&
            v3Hash(payload) == observation.clientObservationSha) {
          return {
            'client_observation': payload,
            'client_observation_sha256': observation.clientObservationSha,
          };
        }
      } on FormatException {
        // An invalid comparison cannot satisfy the resend.
      }
    }
    throw const V3Failure(
      'normal_observation_changed',
      reason: 'resend_comparison_unavailable',
      retryable: true,
    );
  }

  Future<Map<String, Object?>?> journalEvidence(
    Map<String, Object?> input,
  ) async {
    final observation = await readNormalObservation(
      queue.db,
      scope,
      input['source_report_id'] as String,
    );
    if (observation?.clientObservationSha !=
        input['client_observation_sha256']) {
      throw StateError('unresolved');
    }
    if (observation == null ||
        observation.rawSha != (input['raw'] as Map)['sha256'] ||
        observation.wireSupplementSha != input['supplement_sha256']) {
      return null;
    }
    final head = await state.read('head:${observation.sourceId}');
    final id = (head?['event'] as Map?)?['event_id'];
    return {
      'journal_event_id': observation.eventId,
      'journal_revision': observation.revision,
      'raw_sha256': observation.rawSha,
      'supplement_sha256': observation.wireSupplementSha,
      '_lineage_changed':
          id is String &&
          await normalLineageChanged(queue.db, state, scope, observation, id),
    };
  }
}
