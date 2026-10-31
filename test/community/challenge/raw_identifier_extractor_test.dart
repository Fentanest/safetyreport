// 합성 corpus 기준. 실제 포털 golden corpus가 아니다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/challenge/raw_identifier_extractor.dart';

void main() {
  RawChallengeIdentifiers x(Object? r) => extractRawChallengeIdentifiers(r);

  test('upper-case portal keys are returned verbatim', () {
    final r = x({
      'result': {
        'C_NO': '000123',
        'STTEMNT_NO': 'SPP-2026-000045',
        'C_DATE': '2026-10-01',
      },
    });
    expect(r.internalId, '000123'); // leading zeros kept
    expect(r.reportNumber, 'SPP-2026-000045'); // hyphens kept
    expect(r.firstReportedAt, '2026-10-01');
    expect(r.extractorVersion, challengeRawExtractorVersion);
  });

  test('camelCase keys work and nothing is normalized', () {
    final r = x({
      'result': {
        'cNo': 'ＡＢ-１２', // full width: NFKC would change it
        'sttemntNo': ' SPP-2026-000045\r\n', // surrounding whitespace kept
        'cDate': '2026.10.01',
      },
    });
    expect(r.internalId, 'ＡＢ-１２');
    expect(r.reportNumber, ' SPP-2026-000045\r\n');
    expect(r.firstReportedAt, '2026.10.01');
  });

  test('missing, wrong-typed, empty and oversize fields are null', () {
    final r = x({
      'result': {
        'C_NO': null,
        'STTEMNT_NO': '',
        'C_DATE': 1.5,
        'cDate': List.filled(1, 'x'),
      },
    });
    expect(r.internalId, isNull);
    expect(r.reportNumber, isNull);
    expect(r.firstReportedAt, isNull);
    expect(r.hasNoIdentity, isTrue);
    expect(
      x({
        'result': {'C_NO': 'a' * 81},
      }).internalId,
      isNull,
    );
    expect(
      x({
        'result': {'C_NO': 'a' * 80},
      }).internalId,
      'a' * 80,
    );
    expect(
      x({
        'result': {'C_NO': true},
      }).internalId,
      isNull,
    );
  });

  test('integer ids become their decimal text, never a double', () {
    expect(
      x({
        'result': {'C_NO': 7},
      }).internalId,
      '7',
    );
    expect(
      x({
        'result': {'C_NO': 7.0},
      }).internalId,
      isNull,
    );
  });

  test('both spellings that disagree are ambiguous, not guessed', () {
    final r = x({
      'result': {'C_NO': '1', 'cNo': '2', 'STTEMNT_NO': 'S', 'sttemntNo': 'S'},
    });
    expect(r.internalId, isNull);
    expect(r.reportNumber, 'S');
  });

  test('no result block or non-map response yields all null', () {
    for (final v in [null, 'x', 5, <Object?>[], <String, Object?>{}]) {
      expect(x(v).hasNoIdentity, isTrue);
      expect(x(v).firstReportedAt, isNull);
    }
    // Top-level or list-shaped values are not read (the server reads result.*).
    expect(x({'C_NO': '1', 'result': <Object?>[]}).internalId, isNull);
  });

  test('toExtracted matches challenge-response.schema.json', () {
    final e = x({
      'result': {'C_NO': '1'},
    }).toExtracted();
    expect(e.keys.toSet(), {
      'internal_id',
      'report_number',
      'first_reported_at',
      'extractor_version',
      'source',
      'values_from_response',
    });
    expect(e['report_number'], isNull);
    expect(e['values_from_response'], true);
    expect(e['source'], 'app_detail');
    expect(
      extractRawChallengeIdentifiers({}, source: 'portal_detail').source,
      'portal_detail',
    );
  });
}
