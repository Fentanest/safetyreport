import 'dart:typed_data';
import '../attestation/session_contract.dart';
import '../community_store.dart' show newUuidV4;
import 'client.dart';
import 'persistence.dart';
import 'wire.dart';

/// Durable v3 event/body/ACK/receipt lane; legacy outbox records are untouched.
/// A caller must hold the upload lease and recheck its owner/dataset/connection.
class V3Upload {
  V3Upload({
    required this.api,
    required this.state,
    required this.session,
    required this.sequence,
    required this.sign,
    required this.current,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final V3Api api;
  final V3State state;
  final Future<IssuedUploadSession> Function() session;
  final Future<int> Function(String sessionId) sequence;
  final Future<Uint8List> Function(Uint8List) sign;
  final Future<bool> Function() current;
  final DateTime Function() now;
  Future<void> fence() async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  Future<Map<String, Object?>> event(
    Map<String, Object?> rawEvent, {
    Map<String, Object?>? binding,
  }) async {
    final content = v3Hash({
      'source_report_id': rawEvent['source_report_id'],
      'raw_sha256': (rawEvent['raw'] as Map)['sha256'],
      'supplement_sha256': rawEvent['supplement_sha256'],
    });
    final headKey = 'head:${rawEvent['source_report_id']}';
    final head = await state.read(headKey);
    final bindingHash = binding == null ? null : v3Hash(binding);
    // Only the current observation can be reused: A -> B -> A is revision 3.
    // Ownership is immutable too; a rebind gets a new event, never a rewritten one.
    if (head?['content'] == content &&
        head?['binding'] == bindingHash &&
        head?['event'] is Map) {
      return (head!['event'] as Map).cast<String, Object?>();
    }
    final revision = (head?['revision'] as int? ?? 0) + 1;
    final row = {
      ...rawEvent,
      'event_id': newUuidV4(),
      'source_revision': revision,
    };
    await state.write(headKey, {
      'revision': revision,
      'content': content,
      'binding': bindingHash,
      'event': row,
    });
    return row;
  }

  Future<Map<String, int>> run({
    required List<Map<String, Object?>> inputs,
    required String version,
    required String trigger,
    required String datasetKey,
    Map<String, Object?>? binding,
  }) async {
    try {
      return await _run(
        inputs: inputs,
        version: version,
        trigger: trigger,
        datasetKey: datasetKey,
        binding: binding,
      );
    } on V3Failure catch (error) {
      if (error.retryable && error.code != 'cooldown') {
        await state.write('retry', {
          'after_ms': now().add(error.retryAfter).millisecondsSinceEpoch,
        });
      }
      rethrow;
    }
  }

  Future<Map<String, int>> _run({
    required List<Map<String, Object?>> inputs,
    required String version,
    required String trigger,
    required String datasetKey,
    Map<String, Object?>? binding,
  }) async {
    await fence();
    final result = {
      'sent': 0,
      'acked': 0,
      'waiting': 0,
      'published': 0,
      'not_public': 0,
      'blocked': 0,
    };
    final clock = await state.read('retry');
    if ((clock?['after_ms'] as int? ?? 0) > now().millisecondsSinceEpoch) {
      throw const V3Failure('cooldown', retryable: true);
    }
    final run = await state.read('run') ?? {'id': newUuidV4()};
    await state.write('run', run);
    IssuedUploadSession? issued;
    final events = <String, Map<String, Object?>>{};
    // Resume uncertain outcomes before observing new content. Superseded scopes
    // retain their exact signed bytes for audit but are never sent under a new binding.
    for (final entry in (await state.entries('batch:')).entries) {
      final body = entry.value;
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      if (binding != null && binding.keys.any((k) => body[k] != binding[k])) {
        await state.write('superseded:$id', body);
        await state.remove(entry.key);
      } else {
        events[id] = e.cast<String, Object?>();
      }
    }
    for (final input in inputs.take(20)) {
      await fence();
      final e = await event(input, binding: binding);
      events[e['event_id'] as String] = e;
    }
    for (final e in events.values) {
      await fence();
      final id = e['event_id'] as String;
      var ack = await state.read('ack:$id');
      if (ack == null) {
        var body = await state.read('batch:$id');
        try {
          if (body == null) {
            issued ??= await session();
            if (binding != null &&
                binding.keys.any(
                  (k) => issued!.scope.fields[k] != binding[k],
                )) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            body = v3Envelope(
              session: issued,
              events: [e],
              sequence: await sequence(issued.sessionId),
              runId: run['id'] as String,
              version: version,
              trigger: trigger,
            );
            final signed = await signV3Batch(body, sign);
            body = signed.body;
            await fence();
            await state.write('batch:$id', body);
          }
          final digest = v3HashForRequest(body);
          await fence();
          ack = await api.post('community-ingest-v3', body, compressed: true);
          validateV3Ack(ack, body, digest);
          await fence();
          await state.write('ack:$id', {
            ...ack,
            if (binding != null) '_binding': v3Hash(binding),
          });
          await state.remove('batch:$id');
          result['sent'] = result['sent']! + 1;
        } on FormatException catch (error) {
          if (['raw_too_large', 'envelope_too_large'].contains(error.message)) {
            await state.write('blocked:$id', {'code': error.message});
            result['blocked'] = result['blocked']! + 1;
            continue;
          }
          rethrow;
        } on V3Failure catch (error) {
          if ([
                'upload_session_expired',
                'session_expired',
                'session_invalid',
                'attestation_required',
              ].contains(error.code) ||
              error.mode == AttestationRetryMode.reattest) {
            // Only a definitive expired/rejected session allows replacing the envelope.
            await state.remove('batch:$id');
          }
          rethrow;
        }
      }
      final ackRow = (ack['results'] as List).single as Map;
      if (ackRow['status'] == 'rejected') {
        result['blocked'] = result['blocked']! + 1;
        continue;
      }
      result['acked'] = result['acked']! + 1;
      final bucket = await _pollReceipt(
        datasetKey: datasetKey,
        id: id,
        event: e,
        receiptId: ackRow['receipt_id'] as String,
      );
      result[bucket] = result[bucket]! + 1;
    }
    // Waiting receipts whose poll time is due are re-polled here (bounded),
    // so an unchanged source does not stall them while the queue stays quiet.
    await _pollDueReceipts(result, datasetKey);
    return result;
  }

  /// Post one receipts query and store the row. Returns the result bucket.
  Future<String> _pollReceipt({
    required String datasetKey,
    required String id,
    required Map<String, Object?> event,
    required String receiptId,
  }) async {
    final e = event;
    final response = await api.post('community-ingest-v3/receipts', {
      'protocol': 3,
      'request_id': newUuidV4(),
      'dataset_key': datasetKey,
      'event_ids': [id],
    });
    if (response['protocol'] != 3 ||
        response['results'] is! List ||
        (response['results'] as List).length != 1) {
      throw const FormatException('receipt_invalid');
    }
    final row = (response['results'] as List).single;
    if (row is! Map || row['event_id'] != id || row['attested'] is! bool) {
      throw const FormatException('receipt_invalid');
    }
    if (row['state'] != 'unknown' && row['receipt_id'] != receiptId) {
      throw const FormatException('receipt_conflict');
    }
    final content = row['content'];
    final status = row['state'];
    if (status != 'unknown' &&
        (content is! Map ||
            content['source_report_key'] !=
                v3SourceKey(e['source_report_id'] as String) ||
            content['raw_sha256'] != (e['raw'] as Map)['sha256'] ||
            content['supplement_sha256'] != e['supplement_sha256'])) {
      throw const FormatException('receipt_content_mismatch');
    }
    await fence();
    await state.write('receipt:$id', {
      ...row.cast<String, Object?>(),
      '_source_report_id': e['source_report_id'],
      '_next_poll_ms': now().add(const Duration(minutes: 15)).millisecondsSinceEpoch,
    });
    if (status == 'published' && row['attested'] == true) {
      return 'published';
    } else if (status == 'not_public' && row['attested'] == true) {
      return 'not_public';
    } else {
      return 'waiting';
    }
  }

  Future<void> _pollDueReceipts(
    Map<String, int> result,
    String datasetKey,
  ) async {
    final nowMs = now().millisecondsSinceEpoch;
    var done = 0;
    for (final entry in (await state.entries('receipt:')).entries) {
      if (done >= 20) break;
      final id = entry.key.substring('receipt:'.length);
      final row = entry.value;
      if (row['state'] == 'published') continue;
      if ((row['_next_poll_ms'] as int? ?? 0) > nowMs) continue;
      final sourceId = row['_source_report_id'] as String?;
      if (sourceId == null) continue;
      final head = await state.read('head:$sourceId');
      final event = (head?['event'] as Map?)?.cast<String, Object?>();
      if (event == null || event['event_id'] != id) continue;
      await fence();
      final ack = await state.read('ack:$id');
      final ackRow = ack == null
          ? null
          : ((ack['results'] as List).single as Map);
      if (ackRow == null || ackRow['status'] == 'rejected') continue;
      final bucket = await _pollReceipt(
        datasetKey: datasetKey,
        id: id,
        event: event,
        receiptId: ackRow['receipt_id'] as String,
      );
      result[bucket] = result[bucket]! + 1;
      done++;
    }
  }
}
