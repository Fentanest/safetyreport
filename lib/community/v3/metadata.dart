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

Map<String, Object?> compactV3Receipt(Map source) => {
  ..._scalars(source, [
    'event_id',
    'receipt_id',
    'state',
    'attested',
    'not_public_reason',
  ]),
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
  'ownership_review' => '공유 업로드가 보류되었습니다. 운영자에게 문의해 주세요.',
  'ownership_excluded' => '운영자 확인으로 공유 제외',
  _ =>
    row['error'] is Map && (row['error'] as Map)['code'] == 'ownership_excluded'
        ? '운영자 확인으로 공유 제외'
        : null,
};
