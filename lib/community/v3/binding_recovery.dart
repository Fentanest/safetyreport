import 'dart:convert';
import '../community_store.dart' show newUuidV4;
import 'client.dart';
import 'metadata.dart';
import 'persistence.dart';
import 'wire.dart';

/// Original receipt/content check, without discovery, replay, publication or
/// promotion. Unknown is null, never a proof of non-receipt.
Map<String, Object?>? validateBindingRecoveryReceipt(
  Map<String, Object?> row, {
  required String id,
  required Map<String, Object?> event,
}) {
  if (row['event_id'] != id || row['attested'] is! bool) {
    throw const FormatException('receipt_invalid');
  }
  if (row['state'] == 'unknown') {
    if (row['receipt_id'] != null ||
        row['content'] != null ||
        row['attested'] != false) {
      throw const FormatException('receipt_invalid');
    }
    return null;
  }
  final content = row['content'];
  if (row['receipt_id'] is! String ||
      !RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(row['receipt_id'] as String) ||
      content is! Map ||
      content['source_report_key'] !=
          v3SourceKey(event['source_report_id'] as String) ||
      content['raw_sha256'] != (event['raw'] as Map)['sha256'] ||
      content['supplement_sha256'] != event['supplement_sha256'] ||
      content['content_revision'] != event['source_revision']) {
    throw const FormatException('receipt_content_mismatch');
  }
  return row;
}

/// Only a read of the original receipt; this helper has no upload route.
Future<Map<String, Object?>?> discoverV3OriginalReceipt(
  V3Api api,
  String id,
  String dataset,
  Map<String, Object?> event,
  Future<void> Function() fence,
) async {
  await fence();
  final response = await api.post('community-ingest-v3/receipts', {
    'protocol': 3,
    'request_id': newUuidV4(),
    'dataset_key': dataset,
    'event_ids': [id],
  });
  await fence();
  final rows = response['results'];
  if (response['protocol'] is! int ||
      response['protocol'] != 3 ||
      rows is! List ||
      rows.length != 1 ||
      rows.single is! Map) {
    throw const FormatException('receipt_invalid');
  }
  return validateBindingRecoveryReceipt(
    (rows.single as Map).cast<String, Object?>(),
    id: id,
    event: event,
  );
}

Map<String, Object?> v3OriginalReceiptEvidence(
  String id,
  Map<String, Object?> body,
  Map<String, Object?> event,
  Map receipt,
  DateTime nextPoll,
) => {
  'event_id': id,
  'request_id': body['request_id'],
  'request_digest': v3HashForRequest(body),
  'dataset_key': body['dataset_key'],
  'account_id': body['account_id'],
  'binding': compactV3Binding(body),
  'event': {
    'event_id': id,
    'source_report_id': event['source_report_id'],
    'source_revision': event['source_revision'],
    'raw_sha256': (event['raw'] as Map)['sha256'],
    'supplement_sha256': event['supplement_sha256'],
  },
  'receipt': {
    ...compactV3Receipt(receipt),
    '_validated': true,
    '_ack_bound': false,
  },
  'next_poll_ms': nextPoll.millisecondsSinceEpoch,
};

enum V3BindingDisposition {
  complete,
  received,
  serverSuperseded,
  notReceived,
  unresolved,
}

class V3BindingRecoveryResult {
  const V3BindingRecoveryResult(this.disposition, this.reason);
  final V3BindingDisposition disposition;
  final String reason;
}

/// Same-grant recovery only. Immutable origin is loaded from the real durable
/// batch, never supplied by a caller as an invented old request. Does not mint
/// an ACK, replace a binding, sign anything or bypass the ordinary egress.
class V3BindingRecovery {
  V3BindingRecovery({
    required this.state,
    required this.api,
    required this.current,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final V3State state;
  final V3Api api;
  final Future<bool> Function() current;
  final DateTime Function() now;

  Future<void> _fence() async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  Future<V3BindingRecoveryResult> resolve(
    String id, {
    required String dataset,
    required String? owner,
    required Map<String, Object?> binding,
  }) async {
    await _fence();
    final body = await state.read('batch:$id');
    if (body == null || await v3IsInactive(state, id)) {
      return const V3BindingRecoveryResult(
        V3BindingDisposition.unresolved,
        'origin_unavailable',
      );
    }
    final events = body['events'];
    if (body['purpose'] != 'upload' ||
        body['dataset_key'] != dataset ||
        (owner != null && body['account_id'] != owner) ||
        body['consent_grant_id'] != binding['consent_grant_id'] ||
        events is! List ||
        events.length != 1 ||
        events.single is! Map ||
        (events.single as Map)['event_id'] != id) {
      return const V3BindingRecoveryResult(
        V3BindingDisposition.unresolved,
        'origin_scope_mismatch',
      );
    }
    final event = (events.single as Map).cast<String, Object?>();
    final digest = v3HashForRequest(body);
    const superseded = V3BindingRecoveryResult(
      V3BindingDisposition.serverSuperseded,
      'original_ack_superseded',
    );
    final originalAck = await state.read('ack:$id');
    if (originalAck != null && v3SupersededAckCandidate(originalAck)) {
      validateV3Ack(originalAck, body, digest);
      return superseded;
    }
    bool sameBody(Map<String, Object?>? other) =>
        other != null && jsonEncode(other) == jsonEncode(body);
    Future<void> publish(Map<String, Object?> value) async {
      await _fence();
      await v3Atomic(state, (tx) async {
        if (!sameBody(await tx.read('batch:$id')) ||
            await v3IsInactive(tx, id)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        await writeV3Metadata(tx, 'binding_recovery:$id', value);
      });
    }

    Map<String, Object?>? checkedReceipt(Map<String, Object?> row) =>
        validateBindingRecoveryReceipt(row, id: id, event: event);

    Future<Map<String, Object?>?> discover() async {
      final row = await discoverV3OriginalReceipt(
        api,
        id,
        dataset,
        event,
        _fence,
      );
      if (row == null) {
        return null;
      }
      await publish(
        v3OriginalReceiptEvidence(
          id,
          body,
          event,
          row,
          now().add(const Duration(minutes: 15)),
        ),
      );
      return row;
    }

    V3BindingRecoveryResult classify(Map receipt) =>
        receipt['attested'] == true &&
            ['published', 'not_public'].contains(receipt['state'])
        ? const V3BindingRecoveryResult(
            V3BindingDisposition.complete,
            'original_receipt',
          )
        : const V3BindingRecoveryResult(
            V3BindingDisposition.received,
            'original_receipt_pending',
          );
    final prior = await state.read('binding_recovery:$id');
    if (prior?['request_digest'] == digest && prior?['receipt'] is Map) {
      final receipt = checkedReceipt(
        (prior!['receipt'] as Map).cast<String, Object?>(),
      );
      if (receipt == null) throw const FormatException('receipt_invalid');
      if (receipt['_validated'] == true &&
          receipt['attested'] == true &&
          ['published', 'not_public'].contains(receipt['state'])) {
        return classify(receipt);
      }
      if ((prior['next_poll_ms'] as int? ?? 0) > now().millisecondsSinceEpoch) {
        return classify(receipt);
      }
    }
    final found = await discover();
    if (found != null) return classify(found);
    // The original body/digest/signature go through the SAME normal transport,
    // identity/ownership gate and budget. Local refusal is never a disposition.
    V3ServerFailure? rejection;
    for (var lookup = 0; lookup < 2; lookup++) {
      await _fence();
      try {
        final ack = await api.post(
          'community-ingest-v3',
          body,
          compressed: true,
        );
        validateV3Ack(ack, body, digest);
        await _fence();
        await v3Atomic(state, (tx) async {
          if (!sameBody(await tx.read('batch:$id')) ||
              await v3IsInactive(tx, id)) {
            throw const V3Failure('context_mismatch', retryable: false);
          }
          // Real ACK for the original body. No current-binding ACK is created.
          if (v3SupersededAckCandidate(ack)) {
            final prior = await tx.read('ack:$id');
            if (prior != null && v3Hash(prior) != v3Hash(ack) ||
                await tx.read('receipt:$id') != null) {
              throw const V3StorageWait();
            }
          }
          await tx.write('ack:$id', ack);
        });
        if (v3SupersededAckCandidate(ack)) return superseded;
        final receipt = await discover();
        return receipt == null
            ? const V3BindingRecoveryResult(
                V3BindingDisposition.unresolved,
                'receipt_unknown',
              )
            : classify(receipt);
      } on V3Failure catch (error) {
        if (error is! V3ServerFailure ||
            error.route != 'community-ingest-v3' ||
            error.requestId != body['request_id'] ||
            error.requestDigest != digest ||
            error.serverTrace == null ||
            error.httpStatus != 409 ||
            error.retryable ||
            error.mode != null ||
            !{
              'session_binding_mismatch',
              'writer_superseded',
            }.contains(error.code) ||
            (body['connection_id'] == binding['connection_id'] &&
                body['writer_epoch'] == binding['writer_epoch'])) {
          return V3BindingRecoveryResult(
            V3BindingDisposition.unresolved,
            error.code,
          );
        }
        rejection = error;
      }
      // request_context looks up an ACK BEFORE scope's advisory lock. A
      // concurrent original commit may have won that lock after the first read:
      // re-read its receipt and replay once more before publishing non-receipt.
      final raced = await discover();
      if (raced != null) return classify(raced);
    }
    // Both 409s occur only AFTER an existing original upload session passed
    // expiry (server TTL 1h); request evidence is retained 30d. Expired/missing
    // sessions/keys, unknown alone and generic/local 403 never reach this path.
    await publish({
      'event_id': id,
      'request_id': body['request_id'],
      'request_digest': digest,
      'binding': compactV3Binding(body),
      'disposition': 'not_received',
      'server_code': rejection!.code,
      'server_trace': rejection.serverTrace,
      'at_ms': now().millisecondsSinceEpoch,
    });
    return const V3BindingRecoveryResult(
      V3BindingDisposition.notReceived,
      'binding_rejected',
    );
  }
}
