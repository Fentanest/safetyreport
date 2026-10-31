import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/staging_status_view.dart';

// I2s(194 화면 결함): v3 활성 문맥은 v3 저장소 한 곳에서 계산하고 legacy와
// 더하지 않는다. 최근 확인 시각·저장 건수·다음 재시도는 같은 v3 outcome 원천이다.
// flavor 분기와 떨어진 순수 함수이므로 DB 없이 단위로 검증한다.
void main() {
  Map<String, Object?> ctx() => {
        'dataset_key': 'd',
        'connection_id': 'c',
        'consent_grant_id': 'g',
        'writer_epoch': 7,
        'contributor_fingerprint': 'f',
      };

  String saved(Map<String, Object?> counts,
          {Object? ackedAt = '2026-10-28T00:00:00Z',
          Object? nextRetryAt = '2026-10-28T00:15:00Z'}) =>
      jsonEncode({
        'context': ctx(),
        'counts': counts,
        'acked_at': ackedAt,
        'next_retry_at': nextRetryAt,
      });

  test('194 repro: legacy pending 10 + v3 waiting 10 = pending 10, stored 10 with time',
      () {
    final v3 = parseV3ActiveNumbers(
      savedJson: saved({
        'sent': 10,
        'acked': 10,
        'waiting': 10,
        'published': 10,
        'not_public': 0,
        'blocked': 0,
      }),
      activeCtx: ctx(),
    )!;
    // legacy pending을 더하지 않는다: 대기 10만 보인다.
    expect(v3.retryWait, 10);
    expect(v3.stored, 10);
    expect(v3.published, 10);
    // 저장 10건과 같은 원천의 확인 시각·다음 재시도가 있어 기록 없음이 안 나온다.
    expect(v3.ackedAt, '2026-10-28T00:00:00Z');
    expect(v3.nextRetryAt, '2026-10-28T00:15:00Z');
    expect(v3.timeUnknown, isFalse);
  });

  test('context mismatch keeps the legacy display (null)', () {
    final other = ctx()..['writer_epoch'] = 8;
    expect(
      parseV3ActiveNumbers(
        savedJson: saved(
            {'acked': 10, 'waiting': 0, 'published': 1, 'blocked': 0}),
        activeCtx: other,
      ),
      isNull,
    );
  });

  test('no saved outcome keeps the legacy display (null)', () {
    expect(parseV3ActiveNumbers(savedJson: null, activeCtx: ctx()), isNull);
    expect(
        parseV3ActiveNumbers(savedJson: 'not json', activeCtx: ctx()), isNull);
  });

  test('no central ACK yet means no confirmation time', () {
    final v3 = parseV3ActiveNumbers(
      savedJson: saved(
        {'acked': 0, 'waiting': 3, 'published': 0, 'blocked': 0},
        ackedAt: null,
      ),
      activeCtx: ctx(),
    )!;
    expect(v3.stored, 0);
    expect(v3.retryWait, 3);
    expect(v3.ackedAt, isNull);
    expect(v3.timeUnknown, isFalse);
  });

  test('old format with stored rows reports unknown time instead of nothing',
      () {
    final v3 = parseV3ActiveNumbers(
      savedJson: saved(
        {'acked': 10, 'waiting': 0, 'published': 10, 'blocked': 0},
        ackedAt: null,
      ),
      activeCtx: ctx(),
    )!;
    expect(v3.stored, 10);
    expect(v3.ackedAt, isNull);
    expect(v3.timeUnknown, isTrue);
  });
}
