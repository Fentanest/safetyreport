import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/api_service.dart';
import 'package:safetyreport/services/server_connection_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import '../support/selfhost_client_fixture.dart';

void main() {
  setUp(resetSelfhostFixture);
  test('HTTP suffix is shared, deduplicated and never invented', () {
    expect(httpStatusMessage('안내', 403), '안내 (403)');
    expect(httpStatusMessage('안내 (403)', 403), '안내 (403)');
    expect(httpStatusMessage('안내 (403)', 503), '안내 (403·503)');
    expect(
      httpStatusMessage('안내', null, statuses: [503, 401, 503]),
      '안내 (401·503)',
    );
    for (final status in [null, 0, 600]) {
      expect(httpStatusMessage('안내', status), '안내');
    }
    for (final error in [
      TimeoutException('secret-host'),
      const SocketException('secret-host'),
      const OfficialNetworkException(),
      const OfficialRateLimitedException(), // also used for stop, no response
      const TokenExpiredException(), // no stored credentials, no response
    ]) {
      final text = userErrorMessage(error, fallback: '연결을 확인해 주세요.');
      expect(text, isNot(matches(r'\(\d{3}\)$')));
      expect(text, isNot(contains('secret-host')));
    }
  });

  test('relogin preserves actual status through its result and exception', () {
    for (final outcome in [ReloginOutcome.rejected, ReloginOutcome.transient]) {
      const text = '로그인을 확인해 주세요.';
      final result = ReloginResult(outcome, message: text, httpStatus: 401);
      expect(result.message, '$text (401)');
      expect(
        () => StandaloneAuthService.tokenFromRelogin(result),
        throwsA(
          predicate<Object>(
            (e) => errorHttpStatus(e) == 401 && e.toString() == '$text (401)',
          ),
        ),
      );
    }
  });

  for (final status in [401, 403, 429, 503]) {
    test(
      'connection check displays actual $status without changing verdict',
      () async {
        final result = await ServerConnectionService.checkVersion(
          baseUrl: 'https://fixture.test',
          apiKey: 'fixture',
          client: MockClient(
            (_) async => http.Response('private_token', status),
          ),
        );
        expect(
          result.status,
          [401, 403].contains(status)
              ? ServerConnectionStatus.unauthorized
              : ServerConnectionStatus.httpError,
        );
        expect(result.isTransient, status == 503);
        expect(result.message, endsWith('($status)'));
        expect(result.message, isNot(contains('private_token')));
      },
    );
    for (final operation in [
      'summary',
      'status',
      'page',
      'download',
      'upload',
    ]) {
      test(
        'legacy $operation HTTP $status is an easy message with a suffix',
        () async {
          final dir = await Directory.systemTemp.createTemp('sr-http-display-');
          addTearDown(() => dir.delete(recursive: true));
          final file = File('${dir.path}/fixture.db');
          await file.writeAsString('fixture');
          await http.runWithClient(
            () async {
              final api = ApiService(
                baseUrl: 'https://fixture.test',
                apiKey: 'fixture',
              );
              await expectLater(
                () async {
                  switch (operation) {
                    case 'summary':
                      await api.getSummary();
                    case 'status':
                      await api.getCrawlStatus();
                    case 'page':
                      await api.getReportsPage('traffic');
                    case 'download':
                      await api.downloadDbToFile('${dir.path}/received.db');
                    case 'upload':
                      await api.uploadDb(file.path);
                  }
                },
                throwsA(
                  predicate<Object>(
                    (e) =>
                        e.toString().endsWith('($status)') &&
                        !e.toString().contains('private_token') &&
                        !e.toString().contains('https://'),
                  ),
                ),
              );
            },
            () => selfhostMockClient(
              (_) async => http.Response('{"message":"private_token"}', status),
            ),
          );
        },
      );
    }
  }
}
