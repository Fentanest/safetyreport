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

/// Explicit reconnect keeps its durable intent and existing candidate rules.
Future<void> recoverReconnectedOutbox(
  CommunityStore store, {
  required void Function() current,
  required String projectNamespace,
  void Function()? onReplay,
}) async {
  await _recoverOutbox(
    store,
    current: current,
    projectNamespace: projectNamespace,
    onReplay: onReplay,
  );
}

/// Only call after fresh server status, session binding and local ownership have
/// been verified. The snapshot must still match inside the reissue transaction.
/// Unlike takeover recovery this only retries latest blocked/context_mismatch.
/// `unconfigured` means capture had no server URL; accept it only with the same
/// nonempty local/account/grant/dataset and a confirmed current server scope.
Future<int> recoverVerifiedOutbox(
  CommunityStore store, {
  required void Function() current,
  required String projectNamespace,
  required Map<String, Object?> verifiedContext,
}) => _recoverOutbox(
  store,
  current: current,
  projectNamespace: projectNamespace,
  verifiedContext: verifiedContext,
);

Future<int> _recoverOutbox(
  CommunityStore store, {
  required void Function() current,
  required String projectNamespace,
  Map<String, Object?>? verifiedContext,
  void Function()? onReplay,
}) async {
  final automatic = verifiedContext != null;
  if (!automatic && await store.meta(reconnectOutboxKey) == null) return 0;
  if (await deletionCleanupPending(store: store)) return 0;
  return store.transaction((tx) async {
    current();
    final raw = await store.meta(reconnectOutboxKey, tx);
    if (!automatic && raw == null) return 0;
    // Recheck after acquiring the writer lock, in the reissue transaction.
    if ((await tx.rawQuery(
      "SELECT 1 FROM meta WHERE substr(key,1,17)='deletion_pending:' LIMIT 1",
    )).isNotEmpty) {
      return 0;
    }
    final ctx = (await tx.query('context', where: 'id=1')).single;
    final local = await store.meta('local_dataset_id', tx);
    if (ctx['state'] != 'active') return 0;
    Map? intent;
    if (automatic) {
      if (projectNamespace.isEmpty ||
          projectNamespace == 'unconfigured' ||
          local == null ||
          local.isEmpty ||
          local != verifiedContext['local_dataset_id']) {
        return 0;
      }
      for (final key in [
        'contributor_fingerprint',
        'dataset_key',
        'consent_grant_id',
        'connection_id',
      ]) {
        if (ctx[key] is! String || (ctx[key] as String).trim().isEmpty) {
          return 0;
        }
      }
      if (!contextFields.every((key) => ctx[key] == verifiedContext[key])) {
        return 0;
      }
    } else {
      intent = jsonDecode(raw!) as Map;
      if (ctx['connection_id'] == intent['connection']) return 0;
      if (ctx['contributor_fingerprint'] != intent['fingerprint'] ||
          ctx['dataset_key'] != intent['dataset'] ||
          ctx['consent_grant_id'] != intent['grant'] ||
          local != intent['local']) {
        await tx.delete(
          'meta',
          where: 'key=?',
          whereArgs: [reconnectOutboxKey],
        );
        return 0;
      }
    }
    onReplay?.call();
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
    var recovered = 0;
    if (!sealed) {
      final rows = await tx.rawQuery(
        '''
SELECT j.* FROM report_latest l
JOIN source_journal j ON j.event_id=l.event_id
JOIN outbox o ON o.event_id=j.event_id
WHERE l.local_dataset_id=? AND j.local_dataset_id=l.local_dataset_id
  AND j.source_report_id=l.source_report_id
  AND (j.project_namespace=? OR (?=1 AND j.project_namespace='unconfigured'))
  AND j.dataset_key IS ? AND j.contributor_fingerprint IS ? AND j.consent_grant_id IS ?
  AND j.eligible=1 AND j.ack_status IS NULL AND j.personal_save_state='saved'
  AND (j.blocked_reason IS NULL OR j.blocked_reason IN ('blocked:writer_superseded','context_mismatch'))
  AND ((?=1 AND o.state='blocked' AND o.last_error_code='context_mismatch')
    OR (?=0 AND (j.connection_id IS ? OR (o.state='blocked' AND o.last_error_code='context_mismatch'))
      AND (o.state IN ('pending','retry_wait','auth_required')
        OR (o.state='blocked' AND o.last_error_code IN ('writer_superseded','context_mismatch')))))
  AND NOT EXISTS (
    SELECT 1 FROM source_journal d
    WHERE d.local_dataset_id=j.local_dataset_id AND d.source_report_id=j.source_report_id
      AND d.dataset_key IS j.dataset_key AND d.contributor_fingerprint IS j.contributor_fingerprint
      AND d.consent_grant_id IS j.consent_grant_id AND d.blocked_reason='deleted_by_user'
  )
''',
        [
          local,
          projectNamespace,
          automatic ? 1 : 0,
          ctx['dataset_key'],
          ctx['contributor_fingerprint'],
          ctx['consent_grant_id'],
          automatic ? 1 : 0,
          automatic ? 1 : 0,
          intent?['connection'],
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
          'project_namespace': projectNamespace,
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
            ctx['dataset_key'],
            ctx['contributor_fingerprint'],
            ctx['consent_grant_id'],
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
        recovered++;
      }
    }
    current();
    if (!automatic) {
      await tx.delete('meta', where: 'key=?', whereArgs: [reconnectOutboxKey]);
    }
    return recovered;
  });
}
