import 'dart:async';
import 'dart:convert';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/v3/client.dart';
// CloudAvailability 쿨다운 지터(±20%) + 연속 실패 점증(300·2^(n-1), 상한 1800초, 성공 시 n=0) 회귀.
// Cloud-retry-brief 공용 원칙 ①(PC 와 같은 식). isolate 간 공유는 같은 community.db(store)를 쓰는
// 서로 다른 CloudAvailability 인스턴스로 흉내 낸다(실제로는 포그라운드/WorkManager 가 각자 isolate).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';

import 'fixed_random.dart';

const _url = 'https://proj.supabase.test';

void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('cloud_avail_test_');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', 
      path: dbPath,
      factory: databaseFactoryFfi,
    );
  });
  tearDown(() async {
    CloudAvailability.shared = null;
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  test(
    'V3 status 429 persists a wait, repeated runs do not send or extend, recovery shares the fresh result',
    () async {
      var clock = DateTime.utc(2026, 11, 12);
      final cloud = CloudAvailability(
        store,
        _url,
        now: () => clock,
        random: const FixedRandom(),
      );
      CloudAvailability.shared = cloud;
      final cache = StatusReadCache(now: () => clock);
      var calls = 0;
      final api = V3Http(
        origin: _url,
        publicKey: 'public',
        current: () async => true,
        token: ({rejected}) async => 'token',
        statusReads: cache,
        client: MockClient((r) async {
          calls++;
          return calls == 1
              ? http.Response(
                  jsonEncode({
                    'error': {
                      'code': 'rate_limited',
                      'retryable': true,
                      'retry_after_seconds': 600,
                    },
                  }),
                  429,
                  headers: {'retry-after': '60'},
                )
              : http.Response('{}', 200);
        }),
      );
      Future<void> status() =>
          api.post('community-account/status', {'protocol': 1}).then((_) {});
      await expectLater(
        status(),
        throwsA(isA<V3Failure>().having((e) => e.httpStatus, 'status', 429)),
      );
      expect(cloud.rateLimited, true);
      final at = await cloud.deadline();
      expect(
        at,
        clock.add(const Duration(seconds: 600)),
        reason: 'longer server body wait wins over header/base',
      );
      for (var i = 0; i < 40; i++) {
        await expectLater(status(), throwsA(isA<V3Failure>()));
      }
      expect(calls, 1);
      expect(await cloud.deadline(), at);
      expect(await cloud.consecutiveFailures(), 1);
      clock = at!;
      await status();
      await status();
      expect(calls, 2);
      expect(await cloud.deadline(), isNull);
      expect(cloud.rateLimited, false);
      // A second engine/service instance restores the persisted classification.
      await cloud.failed(statusCode: 429);
      final other = CloudAvailability(store, _url, now: () => clock);
      await other.deadline();
      expect(other.rateLimited, true);
    },
  );

  test('escalatedCooldownBaseSeconds: 300·2^(n-1), 상한 1800초', () {
    expect(escalatedCooldownBaseSeconds(1), 300);
    expect(escalatedCooldownBaseSeconds(2), 600);
    expect(escalatedCooldownBaseSeconds(3), 1200);
    expect(escalatedCooldownBaseSeconds(4), 1800); // 2400 → 상한
    expect(escalatedCooldownBaseSeconds(5), 1800);
    expect(escalatedCooldownBaseSeconds(100), 1800);
  });

  test('지터는 기준값의 ±20% 범위 안에서만 움직인다(균등)', () async {
    final clock = DateTime.utc(2026, 10, 7);
    final low = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(0.0),
    );
    await low.failed(statusCode: 503);
    expect(
      await low.deadline(),
      clock.add(const Duration(seconds: 240)), // 300 * 0.8
      reason: 'nextDouble()==0.0 → 지터 하한',
    );

    // 같은 store/URL 이라 마감이 남아있다 — 새 store 로 상한 지터를 따로 확인한다.
    final tmp2 = await Directory.systemTemp.createTemp('cloud_avail_test2_');
    addTearDown(() => tmp2.delete(recursive: true));
    final store2 = await CommunityStore.open(scopeRoot: '${'${tmp2.path}/community.db'}.scope', 
      path: '${tmp2.path}/community.db',
      factory: databaseFactoryFfi,
    );
    addTearDown(() => CommunityStore.closeForTest(store2.path));
    final high = CloudAvailability(
      store2,
      _url,
      now: () => clock,
      random: const FixedRandom(1.0),
    );
    await high.failed(statusCode: 503);
    expect(
      await high.deadline(),
      clock.add(const Duration(seconds: 360)), // 300 * 1.2
      reason: 'nextDouble()==1.0 → 지터 상한',
    );
  });

  test('연속 실패 점증은 같은 store 를 쓰는 다른 인스턴스(= isolate) 사이에 공유된다', () async {
    var clock = DateTime.utc(2026, 10, 7);
    final foreground = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    await foreground.failed(statusCode: 503); // n=1 → 300초
    expect(await foreground.consecutiveFailures(), 1);
    expect(
      await foreground.deadline(),
      clock.add(const Duration(seconds: 300)),
    );

    clock = clock.add(const Duration(seconds: 301)); // 첫 쿨다운이 끝난 뒤
    // "다른 isolate" — 같은 store 를 새 인스턴스로 연다. 공유가 안 되면(수정 전) n 이 다시
    // 1부터 시작해 300초가 나온다 — 이 시험은 그 상태에서 실패한다.
    final background = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    await background.failed(statusCode: 503); // n=2 → 600초
    expect(await background.consecutiveFailures(), 2);
    expect(
      await background.deadline(),
      clock.add(const Duration(seconds: 600)),
    );

    clock = clock.add(const Duration(seconds: 601));
    await foreground.failed(
      statusCode: 503,
    ); // n=3 → 1200초(다시 foreground 인스턴스로)
    expect(await foreground.consecutiveFailures(), 3);
    expect(
      await foreground.deadline(),
      clock.add(const Duration(seconds: 1200)),
    );
  });

  test('성공하면 연속 실패 횟수가 0 으로 돌아가 다음 실패는 다시 300초부터 시작한다', () async {
    var clock = DateTime.utc(2026, 10, 7);
    final avail = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    CloudAvailability.shared = avail;
    await avail.failed(statusCode: 503); // n=1
    clock = clock.add(const Duration(seconds: 301));
    await avail.failed(statusCode: 503); // n=2 → 600초
    expect(await avail.consecutiveFailures(), 2);

    clock = clock.add(const Duration(seconds: 601)); // n=2 쿨다운도 지남
    final client = CloudHttpClient(
      MockClient((r) async => http.Response('{}', 200)),
    );
    await client.get(Uri.parse('$_url/auth/v1/user'));
    expect(await avail.consecutiveFailures(), 0, reason: '성공하면 n=0');
    expect(await avail.coolingDown(), isFalse);

    await avail.failed(statusCode: 503); // 새 연속 실패: 다시 n=1 → 300초(점증이 이어지지 않는다)
    expect(await avail.consecutiveFailures(), 1);
    expect(await avail.deadline(), clock.add(const Duration(seconds: 300)));
  });

  test('서버 Retry-After 가 점증 기준보다 길면 그 값을 따르고(줄이지 않는다), 짧으면 점증값이 이긴다', () async {
    var clock = DateTime.utc(2026, 10, 7);
    final avail = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    await avail.failed(
      statusCode: 503,
      retryAfterSeconds: 50,
    ); // n=1: 점증 300 > Retry-After 50 → 300
    expect(await avail.deadline(), clock.add(const Duration(seconds: 300)));

    clock = clock.add(const Duration(seconds: 301));
    await avail.failed(
      statusCode: 503,
      retryAfterSeconds: 5000,
    ); // n=2: 점증 600 < Retry-After 5000 → 5000
    expect(await avail.deadline(), clock.add(const Duration(seconds: 5000)));
  });

  Future<Duration?> observe(
    CloudAvailability cloud,
    int status,
    String body, {
    Map<String, String> headers = const {},
  }) async {
    final request = http.Request(
      'POST',
      Uri.parse('$_url/functions/v1/community-ingest-v3/attestation/session'),
    );
    final pass = await cloud.admit(request);
    final bytes = utf8.encode(body);
    return cloud.observeCompleted(
      pass,
      request,
      http.StreamedResponse(
        Stream.value(bytes),
        status,
        headers: headers,
        request: request,
      ),
      bytes,
    );
  }

  test(
    'M2: 503에 attestation_nonce_expired가 실려 와도 다른 503처럼 공용 쿨다운을 건다',
    () async {
      final clock = DateTime.utc(2026, 12, 6, 12);
      final avail = CloudAvailability(
        store,
        _url,
        now: () => clock,
        random: const FixedRandom(),
      );
      // 서버는 만료 nonce를 409로만 보낸다. 503에 이 코드가 오면 서버 모양이
      // 예상과 다르다는 뜻이므로, 공유 전체 대기를 조용히 건너뛰지 않는다.
      final wait = await observe(
        avail,
        503,
        jsonEncode({
          'error': {
            'code': 'attestation_nonce_expired',
            'reason_code': 'attestation_temporary',
            'retry_mode': 'reattest',
            'retryable': true,
            'retry_after_seconds': 1,
          },
        }),
      );
      expect(wait, isNotNull);
      expect(await avail.coolingDown(), isTrue);
      expect(await avail.consecutiveFailures(), 1);
      expect(
        await avail.deadline(),
        clock.add(const Duration(seconds: 300)),
      );
    },
  );

  test('M7: 진짜 503(JSON·비JSON)과 429는 공용 쿨다운을 그대로 유지한다', () async {
    var clock = DateTime.utc(2026, 12, 6, 12);
    final avail = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    final cases = <(int, String)>[
      (
        503,
        jsonEncode({
          'error': {'code': 'service_unavailable', 'retryable': true},
        }),
      ),
      (503, '<html>upstream unavailable</html>'),
      (
        429,
        jsonEncode({
          'error': {
            'code': 'rate_limited',
            'retryable': true,
            'retry_after_seconds': 600,
          },
        }),
      ),
    ];
    var expected = 0;
    for (final (status, body) in cases) {
      expected++;
      final wait = await observe(
        avail,
        status,
        body,
        headers: {'retry-after': '60'},
      );
      expect(wait, isNotNull, reason: '$status $body');
      expect(await avail.coolingDown(), isTrue, reason: '$status $body');
      expect(await avail.consecutiveFailures(), expected, reason: '$status');
      clock = clock.add(const Duration(seconds: 5000));
    }
  });

  /// RuntimeDiagnostics lines captured for one test.
  final diagnostics = <String>[];
  setUp(() {
    diagnostics.clear();
    final previous = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = diagnostics.add;
    addTearDown(() => RuntimeDiagnostics.sink = previous);
  });

  List<Map<String, dynamic>> records() => [
    for (final line in diagnostics)
      jsonDecode(line.substring(line.indexOf('{'))) as Map<String, dynamic>,
  ];

  int count(String event, {String? reason, String? stage}) => records()
      .where(
        (r) =>
            r['event'] == event &&
            (reason == null || r['reason'] == reason) &&
            (stage == null || r['stage'] == stage),
      )
      .length;

  test(
    'HTTP 200 뒤 local DB 기록 실패는 net/timeout이 아니라 localDb 저장 오류로 남는다',
    () async {
      var clock = DateTime.utc(2026, 12, 8, 12);
      final avail = CloudAvailability(
        store,
        _url,
        now: () => clock,
        random: const FixedRandom(),
      );
      final request = http.Request(
        'POST',
        Uri.parse('$_url/functions/v1/community-ingest-v3/attestation/session'),
      );
      // A stored deadline that has just expired makes admit() take a probe and
      // keeps `pass.at`, so a 200 response goes through the meta-clearing write.
      await avail.failed(statusCode: 503);
      clock = clock.add(const Duration(seconds: 301));
      final pass = await avail.admit(request);
      expect(pass.refusal, isNull);
      expect(pass.probe, isTrue);
      expect(pass.at, isNotNull);

      final localDbError = StateError('injected community.db write failure');
      var writes = 0;
      Future<T> inject<T>(Future<T> Function(Transaction tx) body) {
        writes++;
        // First write is the response observation; the second is the probe
        // lease release in `finally`, which must keep working.
        if (writes == 1) return Future<T>.error(localDbError);
        return store.transaction(body);
      }

      await expectLater(
        CloudAvailability.withWriteExecutor(
          inject,
          () => avail.complete(
            pass,
            request,
            () async => http.StreamedResponse(
              Stream.value(utf8.encode('{}')),
              200,
              request: request,
            ),
          ),
        ),
        throwsA(same(localDbError)),
      );
      expect(writes, 2);
      expect(count('backgroundCheck', reason: 'net'), 0);
      expect(count('backgroundCheck', reason: 'timeout'), 0);
      expect(count('localDb', stage: 'error'), 1);
    },
  );

  test('HTTP 송신 실패는 여전히 backgroundCheck net이고 localDb는 남기지 않는다', () async {
    final avail = CloudAvailability(
      store,
      _url,
      now: () => DateTime.utc(2026, 12, 8, 12),
      random: const FixedRandom(),
    );
    final request = http.Request(
      'POST',
      Uri.parse('$_url/functions/v1/community-ingest-v3/attestation/session'),
    );
    final pass = await avail.admit(request);
    expect(pass.probe, isFalse);
    final sendError = http.ClientException(
      'injected send failure',
      request.url,
    );
    await expectLater(
      avail.complete(pass, request, () async => throw sendError),
      throwsA(same(sendError)),
    );
    expect(count('backgroundCheck', reason: 'net'), 1);
    expect(count('backgroundCheck', reason: 'timeout'), 0);
    expect(count('localDb', stage: 'error'), 0);
  });

  test('HTTP 본문 읽기 timeout은 backgroundCheck timeout이고 localDb는 남기지 않는다', () async {
    final avail = CloudAvailability(
      store,
      _url,
      now: () => DateTime.utc(2026, 12, 8, 12),
      random: const FixedRandom(),
    );
    final request = http.Request(
      'POST',
      Uri.parse('$_url/functions/v1/community-ingest-v3/attestation/session'),
    );
    final pass = await avail.admit(request);
    final timeout = TimeoutException('injected body timeout');
    await expectLater(
      avail.complete(
        pass,
        request,
        () async => http.StreamedResponse(
          Stream<List<int>>.error(timeout),
          200,
          request: request,
        ),
      ),
      throwsA(same(timeout)),
    );
    expect(count('backgroundCheck', reason: 'timeout'), 1);
    expect(count('backgroundCheck', reason: 'net'), 0);
    expect(count('localDb', stage: 'error'), 0);
  });
}
