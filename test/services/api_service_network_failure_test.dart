import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/services/api_service.dart';
import 'package:safetyreport/services/network_request_exception.dart';
import 'package:safetyreport/services/network_retry_config.dart';

import '../support/selfhost_client_fixture.dart';

void main() {
  setUp(resetSelfhostFixture);
  for (final multipart in [false, true]) {
    for (final cause in [
      TimeoutException('synthetic diagnostic timeout'),
      const SocketException('synthetic errno reset'),
      http.ClientException('synthetic client error'),
    ]) {
      test(
        'typed retry exhaustion multipart=$multipart ${cause.runtimeType}',
        () async {
          final dir = Directory.systemTemp.createTempSync('sr-api-failure-');
          addTearDown(() => dir.deleteSync(recursive: true));
          final file = File('${dir.path}/fixture.db')
            ..writeAsStringSync('fixture');
          final logs = <String>[];
          final previousPrint = debugPrint;
          debugPrint = (message, {wrapWidth}) {
            if (message != null) logs.add(message);
          };
          addTearDown(() => debugPrint = previousPrint);
          Object? failure;
          var attempts = 0;
          final operation = http.runWithClient(
            () async {
              final api = ApiService(
                baseUrl: 'https://fixture.test',
                apiKey: 'fixture',
              );
              try {
                if (multipart) {
                  await api.uploadDb(file.path);
                } else {
                  await api.getReportsPage('traffic');
                }
              } catch (e) {
                failure = e;
              }
            },
            () => selfhostMockClient((_) async {
              attempts++;
              throw cause;
            }),
          );
          await operation;
          expect(attempts, mobileMaxRetryAttempts, reason: '$failure');
          expect(failure, isA<NetworkRequestException>());
          expect((failure as NetworkRequestException).cause, same(cause));
          expect(failure.toString(), isNot(contains(cause.toString())));
          expect(failure.toString(), contains('인터넷 연결을 확인하고 다시 시도해 주세요.'));
          expect(logs.join('\n'), contains(cause.toString()));
        },
      );
    }
  }
}
