import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/upload_policy.dart';

void main() {
  const id = '11111111-1111-4111-8111-111111111111',
      receipt = '22222222-2222-4222-8222-222222222222';
  test(
    'stored durable fields share original policy rules without manufacturing a protocol ACK',
    () {
      for (final status in durableStatuses) {
        final row = {
          'event_id': id,
          'ack_status': status,
          'receipt_id': receipt,
          'projection_status': null,
        };
        final facts = HistoricalUploadAckProjection.fromJournal(row);
        expect(facts.eventId, id);
        expect(facts.status, status);
        expect(facts.receiptId, receipt);
        final ack = interpretAck(
          [id],
          {
            'protocol': 2,
            'request_id': 'setup-request',
            'results': [
              {
                'event_id': id,
                'status': status,
                'durable': true,
                'receipt_id': receipt,
                'projection_status': null,
              },
            ],
          },
          protocol: 2,
        );
        expect(ack.events[id]!.outcome, 'done');
        expect(ack.events[id]!.receiptId, facts.receiptId);
        expect(
          row.keys,
          unorderedEquals([
            'event_id',
            'ack_status',
            'receipt_id',
            'projection_status',
          ]),
        );
      }
    },
  );
  test(
    'invalid projection fields are rejected by normal ACK and historical reader',
    () {
      final emptyId = interpretAck(
        [''],
        {
          'protocol': 1,
          'request_id': 'setup-request',
          'results': [
            {
              'event_id': '',
              'status': 'accepted',
              'durable': true,
              'receipt_id': receipt,
              'projection_status': null,
            },
          ],
        },
      );
      expect(emptyId.kind, 'error');
      expect(emptyId.errorClass, 'invalid_ack');
      for (final change in [
        {'event_id': ''},
        {'receipt_id': 'bad'},
        {'ack_status': 'future-status'},
        {'projection_status': 'future-projection'},
      ]) {
        final row = {
          'event_id': id,
          'ack_status': 'accepted',
          'receipt_id': receipt,
          'projection_status': null,
          ...change,
        };
        expect(
          () => HistoricalUploadAckProjection.fromJournal(row),
          throwsFormatException,
        );
        final ack = interpretAck(
          [id],
          {
            'protocol': 1,
            'request_id': 'setup-request',
            'results': [
              {
                'event_id': row['event_id'],
                'status': row['ack_status'],
                'durable': true,
                'receipt_id': row['receipt_id'],
                'projection_status': row['projection_status'],
              },
            ],
          },
        );
        expect(ack.kind, 'error');
        expect(ack.errorClass, 'invalid_ack');
      }
    },
  );
}
