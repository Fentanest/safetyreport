// 공식 사이트 요청 속도 제한(2026-10-24 실측: 상세를 간격 없이 보내면 18건 만에 429 `detail_rate_limited`).
// 429 는 같은 요청을 늘려 가며 기다렸다 다시 보내고, 다 쓰면 요청 제한 오류로 멈춘다. 합성 응답만 쓴다.
import 'dart:async';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _limited = '{"error":"request_limited","reason":"detail_rate_limited"}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final sleeps = <Duration>[];
  final notices = <String>[];
  late DateTime now;

  setUp(() {
    StandaloneAuthService.invalidateOperations();
    StandaloneApiService.resetPacingForTest();
    sleeps.clear();
    notices.clear();
    now = DateTime.utc(2026, 10, 24);
    StandaloneApiService.nowForTest = () => now;
    StandaloneApiService.sleepForTest = (d) async {
      sleeps.add(d);
      now = now.add(d);
    };
    StandaloneApiService.rateLimitNotice = notices.add;
    StandaloneApiService.abortWait = null;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.secureStorageV10Migrated: true,
    });
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: OfficialSession(
        token: 'synthetic-token',
        username: 'tester',
        epoch: '',
        expiresAt: DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
        cookies: const {'JSESSIONID': 'synthetic-session'},
      ).encode(),
    });
  });
  tearDown(() {
    StandaloneApiService.httpClientFactoryForTest = null;
    StandaloneApiService.sleepForTest = (_) async {};
    StandaloneApiService.rateLimitNotice = null;
    StandaloneApiService.abortWait = null;
    StandaloneApiService.nowForTest = null;
  });

  test('429 waits and retries the same report instead of moving on', () async {
    final asked = <String>[];
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          asked.add(req.url.path);
          return ++calls <= 2
              ? http.Response(_limited, 429)
              : http.Response('{"result":{"C_NO":"R1"}}', 200);
        });
    final fetched = await StandaloneApiService.fetchReportDetail('R1');
    expect(fetched.result['C_NO'], 'R1');
    expect(asked.toSet(), {'/api/v1/portal/mypage/mysafereport/R1'});
    expect(calls, 3);
    expect(
      sleeps,
      containsAllInOrder([
        const Duration(seconds: 10),
        const Duration(seconds: 20),
      ]),
    );
    expect(notices.every((n) => !n.contains('R1')), isTrue);
    expect(notices, hasLength(2));
    expect(notices.every((n) => n.endsWith('(429)')), isTrue);
  });

  test(
    'persistent 429 stops with a rate-limit error after the last wait',
    () async {
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            calls++;
            return calls <=
                    StandaloneApiService.detailRateLimitWaitSeconds.length + 1
                ? http.Response(_limited, 429)
                : http.Response('{"result":{}}', 200);
          });
      await expectLater(
        StandaloneApiService.fetchReportDetail('R1'),
        throwsA(
          isA<OfficialRateLimitedException>().having(
            (e) => e.toString(),
            'user message',
            endsWith('(429)'),
          ),
        ),
      );
      expect(calls, StandaloneApiService.detailRateLimitWaitSeconds.length + 1);
      expect(sleeps, [
        for (final s in StandaloneApiService.detailRateLimitWaitSeconds)
          Duration(seconds: s),
      ]);
      await StandaloneApiService.fetchReportDetail('R2');
      expect(sleeps.last, const Duration(seconds: 300));
    },
  );

  test('a stop request ends the 429 wait right away', () async {
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          calls++;
          return http.Response(_limited, 429);
        });
    StandaloneApiService.abortWait = () => true;
    await expectLater(
      StandaloneApiService.fetchReportDetail('R1'),
      throwsA(isA<OfficialRateLimitedException>()),
    );
    expect(calls, 1);
  });

  test('requests are spaced by the official interval', () async {
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async => http.Response('{"result":{}}', 200));
    for (var i = 0; i < 3; i++) {
      await StandaloneApiService.fetchReportDetail('R$i');
    }
    // 첫 요청은 바로, 뒤 요청은 앞 요청들이 잡은 자리까지 기다린다(시험에서는 기다림이 바로 끝나 자리가 쌓인다).
    expect(sleeps, hasLength(2));
    for (var i = 0; i < sleeps.length; i++) {
      expect(sleeps[i], greaterThan(Duration.zero));
      expect(
        sleeps[i],
        lessThanOrEqualTo(
          StandaloneApiService.officialRequestInterval * (i + 1),
        ),
      );
    }
  });

  test(
    '429 doubles the request interval and steady success brings it back',
    () async {
      var calls = 0;
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            return ++calls == 1
                ? http.Response(_limited, 429)
                : http.Response('{"result":{}}', 200);
          });
      final base = StandaloneApiService.officialRequestInterval;
      await StandaloneApiService.fetchReportDetail('R1');
      expect(StandaloneApiService.currentRequestInterval, base * 2);
      for (var i = 0; i < 100; i++) {
        await StandaloneApiService.fetchReportDetail('R$i');
      }
      expect(StandaloneApiService.currentRequestInterval, base);
    },
  );

  test('unknown 429 keeps the conservative retry schedule', () async {
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          return ++calls == 1
              ? http.Response('Too Many Requests', 429)
              : http.Response('{"result":{}}', 200);
        });
    await StandaloneApiService.fetchReportDetail('R1');
    expect(sleeps, [const Duration(seconds: 120)]);
  });

  test(
    'list pacing is faster while detail pacing remains three seconds',
    () async {
      final sentAt = <DateTime>[];
      StandaloneApiService.httpClientFactoryForTest = () =>
          MockClient((req) async {
            sentAt.add(now);
            return http.Response(
              req.url.path.endsWith('/mysafereport')
                  ? '{"result":[],"totalCnt":0}'
                  : '{"result":{}}',
              200,
            );
          });
      final year = DateTime.now().year;
      await StandaloneApiService.fetchTotalCount(
        years: {year, year - 1, year - 2},
      );
      await StandaloneApiService.fetchReportDetail('R1');
      await StandaloneApiService.fetchReportDetail('R2');
      // 2026-10-30: 목록 2.2초(서버 분당 약 30건 제한), 상세 3초.
      expect(sentAt.map((at) => at.difference(sentAt.first).inMilliseconds), [
        0,
        2200,
        4400,
        6600,
        9600,
      ]);
    },
  );

  test('list_rate_limited waits only until the next server minute', () async {
    // 2026-10-30 실측: Retry-After 없이 매분 0초에 풀린다. 120초가 아니라 다음 분까지만 기다린다.
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          if (++calls == 1) {
            return http.Response(
              '{"error":"request_limited","reason":"list_rate_limited"}',
              429,
              headers: {'date': 'Fri, 30 Oct 2026 04:23:12 GMT'},
            );
          }
          return http.Response('{"result":[],"totalCnt":0}', 200);
        });
    final year = DateTime.now().year;
    final base = StandaloneApiService.currentRequestInterval;
    await StandaloneApiService.fetchTotalCount(years: {year});
    expect(sleeps, [const Duration(seconds: 49)]);
    expect(notices.single, contains('49초'));
    // 목록 제한은 상세 간격을 늘리지 않는다.
    expect(StandaloneApiService.currentRequestInterval, base);
  });

  test('list_rate_limited without a Date header waits 61 seconds', () async {
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          return ++calls == 1
              ? http.Response(
                  '{"error":"request_limited","reason":"list_rate_limited"}',
                  429,
                )
              : http.Response('{"result":[],"totalCnt":0}', 200);
        });
    await StandaloneApiService.fetchTotalCount(years: {DateTime.now().year});
    expect(sleeps, [const Duration(seconds: 61)]);
  });

  for (final header in ['900', 'Sat, 24 Oct 2026 00:15:00 GMT']) {
    test(
      'server Retry-After $header takes precedence over short retry',
      () async {
        var calls = 0;
        StandaloneApiService.httpClientFactoryForTest = () =>
            MockClient((req) async {
              return ++calls == 1
                  ? http.Response(
                      _limited,
                      429,
                      headers: {
                        'retry-after': header,
                        'date': HttpDate.format(now),
                      },
                    )
                  : http.Response('{"result":{}}', 200);
            });
        await StandaloneApiService.fetchReportDetail('R1');
        expect(sleeps, [const Duration(seconds: 900)]);
      },
    );
  }

  test('invalid Retry-After uses the bounded detail retry schedule', () async {
    var calls = 0;
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          return ++calls == 1
              ? http.Response(_limited, 429, headers: {'retry-after': '-1'})
              : http.Response('{"result":{}}', 200);
        });
    await StandaloneApiService.fetchReportDetail('R1');
    expect(sleeps, [const Duration(seconds: 10)]);
  });

  test('an already queued request observes a later shared cooldown', () async {
    final firstResponse = Completer<http.Response>();
    final firstStarted = Completer<void>();
    final paceStarted = Completer<void>();
    final releasePace = Completer<void>();
    final sent = <({String id, DateTime at})>[];
    var firstCalls = 0;
    var holdFirstSleep = true;
    StandaloneApiService.sleepForTest = (d) async {
      sleeps.add(d);
      if (holdFirstSleep) {
        holdFirstSleep = false;
        paceStarted.complete();
        await releasePace.future;
      }
      now = now.add(d);
    };
    StandaloneApiService.httpClientFactoryForTest = () =>
        MockClient((req) async {
          sent.add((id: req.url.pathSegments.last, at: now));
          if (req.url.path.endsWith('/R1') && firstCalls++ == 0) {
            firstStarted.complete();
            return firstResponse.future;
          }
          return http.Response('{"result":{}}', 200);
        });
    final first = StandaloneApiService.fetchReportDetail('R1');
    await firstStarted.future;
    final second = StandaloneApiService.fetchReportDetail('R2');
    await paceStarted.future;
    final notice = Completer<void>();
    StandaloneApiService.rateLimitNotice = (_) => notice.complete();
    firstResponse.complete(http.Response(_limited, 429));
    await notice.future;
    expect(sent.map((s) => s.id), ['R1']);
    releasePace.complete();
    await Future.wait([first, second]);
    expect(sent.map((s) => s.id), ['R1', 'R2', 'R1']);
    expect(sent[1].at.difference(sent[0].at), const Duration(seconds: 10));
    expect(sent[2].at.difference(sent[1].at), const Duration(seconds: 6));
  });
}
