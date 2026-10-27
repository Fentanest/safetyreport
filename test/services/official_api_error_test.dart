import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/backfill_errors.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/official_api_error.dart';

void main() {
  test('numeric report IDs never override the actual HTTP status', () {
    for (final id in ['404', '401', '410', '419', 'login']) {
      final error = Exception('상세 조회 실패 ($id, 503)');
      expect(DbOptimize.classifyFetchError(error), 'retryable');
      expect(transientBackfillReason(error), 'server_5xx');
    }
  });

  test(
    'typed failures distinguish authentication, outage and missing source',
    () {
      for (final status in [401, 403, 419, 429, 500, 503, 404, 410]) {
        final error = OfficialApiException(
          operation: OfficialApiOperation.detail,
          httpStatus: status,
        );
        expect(
          DbOptimize.classifyFetchError(error),
          [401, 403, 419].contains(status) ? 'auth' : 'retryable',
        );
        expect(
          transientBackfillReason(error),
          status == 429
              ? 'rate_limited'
              : status >= 500
              ? 'server_5xx'
              : null,
        );
      }
      expect(
        DbOptimize.classifyFetchError(
          const OfficialApiException(
            operation: OfficialApiOperation.detail,
            httpStatus: 410,
            reportUnavailable: true,
          ),
        ),
        'permanent',
      );
    },
  );

  test(
    'arbitrary response text cannot establish auth or permanent failure',
    () {
      for (final message in [
        'body 404',
        'login error 503',
        'HTTP 503 401',
        'route 410',
      ]) {
        expect(DbOptimize.classifyFetchError(Exception(message)), 'retryable');
      }
    },
  );
}
