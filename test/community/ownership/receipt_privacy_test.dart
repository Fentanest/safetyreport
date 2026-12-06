import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/v3/metadata.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

void main() {
  Map<String, Object?> receipt(Object? reason) => {
    'event_id': 'synthetic-event',
    'receipt_id': 'synthetic-receipt',
    'state': 'not_public',
    'attested': true,
    'not_public_reason': reason,
    'content': {
      'source_report_key': 'a' * 64,
      'raw_sha256': 'b' * 64,
      'supplement_sha256': null,
      'content_revision': 1,
    },
  };
  for (final reason in [
    'ownership_review',
    'ownership_excluded',
    'operator_excluded',
  ]) {
    test(
      'receipt $reason yields the ordinary policy/quality metadata, no report ownership distinction',
      () {
        final original = receipt(reason);
        final before = jsonEncode(original);
        final compact = compactV3Receipt(original);
        expect(compact, compactV3Receipt(receipt('policy_or_quality')));
        expect(compact['not_public_reason'], 'policy_or_quality');
        expect(jsonEncode(compact), isNot(contains(reason)));
        expect(
          jsonEncode(original),
          before,
        ); // immutable network evidence is not rewritten
      },
    );
  }
  test('ordinary reasons, null and pending/public state remain unchanged', () {
    for (final reason in [
      null,
      'policy_or_quality',
      'parse_failed',
      'not_eligible',
    ]) {
      expect(compactV3Receipt(receipt(reason)), receipt(reason));
    }
    for (final state in ['parse_pending', 'published', 'unknown']) {
      final row = receipt(null)..['state'] = state;
      expect(compactV3Receipt(row), row);
    }
  });
  test(
    'structured extension/canary in reason cannot bypass scalar metadata allowlist',
    () {
      final row = receipt({
        'account_id': 'CANARY-ACCOUNT',
        'address': 'CANARY-ADDRESS',
      })..['ownership_evidence'] = {'plate': 'CANARY-PLATE'};
      final compact = compactV3Receipt(row);
      expect(compact.containsKey('not_public_reason'), isFalse);
      expect(jsonEncode(compact), isNot(contains('CANARY')));
      expect(compact['event_id'], row['event_id']);
      expect(compact['content'], row['content']);
    },
  );
  test(
    'old cached receipt note and error UI use generic copy; explicit account hold remains separate',
    () {
      expect(
        ownershipReceiptText({'not_public_reason': 'ownership_review'}),
        ownershipReceiptText({'not_public_reason': 'policy_or_quality'}),
      );
      expect(
        uploadErrorText('ownership_review'),
        uploadErrorText('policy_or_quality'),
      );
      expect(uploadErrorText('ownership_review'), isNot(contains('운영자')));
      expect(uploadErrorText('ownership_blocked'), contains('운영자에게 문의'));
      // An explicit definitive operator exclusion is separate from receipt-derived
      // conflict review; its original ACK/error semantics are retained.
      expect(
        ownershipReceiptText({
          'error': {'code': 'ownership_excluded'},
        }),
        '운영자 확인으로 공유에서 뺐어요',
      );
    },
  );
  test('old provenance-free notes cannot disclose an operator exclusion', () {
    expect(
      ownershipSavedReceiptText({'code': 'ownership_review'}),
      '서버에 백업으로만 보관하고 지도에는 공개하지 않아요',
    );
    for (final reason in ['ownership_excluded', 'operator_excluded']) {
      expect(
        ownershipSavedReceiptText({'code': reason}),
        '운영자 확인으로 공유에서 뺐어요',
      );
    }
    expect(
      ownershipSavedReceiptText({
        'code': 'ownership_excluded',
        'source': 'ack',
      }),
      '운영자 확인으로 공유에서 뺐어요',
    );
    expect(
      ownershipSavedReceiptText({'code': 'ownership_review', 'source': 'ack'}),
      isNull,
    );
  });
  test(
    'ACK metadata and original ACK bytes remain independent of receipt sanitisation',
    () {
      final row = receipt('ownership_review')..['status'] = 'stored';
      final ack = {
        'protocol': 3,
        'request_id': 'synthetic-request',
        'results': [row],
      };
      final bytes = jsonEncode(ack);
      final before = compactV3Ack(ack);
      compactV3Receipt(row);
      expect(jsonEncode(ack), bytes);
      expect(compactV3Ack(ack), before);
      expect(
        (before['results'] as List).single['not_public_reason'],
        'ownership_review',
      );
    },
  );
}
