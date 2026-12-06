import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../attestation/session_contract.dart';
import '../community_store.dart' show newUuidV4;
import 'canonical.dart';

String v3HashForRequest(Map<String, Object?> body) => sha256
    .convert(signingBytes('POST', '/community-ingest-v3', body))
    .toString();
String v3Hash(Object? value) =>
    sha256.convert(utf8.encode(canonicalV3(value))).toString();
String v3SourceKey(String id) =>
    sha256.convert(utf8.encode('safetyreport|$id')).toString();

/// Strict ASN.1 DER positive INTEGERs -> fixed-width P-256 IEEE-P1363.
Uint8List p1363FromDer(List<int> der) {
  var at = 0;
  int take() {
    if (at >= der.length) throw const FormatException('signature_der_invalid');
    return der[at++];
  }

  if (take() != 0x30 || take() != der.length - 2) {
    throw const FormatException('signature_der_invalid');
  }
  final out = <int>[];
  for (var n = 0; n < 2; n++) {
    if (take() != 2) throw const FormatException('signature_der_invalid');
    final length = take();
    if (length < 1 || length > 33 || at + length > der.length) {
      throw const FormatException('signature_der_invalid');
    }
    var value = der.sublist(at, at + length);
    at += length;
    if (value.first >= 128 ||
        (length > 1 && value.first == 0 && value[1] < 128)) {
      throw const FormatException('signature_der_invalid');
    }
    if (value.first == 0 && value.length > 1) value = value.sublist(1);
    if (value.length > 32 || value.every((v) => v == 0)) {
      throw const FormatException('signature_der_invalid');
    }
    out.addAll([...List.filled(32 - value.length, 0), ...value]);
  }
  if (at != der.length) throw const FormatException('signature_der_invalid');
  return Uint8List.fromList(out);
}

final class InvalidV3UploadTrigger extends FormatException {
  const InvalidV3UploadTrigger() : super(code);
  static const code = 'upload_trigger_invalid';
}

/// Internal wake reasons that older apps could sign, but the server has never
/// accepted as an envelope trigger.
String? v3InternalWakeTrigger(Object? reason) {
  // Supplement recapture is the same internal recovery wake as a fine
  // estimate resend; both use the server contract's `recovery` trigger.
  if (reason == 'fine_estimate_resend' || reason == 'supplement_recapture') {
    return 'recovery';
  }
  if (reason is String &&
      reason.startsWith('rebuild:') &&
      reason.length > 'rebuild:'.length) {
    return 'rebuild';
  }
  return null;
}

/// Server contract triggers for community-ingest-v3 envelopes.
/// Single definition of every trigger the server accepts; wake reasons must
/// map into this set through [v3WireUploadTrigger] before anything is sent.
const v3UploadTriggers = {
  'realtime',
  'manual',
  'midnight',
  'recovery',
  'rebuild',
  'reshare',
  'raw_backfill',
};

/// Every wake reason the app may pass (including through a variable) that
/// maps to a server contract trigger: a wire trigger itself, or an internal
/// wake reason ([v3InternalWakeTrigger]) such as a `rebuild:` run id.
bool v3IsKnownWakeReason(String reason) =>
    v3InternalWakeTrigger(reason) != null ||
    v3UploadTriggers.contains(reason);

String v3WireUploadTrigger(String reason) =>
    v3InternalWakeTrigger(reason) ??
    (v3UploadTriggers.contains(reason)
        ? reason
        : throw const InvalidV3UploadTrigger());

void requireV3WireUploadTrigger(Object? trigger) {
  if (!v3UploadTriggers.contains(trigger)) throw const InvalidV3UploadTrigger();
}

/// Campaign envelopes include the generation and manifest. Normal uploads use
/// purpose=upload and leave both fields null.
Map<String, Object?> v3Envelope({
  required IssuedUploadSession session,
  required List<Map<String, Object?>> events,
  required int sequence,
  required String runId,
  required String version,
  required String trigger,
  String purpose = 'upload',
  Object? campaignGeneration,
  String? manifestVersion,
  // D90: own account_upload.revision (decimal string), signed with the body.
  String accountControlRevision = '0',
}) => {
  'protocol': 3,
  'contract': 'community-ingest-v3',
  'request_id': newUuidV4(),
  'purpose': purpose,
  ...session.signingScope,
  'campaign_generation': campaignGeneration,
  'manifest_version': manifestVersion,
  'sequence': sequence,
  'account_control_revision': accountControlRevision,
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
  'client_version': version,
  'parser_version': 'mobile-v3-1',
  'trigger': v3WireUploadTrigger(trigger),
  'run_id': runId,
  'events': [
    for (final e in events)
      {...e, 'writer_epoch': session.scope.fields['writer_epoch']},
  ],
};

class SignedV3Batch {
  SignedV3Batch(this.body, this.digest, this.gzipBytes);
  final Map<String, Object?> body;
  final String digest;
  final List<int> gzipBytes;
}

/// Pure original pre-sign validation. No signer/key/sequence, request rewrite
/// or storage is touched. Reused by normal signing and readonly recovery.
void validateV3RawEvents(Map<String, Object?> body) {
  final events = body['events'] as List;
  if (events.isEmpty || events.length > 20) {
    throw const FormatException('event_limit');
  }
  for (final e in events) {
    final raw = (e as Map)['raw'] as Map;
    final bytes = utf8.encode(raw['body'] as String);
    if (bytes.length > 1048576) throw const FormatException('raw_too_large');
    if (bytes.length != raw['size'] ||
        sha256.convert(bytes).toString() != raw['sha256']) {
      throw const FormatException('raw_hash_mismatch');
    }
  }
}

Future<SignedV3Batch> signV3Batch(
  Map<String, Object?> body,
  Future<Uint8List> Function(Uint8List) sign,
) async {
  validateV3RawEvents(body);
  final signed = signingBytes('POST', '/community-ingest-v3', body);
  final signature = p1363FromDer(await sign(Uint8List.fromList(signed)));
  final result = {
    ...body,
    'signature': base64UrlEncode(signature).replaceAll('=', ''),
  };
  final plain = utf8.encode(canonicalV3(result));
  if (plain.length > 3 * 1024 * 1024) {
    throw const FormatException('envelope_too_large');
  }
  final compressed = gzip.encode(plain);
  if (compressed.length > 2 * 1024 * 1024) {
    throw const FormatException('envelope_too_large');
  }
  return SignedV3Batch(result, sha256.convert(signed).toString(), compressed);
}

/// Receipt lookup cannot recover a receipt for this result family. This shape
/// alone does not establish a valid ACK or authorize queue settlement.
bool v3SupersededWithoutReceipt(Map row) =>
    row['status'] == 'superseded' && row['receipt_id'] == null;

Map? v3SingleAckRow(Map? ack) {
  final rows = ack?['results'];
  if (rows is! List || rows.length != 1 || rows.single is! Map) return null;
  return rows.single as Map;
}

/// Bind every row to both event identity and exact content before durable ACK.
void validateV3Ack(
  Map<String, Object?> response,
  Map<String, Object?> request,
  String digest,
) {
  if (response['protocol'] != 3 ||
      response['request_id'] != request['request_id'] ||
      response['request_digest'] != digest ||
      response['results'] is! List) {
    throw const FormatException('ack_conflict');
  }
  if (response['dataset_revision'] is! String ||
      response['eligibility_revision'] is! String ||
      !response.containsKey('challenge')) {
    throw const FormatException('ack_conflict');
  }
  final original = request['events'] as List;
  final events = {for (final e in original) (e as Map)['event_id']: e};
  final rows = response['results'] as List;
  if (rows.length != events.length || events.length != original.length) {
    throw const FormatException('ack_conflict');
  }
  final seen = <Object?>{};
  for (final value in rows) {
    if (value is! Map ||
        !events.containsKey(value['event_id']) ||
        !seen.add(value['event_id']) ||
        value['durable'] is! bool ||
        value['attested'] is! bool) {
      throw const FormatException('ack_conflict');
    }
    if (value['parse_status'] is! String ||
        value['publication_status'] is! String ||
        !value.containsKey('not_public_reason') ||
        (value['not_public_reason'] != null &&
            value['not_public_reason'] is! String)) {
      throw const FormatException('ack_conflict');
    }
    final status = value['status'];
    final known = [
      'stored',
      'attestation_promoted',
      'duplicate',
      'stale_ignored',
      'superseded',
      'quarantined',
      'rejected',
    ].contains(status);
    final exclusion =
        value['error'] is Map &&
        (value['error'] as Map)['code'] == 'ownership_excluded';
    if (exclusion &&
        (status != 'rejected' ||
            value['durable'] != false ||
            value['receipt_id'] != null)) {
      throw const FormatException('ack_conflict');
    }
    if (status != 'rejected' && (known || value['content'] != null)) {
      final e = events[value['event_id']] as Map, c = value['content'];
      final noReceipt = v3SupersededWithoutReceipt(value);
      if (value['durable'] != true ||
          (!noReceipt && value['receipt_id'] is! String) ||
          c is! Map ||
          c['source_report_key'] !=
              v3SourceKey(e['source_report_id'] as String) ||
          c['raw_sha256'] != (e['raw'] as Map)['sha256'] ||
          c['supplement_sha256'] != e['supplement_sha256'] ||
          c['content_revision'] is! int) {
        throw const FormatException('ack_conflict');
      }
      if (noReceipt &&
          (response['protocol'] is! int ||
              response.containsKey('error') ||
              value.containsKey('error') ||
              !value.containsKey('receipt_id') ||
              value['attested'] != false ||
              value['parse_status'] != 'not_applicable' ||
              value['publication_status'] != 'pending' ||
              value['not_public_reason'] != null ||
              e['source_revision'] is! int ||
              c['content_revision'] != e['source_revision'])) {
        throw const FormatException('ack_conflict');
      }
    }
    if (!known) throw const FormatException('ack_unknown');
  }
}
