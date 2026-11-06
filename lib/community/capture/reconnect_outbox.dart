import 'dart:convert';

import '../community_store.dart';
import 'server_completed.dart' show deletionCleanupPending;

const reconnectOutboxKey = 'writer_reconnect_pending_v1';

class ReconnectPreparationFailure implements Exception {
  const ReconnectPreparationFailure(this.code);
  final String code;
}

/// Intent is durable before registration. A restart after server acceptance can
/// finish recovery with the stored new connection. Never rewrite old events.
Future<void> prepareReconnectOutbox(
  CommunityStore store, {
  required String? fingerprint,
  required String? consentGrantId,
  required Map<String, Object?> stored,
  required void Function() current,
}) async {
  if (fingerprint == null || fingerprint.trim().isEmpty) {
    throw const ReconnectPreparationFailure('fingerprint_missing');
  }
  if (consentGrantId == null || consentGrantId.trim().isEmpty) {
    throw const ReconnectPreparationFailure('consent_missing');
  }
  for (final key in ['dataset_key', 'connection_id']) {
    if (stored[key] is! String || (stored[key] as String).trim().isEmpty) {
      throw const ReconnectPreparationFailure('connection_missing');
    }
  }
  await store.transaction((tx) async {
    current();
    final local = await store.meta('local_dataset_id', tx);
    if (local == null || local.isEmpty) {
      throw const ReconnectPreparationFailure('local_dataset_missing');
    }
    final prior = await store.meta(reconnectOutboxKey, tx);
    if (prior != null) {
      final old = jsonDecode(prior) as Map;
      if (old['fingerprint'] == fingerprint &&
          old['dataset'] == stored['dataset_key'] &&
          old['local'] == local &&
          old['grant'] == consentGrantId) {
        return;
      }
    }
    await store.setMeta(
      reconnectOutboxKey,
      jsonEncode({
        'fingerprint': fingerprint,
        'dataset': stored['dataset_key'],
        'connection': stored['connection_id'],
        'grant': consentGrantId,
        'local': local,
      }),
      tx,
    );
    current();
  });
}

/// The explicit reconnect authorizes fresh events for the latest unsent report
/// in precisely the same local/account/dataset/consent scope. Journal evidence, ACKs,
/// deleted/foreign/held reports and sticky-v3 evidence remain untouched.
Future<void> recoverReconnectedOutbox(
  CommunityStore store, {
  required void Function() current,
  required String projectNamespace,
}) async {
  if (await store.meta(reconnectOutboxKey) == null) return;
  if (await deletionCleanupPending(store: store)) return;
  await store.transaction((tx) async {
    current();
    final raw = await store.meta(reconnectOutboxKey, tx);
    if (raw == null) return;
    // Recheck under the same write transaction as reissue: a deletion marker
    // may have arrived while waiting for the SQLite writer lock.
    if ((await tx.rawQuery(
      "SELECT 1 FROM meta WHERE substr(key,1,17)='deletion_pending:' LIMIT 1",
    )).isNotEmpty) {
      return;
    }
    final intent = jsonDecode(raw) as Map;
    final ctx = (await tx.query('context', where: 'id=1')).single;
    final local = await store.meta('local_dataset_id', tx);
    if (ctx['state'] != 'active' ||
        ctx['connection_id'] == intent['connection']) {
      return;
    }
    if (ctx['contributor_fingerprint'] != intent['fingerprint'] ||
        ctx['dataset_key'] != intent['dataset'] ||
        ctx['consent_grant_id'] != intent['grant'] ||
        local != intent['local']) {
      await tx.delete('meta', where: 'key=?', whereArgs: [reconnectOutboxKey]);
      return;
    }
    final activations = await tx.rawQuery(
      "SELECT key,value FROM meta WHERE substr(key,1,14)='v3_activation:'",
    );
    final sealed = activations.any((r) {
      final key = r['key'] as String;
      final slash = key.indexOf('/', 'v3_activation:'.length);
      if (slash < 0 || key.substring(slash + 1) != ctx['dataset_key']) {
        return false;
      }
      try {
        final fp =
            (jsonDecode(r['value'] as String)
                as Map)['contributor_fingerprint'];
        return fp == null || fp == ctx['contributor_fingerprint'];
      } catch (_) {
        return true;
      }
    });
    if (!sealed) {
      final rows = await tx.rawQuery(
        '''
SELECT j.* FROM report_latest l
JOIN source_journal j ON j.event_id=l.event_id
JOIN outbox o ON o.event_id=j.event_id
WHERE j.project_namespace=? AND j.local_dataset_id=? AND j.dataset_key IS ?
  AND j.contributor_fingerprint IS ? AND j.consent_grant_id IS ?
  AND (j.connection_id IS ? OR (o.state='blocked' AND o.last_error_code='context_mismatch'))
  AND j.eligible=1 AND j.ack_status IS NULL
  AND j.personal_save_state='saved'
  AND (j.blocked_reason IS NULL OR j.blocked_reason IN ('blocked:writer_superseded','context_mismatch'))
  AND (o.state IN ('pending','retry_wait','auth_required')
    OR (o.state='blocked' AND o.last_error_code IN ('writer_superseded','context_mismatch')))
''',
        [
          projectNamespace,
          local,
          intent['dataset'],
          intent['fingerprint'],
          intent['grant'],
          intent['connection'],
        ],
      );
      for (final old in rows) {
        current();
        final id = newUuidV4();
        final revision = await store.nextRevision(tx);
        await tx.insert('source_journal', {
          ...old,
          'event_id': id,
          'source_revision': revision,
          'event_type': 'reshare',
          'capture_trigger': 'reshare',
          'connection_id': ctx['connection_id'],
          'writer_epoch': ctx['writer_epoch'],
          'blocked_reason': null,
          'ack_status': null,
          'receipt_id': null,
          'acked_at': null,
          'projection_status': null,
          'rebuild_run_id': null,
        });
        await tx.insert('outbox', {
          'event_id': id,
          'state': 'pending',
          'attempt_count': 0,
          'enqueued_trigger': 'recovery',
          'enqueued_at': isoUtc(DateTime.now()),
        });
        // The fresh queue entry durably replaces older unsent snapshots of
        // this report. Keep their journal evidence, but do not keep reporting
        // the old writer rejection after the replacement has been uploaded.
        await tx.rawDelete(
          '''
DELETE FROM outbox WHERE event_id IN (
  SELECT event_id FROM source_journal
  WHERE local_dataset_id=? AND project_namespace=? AND dataset_key IS ?
    AND contributor_fingerprint IS ? AND consent_grant_id IS ?
    AND connection_id IS ? AND source_report_id=? AND source_revision<=?
    AND ack_status IS NULL
    AND (blocked_reason IS NULL OR blocked_reason IN ('blocked:writer_superseded','context_mismatch'))
) AND (state IN ('pending','retry_wait','auth_required')
  OR (state='blocked' AND last_error_code IN ('writer_superseded','context_mismatch')))
''',
          [
            local,
            old['project_namespace'],
            intent['dataset'],
            intent['fingerprint'],
            intent['grant'],
            old['connection_id'],
            old['source_report_id'],
            old['source_revision'],
          ],
        );
        await tx.update(
          'report_latest',
          {'event_id': id},
          where: 'local_dataset_id=? AND source_report_id=? AND event_id=?',
          whereArgs: [local, old['source_report_id'], old['event_id']],
        );
      }
    }
    current();
    await tx.delete('meta', where: 'key=?', whereArgs: [reconnectOutboxKey]);
  });
}
