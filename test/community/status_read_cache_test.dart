import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DateTime clock;
  late StatusReadCache cache;
  setUp(() {
    clock = DateTime.utc(2026, 11, 12);
    cache = StatusReadCache(now: () => clock);
  });

  test(
    'startup/resume and 60 continuous run gates share under 5 status reads/min',
    () async {
      var calls = 0;
      final sink = MockClient((r) async {
        calls++;
        return http.Response(
          jsonEncode(statusJson()),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      CommunityAccountClient account() => CommunityAccountClient(
        supabaseUrl: 'https://example.test',
        publishableKey: 'public',
        client: sink,
        statusReads: cache,
      );
      V3Http v3() => V3Http(
        origin: 'https://example.test',
        publicKey: 'public',
        client: sink,
        token: ({rejected}) async => 'token',
        current: () async => true,
        statusReads: cache,
      );
      for (var second = 0; second < 60; second++) {
        // Foreground startup/resume can read the unbound account as well as
        // the bound connection used by activation, session gates and raw batches.
        await account().status(accessToken: 'token');
        await account().status(
          accessToken: 'token',
          connectionId: 'connection',
        );
        for (var gate = 0; gate < 4; gate++) {
          await v3().post('community-account/status', {
            'protocol': 1,
            'connection_id': 'connection',
          });
        }
        clock = clock.add(const Duration(seconds: 1));
      }
      expect(calls, 4);
    },
  );

  Future<Map<String, Object?>> read(
    Future<Map<String, Object?>> Function() load, {
    String token = 'token',
    String connection = 'connection',
  }) => cache.read(
    origin: 'https://example.test',
    publicKey: 'public',
    token: token,
    connection: connection,
    load: load,
  );

  test('upload refresh uses a live response and cached reads retain their timestamp', () async {
    final requests = <http.Request>[];
    final account = CommunityAccountClient(
      supabaseUrl: 'https://example.test',
      publishableKey: 'public',
      statusReads: cache,
      client: MockClient((request) async {
        requests.add(request);
        clock = clock.add(const Duration(seconds: 2));
        return http.Response(
          jsonEncode(statusJson()),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    DateTime? received;
    Future<void> read({bool bypass = false}) => account.status(
      accessToken: 'token',
      bypassCache: bypass,
      now: () => clock,
      onReceived: (value) => received = value,
    );
    await read();
    final original = received;
    clock = clock.add(const Duration(seconds: 20));
    await read();
    expect(received, original);
    expect(requests, hasLength(1));
    await read(bypass: true);
    expect(requests, hasLength(2));
    expect(requests.last.headers['cache-control'], 'no-cache, no-store');
    expect(received, clock);
    expect(received, isNot(original));
    await read();
    expect(requests, hasLength(3));
    expect(received, clock);
  });

  for (final firstV3 in [false, true]) {
    test(
      'joined 429 keeps each transport error type (V3 first: $firstV3)',
      () async {
        final pending = Completer<http.Response>();
        var calls = 0;
        final sink = MockClient((r) {
          calls++;
          return pending.future;
        });
        final account = CommunityAccountClient(
          supabaseUrl: 'https://error.test',
          publishableKey: 'public',
          client: sink,
          statusReads: cache,
        );
        final api = V3Http(
          origin: 'https://error.test',
          publicKey: 'public',
          client: sink,
          statusReads: cache,
          token: ({rejected}) async => 'token',
          current: () async => true,
        );
        Future<void> accountRead() =>
            account.status(accessToken: 'token').then((_) {});
        Future<void> v3Read() =>
            api.post('community-account/status', {'protocol': 1}).then((_) {});
        final first = firstV3 ? v3Read() : accountRead();
        await Future<void>.delayed(Duration.zero);
        final second = firstV3 ? accountRead() : v3Read();
        final firstCheck = expectLater(
          first,
          throwsA(firstV3 ? isA<V3Failure>() : isA<CommunityAccountError>()),
        );
        final secondCheck = expectLater(
          second,
          throwsA(firstV3 ? isA<CommunityAccountError>() : isA<V3Failure>()),
        );
        pending.complete(
          http.Response(
            jsonEncode({
              'error': {'code': 'rate_limited', 'retryable': true},
            }),
            429,
          ),
        );
        await Future.wait([firstCheck, secondCheck]);
        expect(calls, 1);
      },
    );
  }

  test('parallel clients join actual read and get independent maps', () async {
    final pending = Completer<Map<String, Object?>>();
    var calls = 0;
    Future<Map<String, Object?>> load() {
      calls++;
      return pending.future;
    }

    final first = read(load);
    final second = read(load);
    pending.complete({
      'gate': {'kakao': true},
    });
    final a = await first, b = await second;
    (a['gate'] as Map)['kakao'] = false;
    expect((b['gate'] as Map)['kakao'], true);
    expect(calls, 1);
  });

  test(
    'changes detach in-flight reads; failures and other logins never reuse',
    () async {
      final old = Completer<Map<String, Object?>>();
      final before = read(() => old.future);
      cache.invalidate();
      expect(await read(() async => {'new': true}), {'new': true});
      old.complete({'old': true});
      await before;
      expect(await read(() async => throw StateError('should stay cached')), {
        'new': true,
      });
      var calls = 0;
      Future<Map<String, Object?>> load() async => {'call': ++calls};
      await read(load, token: 'new-login');
      await read(load, connection: 'new-connection');
      expect(calls, 2);
      cache.invalidate();
      await expectLater(
        read(() async => throw StateError('offline')),
        throwsStateError,
      );
      expect(await read(load), {'call': 3});
    },
  );

  test(
    'consent and session changes force immediate HTTP; server control change invalidates',
    () async {
      var statuses = 0;
      final sink = MockClient((r) async {
        if (r.url.path.endsWith('/status')) statuses++;
        return http.Response(
          jsonEncode(statusJson()),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      final api = V3Http(
        origin: 'https://example.test',
        publicKey: 'public',
        client: sink,
        token: ({rejected}) async => 'token',
        current: () async => true,
        statusReads: cache,
      );
      Future<void> status() =>
          api.post('community-account/status', {'protocol': 1}).then((_) {});
      await status();
      await status();
      expect(statuses, 1);
      await api.post('community-ingest-v3/attestation/session', {
        'protocol': 3,
      });
      await status();
      expect(statuses, 2);
      cache.observeControl({
        'account_upload': {'revision': '1'},
      });
      cache.observeControl({
        'account_upload': {'revision': '2'},
      });
      await status();
      expect(statuses, 3);
      final account = CommunityAccountClient(
        supabaseUrl: 'https://example.test',
        publishableKey: 'public',
        client: sink,
        statusReads: cache,
      );
      // Mutation decoding can fail on this synthetic peer; invalidation must still happen.
      try {
        await account.revokeConsent(accessToken: 'token', grantId: 'grant');
      } catch (_) {}
      await status();
      expect(statuses, 4);
    },
  );
}
