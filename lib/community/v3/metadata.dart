import 'wire.dart';
import 'dart:convert';
import 'persistence.dart';
import 'client.dart' show V3Failure;

const v3MetadataMaxBytes = 16 * 1024;

Map<String, Object?> _scalars(Map source, Iterable<String> keys) => {
  for (final key in keys)
    if (source.containsKey(key) &&
        (source[key] == null ||
            source[key] is String ||
            source[key] is num ||
            source[key] is bool))
      key: source[key],
};

Map<String, Object?> compactV3Binding(Map source) =>
    _scalars(source, ['connection_id', 'consent_grant_id', 'writer_epoch']);

Map<String, Object?> compactV3Observation(Map source) => {
  ..._scalars(source, [
    'created_at_ms',
    'source_report_id',
    'raw_sha256',
    'supplement_sha256',
    'source_revision',
    'journal_revision',
    'journal_event_id',
    'campaign_generation',
    'head_namespace',
    'attempt_seq',
  ]),
  if (source['binding'] is Map)
    'binding': compactV3Binding(source['binding'] as Map),
};

Map<String, Object?> compactV3JournalEvidence(Map source) => _scalars(source, [
  'journal_revision',
  'journal_event_id',
  'raw_sha256',
  'supplement_sha256',
]);

Map<String, Object?> compactV3Content(Map source) => _scalars(source, [
  'source_report_key',
  'raw_sha256',
  'supplement_sha256',
  'content_revision',
]);

/// Full ACK evidence stays in ack:/qack:/late_ack:. Handoff metadata carries
/// only fields used for delivery and receipt correlation, never extension maps.
Map<String, Object?> compactV3Ack(Map source) => {
  ..._scalars(source, [
    'protocol',
    'request_id',
    'request_digest',
    'dataset_revision',
    'eligibility_revision',
  ]),
  'results': [
    for (final row in source['results'] as List)
      if (row is Map)
        {
          ..._scalars(row, [
            'event_id',
            'status',
            'durable',
            'attested',
            'receipt_id',
            'parse_status',
            'publication_status',
            'not_public_reason',
          ]),
          if (row['error'] is Map &&
              (row['error'] as Map)['code'] == 'ownership_excluded')
            'error': {'code': 'ownership_excluded'},
          if (row['content'] is Map)
            'content': compactV3Content(row['content'] as Map),
        },
  ],
};

bool v3SupersededAckCandidate(Map? ack) {
  final row = v3SingleAckRow(ack);
  return row != null && v3SupersededWithoutReceipt(row);
}

bool v3ServerSupersededTrackingCandidate(Map? tracking) {
  final ack = tracking?['ack'];
  return tracking?['disposition'] == 'serverSuperseded' ||
      ack is Map && v3SupersededAckCandidate(ack);
}

/// Revalidate the original response against its immutable tracking projection.
/// A compact ACK, mutable head or settlement alone cannot prove termination.
Future<Map<String, Object?>?> validatedV3ServerSuperseded(
  V3State state,
  String id, {
  Map<String, Object?>? tracking,
}) async {
  tracking ??= await state.read('tracking:$id');
  final compact = tracking?['ack'], event = tracking?['event'];
  final requestId = tracking?['request_id'],
      digest = tracking?['request_digest'];
  final binding = tracking?['binding'];
  if (tracking?['event_id'] != id ||
      tracking?['purpose'] != 'upload' ||
      tracking?['head_namespace'] != '' ||
      tracking?['account_id'] is! String ||
      tracking?['dataset_key'] is! String ||
      binding is! Map ||
      binding['connection_id'] is! String ||
      binding['consent_grant_id'] is! String ||
      binding['writer_epoch'] is! int ||
      requestId is! String ||
      digest is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
      event is! Map ||
      event['event_id'] != id ||
      event['source_report_id'] is! String ||
      event['raw'] is! Map ||
      compact is! Map ||
      !v3SupersededAckCandidate(compact)) {
    return null;
  }
  final ack = await state.read('ack:$id');
  if (ack == null ||
      !v3SupersededAckCandidate(ack) ||
      await state.read('batch:$id') != null ||
      await state.read('receipt:$id') != null ||
      await state.read('superseded:$id') != null ||
      await state.read('repair:$id') != null) {
    return null;
  }
  try {
    validateV3Ack(ack, {
      'request_id': requestId,
      'events': [event],
    }, digest);
    if (v3Hash(compactV3Ack(ack)) != v3Hash(compact)) return null;
    final quarantine = await state.read('quarantined:$id');
    if (quarantine != null) {
      final original = await state.read('qbatch:$id');
      final originalAck = await state.read('qack:$id');
      if (quarantine['reason'] != 'ack_batch_mismatch' ||
          quarantine['request_id'] != requestId ||
          quarantine['ack_request_id'] != requestId ||
          v3Hash(quarantine['observation']) !=
              v3Hash(tracking?['observation']) ||
          original == null ||
          original['request_id'] != requestId ||
          v3HashForRequest(original) != digest ||
          originalAck == null ||
          v3Hash(originalAck) != v3Hash(ack)) {
        return null;
      }
    }
    return tracking;
  } on FormatException {
    return null;
  }
}

/// Report receipts disclose only the ordinary policy/quality reason. The
/// account-wide ownership control is the separate, authenticated hold signal.
/// Compatibility sanitisation does not rewrite immutable ACK evidence.
String? publicV3ReceiptReason(String? reason) => switch (reason) {
  'ownership_review' ||
  'ownership_excluded' ||
  'operator_excluded' => 'policy_or_quality',
  _ => reason,
};

Map<String, Object?> compactV3Receipt(Map source) => {
  ..._scalars(source, [
    'event_id',
    'receipt_id',
    'state',
    'attested',
    'not_public_reason',
  ]),
  if (source['not_public_reason'] is String)
    'not_public_reason': publicV3ReceiptReason(
      source['not_public_reason'] as String,
    ),
  if (source['content'] is Map)
    'content': compactV3Content(source['content'] as Map),
};

Map<String, Object?> compactV3QuarantineMarker(Map source) => {
  ..._scalars(source, [
    'reason',
    'request_id',
    'ack_request_id',
    'source_report_id',
    'raw_sha256',
    'supplement_sha256',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'quarantined_at_ms',
    'evidence',
    'payload_ref',
    'stored_bytes',
    'stored_hash',
    'stored_row_id',
  ]),
  if (source['observation'] is Map)
    'observation': compactV3Observation(source['observation'] as Map),
};

void checkV3Metadata(Map<String, Object?> value) {
  if (utf8.encode(jsonEncode(value)).length > v3MetadataMaxBytes) {
    throw const V3StorageWait();
  }
}

Future<void> writeV3Metadata(
  V3State state,
  String key,
  Map<String, Object?> value,
) async {
  checkV3Metadata(value);
  try {
    await state.write(key, value);
  } on V3Failure {
    rethrow;
  } catch (_) {
    throw const V3StorageWait();
  }
}

String? ownershipReceiptText(Map row) => switch (row['not_public_reason']) {
  'ownership_review' ||
  'policy_or_quality' ||
  'not_completed' => '서버에 백업으로만 보관하고 지도에는 공개하지 않아요',
  'ownership_excluded' ||
  'operator_excluded' => '운영자 확인으로 공유에서 뺐어요',
  _ =>
    row['error'] is Map && (row['error'] as Map)['code'] == 'ownership_excluded'
        ? '운영자 확인으로 공유에서 뺐어요'
        : null,
};

/// Old note rows did not record provenance. They cannot establish an operator
/// exclusion. Only a note written with a definitive ACK may use that label.
String? ownershipSavedReceiptText(Map note) => ownershipReceiptText(
  note['source'] == 'ack'
      ? {
          'error': {'code': note['code']},
        }
      : {'not_public_reason': note['code']},
);

/// One validator for an ACK-less original request's discovered terminal
/// receipt. It is a historical server-receipt fact, not a new ACK/binding or
/// proof that the server still retains raw data today.
Map<String, Object?>? validatedRecoveredReceipt(
  Map<String, Object?> body,
  Map<String, Object?>? recovered,
  String id,
) {
  final events = body['events'], receipt = recovered?['receipt'];
  if (body['protocol'] != 3 ||
      body['contract'] != 'community-ingest-v3' ||
      body['purpose'] != 'upload' ||
      body['request_id'] is! String ||
      body['account_id'] is! String ||
      body['dataset_key'] is! String ||
      events is! List ||
      events.length != 1 ||
      events.single is! Map ||
      recovered == null ||
      receipt is! Map) {
    return null;
  }
  final event = events.single as Map,
      content = receipt['content'],
      raw = event['raw'];
  final saved = recovered['event'];
  if (event['event_id'] != id ||
      event['source_report_id'] is! String ||
      raw is! Map ||
      saved is! Map ||
      recovered['request_id'] != body['request_id'] ||
      recovered['request_digest'] != v3HashForRequest(body) ||
      recovered['account_id'] != body['account_id'] ||
      recovered['dataset_key'] != body['dataset_key'] ||
      v3Hash(recovered['binding']) != v3Hash(compactV3Binding(body)) ||
      saved['event_id'] != id ||
      saved['source_report_id'] != event['source_report_id'] ||
      saved['source_revision'] != event['source_revision'] ||
      saved['raw_sha256'] != raw['sha256'] ||
      saved['supplement_sha256'] != event['supplement_sha256'] ||
      receipt['_validated'] != true ||
      receipt['attested'] != true ||
      !['published', 'not_public'].contains(receipt['state']) ||
      receipt['event_id'] != id ||
      receipt['receipt_id'] is! String ||
      content is! Map ||
      content['source_report_key'] !=
          v3SourceKey(event['source_report_id'] as String) ||
      content['raw_sha256'] != raw['sha256'] ||
      content['supplement_sha256'] != event['supplement_sha256'] ||
      content['content_revision'] != event['source_revision']) {
    return null;
  }
  return receipt.cast<String, Object?>();
}
