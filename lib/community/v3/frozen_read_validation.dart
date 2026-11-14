import 'persistence.dart' show V3State;
import 'wire.dart';

/// A pure normal-resume classification, not a permission or recovery approval.
/// 'resend' with no ACK is coherent REMOTE UNKNOWN; inspection does not resend.
/// Existing inactive markers are returned before decoding as in normal resume.
final class V3ResumeInspection {
  const V3ResumeInspection._(this.kind, [this.reason]);
  final String kind;
  final String? reason;
}

Map<String, Object?>? v3SingleFrozenEvent(Map<String, Object?> body) {
  final rows = body['events'];
  if (rows is! List || rows.length != 1 || rows.single is! Map) return null;
  return (rows.single as Map).cast<String, Object?>();
}

Future<V3ResumeInspection> inspectV3ResumeReadOnly({
  required V3State state,
  required String id,
  required Map<String, Object?> body,
  required Map<String, Object?>? ack,
  required String expectedDataset,
  required Map<String, Object?>? binding,
  required String? expectedOwner,
}) async {
  if (await state.read('quarantined:$id') != null) {
    return const V3ResumeInspection._('skip');
  }
  if (await state.read('superseded:$id') != null) {
    return const V3ResumeInspection._('skip_superseded');
  }
  return inspectV3FrozenBodyReadOnly(
    id: id,
    body: body,
    ack: ack,
    expectedDataset: expectedDataset,
    binding: binding,
    expectedOwner: expectedOwner,
  );
}

/// Original body/ACK classifier, independent of active/inactive markers.
/// Normal resume checks markers FIRST, then calls this same pure function.
/// Readonly recovery can validate retained historical bodies without reviving
/// their product, posting them, or treating inactive state as native approval.
V3ResumeInspection inspectV3FrozenBodyReadOnly({
  required String id,
  required Map<String, Object?> body,
  required Map<String, Object?>? ack,
  required String expectedDataset,
  required Map<String, Object?>? binding,
  required String? expectedOwner,
}) {
  if (body['_v3_decode_error'] is String) {
    return V3ResumeInspection._(
      'quarantine',
      body['_v3_decode_error'] as String,
    );
  }
  if (body['storage_version'] != null && body['storage_version'] != 3) {
    return const V3ResumeInspection._('quarantine', 'unsupported_version');
  }
  final e = v3SingleFrozenEvent(body);
  if (e == null ||
      e['event_id'] is! String ||
      (e['event_id'] as String).isEmpty) {
    return const V3ResumeInspection._('quarantine', 'decode_failure_shape');
  }
  if (e['event_id'] != id) {
    return const V3ResumeInspection._('quarantine', 'key_mismatch');
  }
  if (body['dataset_key'] is! String ||
      body['account_id'] is! String ||
      (body['account_id'] as String).isEmpty) {
    return const V3ResumeInspection._('quarantine', 'scope_shape');
  }
  if (body['dataset_key'] != expectedDataset ||
      (expectedOwner != null && body['account_id'] != expectedOwner)) {
    return const V3ResumeInspection._('quarantine', 'scope_mismatch');
  }
  if (e['source_report_id'] is! String ||
      e['raw'] is! Map ||
      (e['raw'] as Map)['sha256'] is! String ||
      e['supplement_sha256'] is! String ||
      e['source_revision'] is! int) {
    return const V3ResumeInspection._('quarantine', 'decode_failure_shape');
  }
  for (final key in ['connection_id', 'consent_grant_id']) {
    if (body[key] != null &&
        (body[key] is! String || (body[key] as String).isEmpty)) {
      return const V3ResumeInspection._('quarantine', 'scope_shape');
    }
  }
  if (body['writer_epoch'] != null &&
      (body['writer_epoch'] is! int || (body['writer_epoch'] as int) < 1)) {
    return const V3ResumeInspection._('quarantine', 'scope_shape');
  }
  if ([
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
  ].any((k) => body[k] == null)) {
    return const V3ResumeInspection._('wait', 'binding_unresolved');
  }
  if (body['protocol'] != 3 ||
      body['protocol'] is! int ||
      body['contract'] != 'community-ingest-v3' ||
      [
        'session_id',
        'key_id',
        'policy_version',
        'signature',
      ].any((k) => body[k] is! String || (body[k] as String).isEmpty) ||
      body['consent_epoch'] is! int ||
      (body['consent_epoch'] as int) < 1 ||
      (e['source_revision'] as int) < 1 ||
      (e['source_report_id'] as String).isEmpty ||
      !RegExp(
        r'^[0-9a-f]{64}$',
      ).hasMatch((e['raw'] as Map)['sha256'] as String) ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(e['supplement_sha256'] as String)) {
    return const V3ResumeInspection._('quarantine', 'decode_failure_shape');
  }
  if (body['purpose'] is! String ||
      !['upload', 'campaign'].contains(body['purpose']) ||
      body['request_id'] is! String ||
      (body['request_id'] as String).isEmpty ||
      body['run_id'] is! String ||
      (body['run_id'] as String).isEmpty ||
      body['sequence'] is! int ||
      (body['sequence'] as int) < 1 ||
      (body['purpose'] == 'campaign' &&
          (body['campaign_generation'] is! int ||
              (body['campaign_generation'] as int) < 1 ||
              body['manifest_version'] is! String ||
              (body['manifest_version'] as String).isEmpty))) {
    return const V3ResumeInspection._('quarantine', 'decode_failure_shape');
  }
  if (binding != null) {
    if (binding.values.any((v) => v == null) ||
        binding.keys.any((k) => body[k] == null)) {
      return const V3ResumeInspection._('wait', 'binding_unresolved');
    }
    if (binding.keys.any((k) => body[k] != binding[k])) {
      return const V3ResumeInspection._('supersede');
    }
  }
  if (ack != null) {
    try {
      validateV3Ack(ack, body, v3HashForRequest(body));
    } on FormatException catch (error) {
      return error.message == 'ack_unknown'
          ? const V3ResumeInspection._('wait', 'protocol')
          : const V3ResumeInspection._('quarantine', 'ack_batch_mismatch');
    }
    return const V3ResumeInspection._('finalize');
  }
  return const V3ResumeInspection._('resend');
}

/// The original normal receipt/event correlation check, without publication,
/// repair, cursor movement, ACK manufacture or HTTP. 'unknown' is preserved;
/// it is not a positive 'not received' result or an empty inventory.
void validateV3ReceiptEvidence(
  Object? value, {
  required String eventId,
  required Map<String, Object?> event,
  required String? receiptId,
}) {
  if (value is! Map ||
      value['event_id'] != eventId ||
      value['attested'] is! bool) {
    throw const FormatException('receipt_invalid');
  }
  if (value['state'] != 'unknown' && value['receipt_id'] != receiptId) {
    throw const FormatException('receipt_conflict');
  }
  final content = value['content'];
  if (value['state'] != 'unknown' &&
      (content is! Map ||
          content['source_report_key'] !=
              v3SourceKey(event['source_report_id'] as String) ||
          content['raw_sha256'] != (event['raw'] as Map)['sha256'] ||
          content['supplement_sha256'] != event['supplement_sha256'])) {
    throw const FormatException('receipt_content_mismatch');
  }
}
