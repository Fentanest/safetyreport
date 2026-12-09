// Q4 (issue 128): one receipts answer stores all rows that validate in ONE
// write transaction, while a row the server contradicts still commits the
// rows before it and raises the same error (C3). These tests pin the
// transaction count, the prefix commit, inactive routing and the DB-exception
// result without touching the wire contract.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart';

import 'upload_test.dart' as wire;

/// In-memory V3 state that behaves like a transaction: [atomic] restores the
/// pre-transaction rows on any error, so the batch's all-or-nothing rollback is
/// observable exactly as it would be over SQLite.
class TxMemory implements AtomicV3State {
  final rows = <String, Map<String, Object?>>{};

  /// Count of committed transactions that wrote a receipt:/late_receipt: row.
  int receiptTx = 0;

  /// When set, the next write of this key fails once (synthetic mid-batch DB
  /// exception).
  String? failWriteKey;

  var _inAtomic = false;
  var _wroteReceipt = false;

  Map<String, Object?>? _copy(Map? value) => value == null
      ? null
      : (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();

  @override
  Future<Map<String, Object?>?> read(String key) async => _copy(rows[key]);

  @override
  Future<Map<String, Map<String, Object?>>> entries(String prefix) async => {
    for (final key in rows.keys.where((k) => k.startsWith(prefix)))
      key: _copy(rows[key])!,
  };

  @override
  Future<void> write(String key, Map<String, Object?> value) async {
    if (failWriteKey == key) {
      failWriteKey = null;
      throw StateError('synthetic mid-batch write failure');
    }
    if (_inAtomic &&
        (key.startsWith('receipt:') || key.startsWith('late_receipt:'))) {
      _wroteReceipt = true;
    }
    rows[key] = _copy(value)!;
  }

  @override
  Future<void> remove(String key) async {
    rows.remove(key);
  }

  @override
  Future<T> atomic<T>(Future<T> Function(V3State tx) action) async {
    final snapshot = {
      for (final e in rows.entries) e.key: _copy(e.value)!,
    };
    _inAtomic = true;
    _wroteReceipt = false;
    try {
      final result = await action(this);
      if (_wroteReceipt) receiptTx++;
      return result;
    } catch (_) {
      rows
        ..clear()
        ..addAll(snapshot);
      rethrow;
    } finally {
      _inAtomic = false;
    }
  }
}

/// V3 API with per-position receipt behaviour: malformed, quarantined-on-poll.
class ReceiptApi implements V3Api {
  ReceiptApi(this.state);
  final TxMemory state;
  final sent = <Map<String, Object?>>[];
  final originals = <String, Map>{};
  final receiptIds = <List<String>>[];

  int? malformPosition; // this position validates as receipt_content_mismatch
  Set<int> quarantinePositions = const {};
  int? failWritePosition; // this position's receipt: write throws once
  String receiptState = 'parse_pending';

  static const receiptId = '44444444-4444-4444-8444-444444444444';

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (route.endsWith('/receipts')) {
      final ids = (body['event_ids'] as List).cast<String>();
      receiptIds.add(ids);
      for (final i in quarantinePositions) {
        if (i < ids.length) {
          state.rows['quarantined:${ids[i]}'] = {'reason': 'test'};
        }
      }
      if (failWritePosition != null && failWritePosition! < ids.length) {
        state.failWriteKey = 'receipt:${ids[failWritePosition!]}';
      }
      return {
        'protocol': 3,
        'results': [
          for (var i = 0; i < ids.length; i++)
            () {
              final e = originals[ids[i]]!;
              final malformed = malformPosition == i;
              return {
                'event_id': ids[i],
                'state': receiptState,
                'attested': true,
                'receipt_id': receiptId,
                'content': {
                  'source_report_key': v3SourceKey(
                    e['source_report_id'] as String,
                  ),
                  'raw_sha256': malformed
                      ? '0' * 64
                      : (e['raw'] as Map)['sha256'],
                  'supplement_sha256': e['supplement_sha256'],
                  'content_revision': e['source_revision'],
                },
                'not_public_reason': null,
              };
            }(),
        ],
      };
    }
    expect(compressed, true);
    sent.add(body);
    final e = (body['events'] as List).single as Map;
    originals[e['event_id'] as String] = e;
    return {
      'protocol': 3,
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'results': [
        {
          'event_id': e['event_id'],
          'status': 'stored',
          'durable': true,
          'attested': true,
          'receipt_id': receiptId,
          'content': {
            'source_report_key': v3SourceKey(
              e['source_report_id'] as String,
            ),
            'raw_sha256': (e['raw'] as Map)['sha256'],
            'supplement_sha256': e['supplement_sha256'],
            'content_revision': e['source_revision'],
          },
          'parse_status': 'pending',
          'publication_status': 'pending',
          'not_public_reason': null,
        },
      ],
      'challenge': null,
      'dataset_revision': '1',
      'eligibility_revision': '1',
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  V3Upload uploader(TxMemory state, ReceiptApi api) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    api: api,
    state: state,
    session: () async => wire.issued(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: () async => true,
  );

  Future<dynamic> run(V3Upload u, List<Map<String, Object?>> inputs) =>
      u.run(
        inputs: inputs,
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );

  List<Map<String, Object?>> twenty() =>
      [for (var i = 0; i < 20; i++) wire.input('batch-$i')];

  Set<String> receiptIds(TxMemory state) => {
    for (final key in state.rows.keys.where((k) => k.startsWith('receipt:')))
      key.substring('receipt:'.length),
  };

  test('twenty good receipts commit in one write transaction', () async {
    final state = TxMemory();
    final api = ReceiptApi(state);
    final result = await run(uploader(state, api), twenty());

    expect(result['acked'], 20);
    expect(api.sent, hasLength(20));
    expect(api.receiptIds, hasLength(1));
    expect(api.receiptIds.single, hasLength(20));
    expect(state.receiptTx, 1, reason: 'one receipts answer = one write tx');
    expect(receiptIds(state), api.receiptIds.single.toSet());
    expect(state.rows.keys.where((k) => k.startsWith('late_receipt:')), isEmpty);
  });

  test('a contradiction in the middle commits only the rows before it', () async {
    final state = TxMemory();
    final api = ReceiptApi(state)..malformPosition = 7;
    final inputs = twenty();

    await expectLater(
      run(uploader(state, api), inputs),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          'receipt_content_mismatch',
        ),
      ),
    );

    final polled = api.receiptIds.single;
    expect(polled, hasLength(20));
    // Rows 0..6 committed in the one batch transaction; rows 7..19 (including
    // the bad row) were not written.
    expect(receiptIds(state), polled.sublist(0, 7).toSet());
    expect(state.receiptTx, 1);
    for (final id in polled.sublist(7)) {
      expect(state.rows.containsKey('receipt:$id'), isFalse);
      expect(state.rows.keys.where((k) => k.startsWith('late_receipt:$id:')), isEmpty);
      // Their due row stays so the next poll retries them.
      expect(state.rows.containsKey('receipt_due:$id'), isTrue);
    }
  });

  test('inactive rows route to late_receipt, active rows to receipt', () async {
    final state = TxMemory();
    final api = ReceiptApi(state)..quarantinePositions = {2, 5};
    final result = await run(uploader(state, api), twenty());

    final polled = api.receiptIds.single;
    final inactive = {polled[2], polled[5]};
    expect(result['waiting'], 18, reason: 'inactive rows are not counted');
    for (final id in polled) {
      if (inactive.contains(id)) {
        expect(state.rows.containsKey('receipt:$id'), isFalse);
        expect(
          state.rows.keys.where((k) => k.startsWith('late_receipt:$id:')),
          hasLength(1),
        );
      } else {
        expect(state.rows.containsKey('receipt:$id'), isTrue);
        expect(
          state.rows.keys.where((k) => k.startsWith('late_receipt:$id:')),
          isEmpty,
        );
      }
    }
    expect(state.receiptTx, 1, reason: 'the mixed batch is still one tx');
  });

  test('a mid-batch DB exception rolls the whole batch back for retry', () async {
    final state = TxMemory();
    final api = ReceiptApi(state)..failWritePosition = 5;

    await expectLater(
      run(uploader(state, api), twenty()),
      throwsA(isA<V3StorageWait>()),
    );

    final polled = api.receiptIds.single;
    expect(receiptIds(state), isEmpty, reason: 'the batch did not commit');
    expect(state.receiptTx, 0);
    for (final id in polled) {
      expect(state.rows.keys.where((k) => k.startsWith('late_receipt:$id:')), isEmpty);
      // The finalize's due row survives the rollback, so the next poll retries.
      expect(state.rows.containsKey('receipt_due:$id'), isTrue);
    }
  });

  test('stored receipt content is identical to the per-row write', () async {
    final state = TxMemory();
    final api = ReceiptApi(state);
    final result = await run(uploader(state, api), twenty());
    expect(result['acked'], 20);

    for (final id in api.receiptIds.single) {
      final row = state.rows['receipt:$id']!;
      expect(row['_validated'], isTrue);
      expect(
        row['_source_report_id'],
        api.originals[id]!['source_report_id'],
      );
      expect(row['_ack_bound'], isTrue);
      expect(row['_head_namespace'], '');
      expect(row['_next_poll_ms'], isA<int>());
      expect(state.rows.containsKey('receipt_due:$id'), isTrue);
    }
  });
}
