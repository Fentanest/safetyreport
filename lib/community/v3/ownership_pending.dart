import 'frozen_read_validation.dart';
import 'persistence.dart';
import 'wire.dart';

const v3OwnershipUnconfirmed = 'ownership_unconfirmed:';
const v3WriteAttempt = 'write_attempt:';

bool v3IsOwnershipRenewal(Map? renewal) => const {
  'ownership_blocked',
  'ownership_refresh_required',
  'ownership_rebuild_required',
}.contains(renewal?['code']);

BigInt? v3OwnershipRenewalMinimum(
  String id,
  Map<String, Object?> body,
  Map<String, Object?> renewal,
) {
  final identity = v3WriteIdentity(id, body);
  if (identity == null || renewal['scope'] is! Map) return null;
  final blocked = v3RefusalRevision(renewal['write_refusal'], body);
  if (blocked != null) return blocked + BigInt.one;
  final unsent = renewal['proven_unsent'];
  if (unsent is Map && v3SameWrite(unsent, identity)) return BigInt.zero;
  final refresh = BigInt.tryParse('${renewal['confirmed_refresh']}');
  final prior = BigInt.tryParse('${body['account_control_revision']}');
  final matched = renewal['confirmed_refresh_origin'];
  return refresh != null &&
          prior != null &&
          refresh > prior &&
          matched is Map &&
          v3SameWrite(matched, identity)
      ? refresh
      : null;
}

Map<String, Object?>? v3WriteIdentity(String id, Map<String, Object?> body) {
  final event = v3SingleFrozenEvent(body);
  final raw = event?['raw'];
  if (body['purpose'] != 'upload' ||
      body['request_id'] is! String ||
      event?['event_id'] != id ||
      event?['source_report_id'] is! String ||
      raw is! Map ||
      raw['sha256'] is! String ||
      event?['supplement_sha256'] is! String) {
    return null;
  }
  return {
    'event_id': id,
    'request_id': body['request_id'],
    'request_digest': v3HashForRequest(body),
    'source_id': event!['source_report_id'],
    'raw_sha256': raw['sha256'],
    'supplement_sha256': event['supplement_sha256'],
    'account_id': body['account_id'],
    'dataset_key': body['dataset_key'],
    'consent_grant_id': body['consent_grant_id'],
    'connection_id': body['connection_id'],
    'writer_epoch': body['writer_epoch'],
  };
}

bool v3SameWrite(Map? stored, Map<String, Object?> identity) =>
    stored != null &&
    identity.entries.every((field) => stored[field.key] == field.value);

bool v3AckMatchesOriginal(
  Map<String, Object?>? ack,
  Map<String, Object?> body,
) {
  if (ack == null) return false;
  try {
    validateV3Ack(ack, body, v3HashForRequest(body));
    return true;
  } on FormatException {
    return false;
  }
}

Future<Map<String, Object?>?> v3HeldOriginal(
  V3State state,
  String id, {
  bool includeAwaiting = false,
}) async {
  final hold = await state.read('$v3OwnershipUnconfirmed$id');
  if (hold == null || (!includeAwaiting && hold['awaiting_renewal'] == true)) {
    return null;
  }
  final batch = await state.read('batch:$id');
  final renewal = batch == null ? await state.read('renewal:$id') : null;
  final body =
      batch ?? (v3IsOwnershipRenewal(renewal) ? renewal!['body'] : null);
  if (body is! Map<String, Object?>) return null;
  final identity = v3WriteIdentity(id, body);
  return identity != null && v3SameWrite(hold, identity) ? body : null;
}

Future<Map<String, Object?>> v3OwnershipMarker(
  V3State tx,
  String id,
  Map<String, Object?> identity, {
  bool awaitingRenewal = false,
}) async {
  final observation = await tx.read('observation:$id');
  final journal = observation?['journal_event_id'];
  final revision = observation?['journal_revision'];
  return {
    ...identity,
    if (awaitingRenewal) 'awaiting_renewal': true,
    if (journal is String &&
        revision is int &&
        observation?['source_report_id'] == identity['source_id'] &&
        observation?['raw_sha256'] == identity['raw_sha256'] &&
        observation?['supplement_sha256'] == identity['supplement_sha256']) ...{
      'journal_event_id': journal,
      'journal_revision': revision,
    },
  };
}

BigInt? v3RefusalRevision(Object? value, Map<String, Object?> body) {
  const fields = {
    'version',
    'outcome',
    'route',
    'request_id',
    'request_digest',
    'blocked_revision',
  };
  if (value is! Map ||
      value.length != fields.length ||
      !fields.every(value.containsKey) ||
      value['version'] is! int ||
      value['version'] != 1 ||
      value['outcome'] != 'not_stored' ||
      value['route'] != '/community-ingest-v3' ||
      value['request_id'] is! String ||
      value['request_id'] != body['request_id'] ||
      !RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(value['request_id'] as String) ||
      value['request_digest'] != v3HashForRequest(body) ||
      value['blocked_revision'] is! String ||
      !RegExp(
        r'^(0|[1-9][0-9]{0,18})$',
      ).hasMatch(value['blocked_revision'] as String)) {
    return null;
  }
  final blocked = BigInt.parse(value['blocked_revision'] as String);
  final original = BigInt.tryParse('${body['account_control_revision']}');
  return original != null && original < blocked ? blocked : null;
}

/// Suppress work only for the original queue intent, before SQL LIMIT. This
/// filter affects scheduling, and cannot settle a row or authorize a send.
String v3OwnershipQueueFilter(String row) =>
    ''' AND NOT EXISTS (
  SELECT 1 FROM v3_client_state l JOIN v3_client_state h
    ON h.scope=l.scope AND h.key='$v3OwnershipUnconfirmed'||json_extract(l.value,'\$.event_id')
  WHERE l.scope=? AND l.key=?||$row.item_id
    AND json_extract(l.value,'\$.scope')=$row.scope
    AND json_extract(l.value,'\$.identity')=$row.identity
    AND json_extract(l.value,'\$.source_id')=$row.source_id
    AND json_extract(h.value,'\$.source_id')=$row.source_id)
  AND NOT EXISTS (
    SELECT 1 FROM v3_client_state h JOIN v3_client_state l
      ON l.scope=h.scope AND l.key=?||json_extract(h.value,'\$.journal_event_id')
    WHERE h.scope=? AND h.key>='$v3OwnershipUnconfirmed' AND h.key<'ownership_unconfirmed;'
      AND json_extract(l.value,'\$.queue_item_id')=$row.item_id
      AND json_extract(l.value,'\$.source_id')=$row.source_id
      AND json_extract(h.value,'\$.source_id')=$row.source_id
      AND json_extract(l.value,'\$.journal_revision')=json_extract(h.value,'\$.journal_revision')
      AND json_extract(l.value,'\$.raw_sha256')=json_extract(h.value,'\$.raw_sha256')
      AND json_extract(l.value,'\$.supplement_sha256')=json_extract(h.value,'\$.supplement_sha256'))''';

List<String> v3OwnershipQueueArgs(String stateScope, String queueScope) => [
  stateScope,
  'intent_item:${v3Hash(queueScope)}:',
  'capture_link:$queueScope:',
  stateScope,
];

/// A blocked/new control may have reached disk before the uploader handled
/// the HTTP result. Re-derive the hold from the immutable packet on every
/// normal entry. A legacy ownership renewal without evidence is held too.
Future<void> reconcileV3OwnershipPending(
  V3State state, {
  required String dataset,
  String? owner,
  Object? grant,
  required BigInt? controlRevision,
  required bool blocked,
}) async {
  for (final prefix in ['batch:', 'renewal:']) {
    await for (final row in v3Entries(state, prefix)) {
      final id = row.key.substring(prefix.length);
      final saved = row.value['body'];
      final renewal = prefix == 'renewal:';
      if (renewal && (!v3IsOwnershipRenewal(row.value) || saved is! Map)) {
        continue;
      }
      final body = renewal ? (saved as Map).cast<String, Object?>() : row.value;
      if (body['dataset_key'] != dataset ||
          (owner != null && body['account_id'] != owner) ||
          (grant != null && body['consent_grant_id'] != grant) ||
          await v3IsInactive(state, id) ||
          (renewal && await state.read('batch:$id') != null)) {
        continue;
      }
      final identity = v3WriteIdentity(id, body);
      if (identity == null) continue;
      final proven =
          renewal && v3OwnershipRenewalMinimum(id, body, row.value) != null;
      final hold = await state.read('$v3OwnershipUnconfirmed$id');
      final proof = proven ? row.value['write_refusal'] : null;
      final hasRefusal =
          proof != null && v3RefusalRevision(proof, body) != null;
      if (hasRefusal && hold?['awaiting_renewal'] == true) {
        await v3Atomic(state, (tx) async {
          if (v3Hash(await tx.read(row.key)) != v3Hash(row.value) ||
              v3Hash(await tx.read('$v3OwnershipUnconfirmed$id')) !=
                  v3Hash(hold) ||
              await tx.read('batch:$id') != null ||
              await v3IsInactive(tx, id)) {
            return;
          }
          var conflict = v3AckMatchesOriginal(await tx.read('ack:$id'), body);
          if (!conflict) {
            await for (final late in v3Entries(tx, 'late_ack:$id:')) {
              if (late.key == 'late_ack:$id:${v3Hash(late.value)}' &&
                  v3AckMatchesOriginal(late.value, body)) {
                conflict = true;
                break;
              }
            }
          }
          if (conflict) {
            await tx.write('ownership_conflict:$id', {
              ...identity,
              'write_refusal': proof,
            });
            await tx.write(
              '$v3OwnershipUnconfirmed$id',
              await v3OwnershipMarker(tx, id, identity),
            );
          }
        });
        continue;
      }
      if (hold != null || (!renewal && await state.read('ack:$id') != null)) {
        continue;
      }
      if (!renewal) {
        final acr = BigInt.tryParse('${body['account_control_revision']}');
        if (!blocked && (controlRevision == null || acr == controlRevision)) {
          continue;
        }
        final attempt = await state.read('$v3WriteAttempt$id');
        if (v3SameWrite(attempt, identity) && attempt?['phase'] == 'prepared') {
          continue;
        }
      }
      await v3Atomic(state, (tx) async {
        final current = await tx.read(row.key);
        if (current == null ||
            v3Hash(current) != v3Hash(row.value) ||
            await tx.read('$v3OwnershipUnconfirmed$id') != null ||
            (!renewal && await tx.read('ack:$id') != null) ||
            await tx.read('tracking:$id') != null ||
            await v3IsInactive(tx, id)) {
          return;
        }
        await tx.write(
          '$v3OwnershipUnconfirmed$id',
          await v3OwnershipMarker(tx, id, identity, awaitingRenewal: proven),
        );
      });
    }
  }
}
