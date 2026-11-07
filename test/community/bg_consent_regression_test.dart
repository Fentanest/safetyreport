import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'fixed_random.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_policy.dart';

import 'uploader_test.dart' as u;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    store = await u.openStore();
  });
  tearDown(() async {
    CloudAvailability.shared = null;
    await u.closeStore(store);
  });

  test(
    'local grace includes day seven, rejects missing/future/expired success',
    () {
      const last = 1000;
      expect(offlineGrace(last, last + 7 * 24 * 3600, true), true);
      expect(offlineGrace(last, last + 7 * 24 * 3600 + 0.001, true), false);
      expect(offlineGrace(last, last - 1, true), false);
      expect(offlineGrace(null, last, true), false);
      expect(offlineGrace(last, last + 1, false), false);
    },
  );

  test(
    'upgrade cannot invent a fresh successful check for an undated history',
    () async {
      final history = ConsentHistory(store);
      await history.storage.write(
        key: ConsentHistory.key('fp1'),
        value: jsonEncode({
          'result': 'ok',
          'consent_state': 'active',
          'grant_id': 'grant',
          'transitions': [],
        }),
      );
      await history.seedLastG1('fp1', 'member', 'ds1');
      expect(
        ConsentHistory.graceValid(
          await history.latest('fp1'),
          'member',
          'ds1',
          DateTime.now(),
        ),
        false,
      );
    },
  );

  for (final failure in ['http500', 'network', 'timeout']) {
    test('$failure never creates a persistent service wait', () async {
      final availability = CloudAvailability(store, 'https://example.test');
      CloudAvailability.shared = availability;
      final client = CloudHttpClient(
        MockClient((_) async {
          if (failure == 'network') throw http.ClientException('synthetic');
          if (failure == 'timeout') throw TimeoutException('synthetic');
          return http.Response('{}', 500);
        }),
      );
      try {
        await client.get(
          Uri.parse(
            'https://example.test/functions/v1/community-account/status',
          ),
        );
      } catch (_) {}
      expect(await availability.coolingDown(), false);
      expect(await availability.consecutiveFailures(), 0);
    });
  }
  for (final status in [429, 503]) {
    test('server $status with no hint has a bounded shared fallback', () async {
      final clock = DateTime.utc(2026, 11, 8);
      final availability = CloudAvailability(
        store,
        'https://example.test',
        now: () => clock,
        random: const FixedRandom(),
      );
      CloudAvailability.shared = availability;
      var requests = 0;
      final client = CloudHttpClient(
        MockClient((_) async {
          requests++;
          return http.Response('{}', status);
        }),
      );
      await client.get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      expect(
        await availability.deadline(),
        clock.add(const Duration(seconds: 300)),
      );
      await client.get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      expect(requests, 1);
      expect(
        await availability.consecutiveFailures(),
        1,
        reason: 'synthetic cooldown is not a new server failure',
      );
    });
  }

  test(
    'HTTP-date Retry-After uses server Date, despite local clock skew',
    () async {
      final clock = DateTime.utc(2026, 11, 8);
      final server = clock.subtract(const Duration(hours: 2));
      final availability = CloudAvailability(
        store,
        'https://example.test',
        now: () => clock,
        random: const FixedRandom(),
      );
      CloudAvailability.shared = availability;
      final client = CloudHttpClient(
        MockClient(
          (_) async => http.Response(
            '{}',
            503,
            headers: {
              'date': HttpDate.format(server),
              'retry-after': HttpDate.format(
                server.add(const Duration(seconds: 5000)),
              ),
            },
          ),
        ),
      );
      await client.get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      expect(
        await availability.deadline(),
        clock.add(const Duration(seconds: 5000)),
      );
    },
  );

  test(
    'an unclassified old transport hold cannot suppress the first foreground probe',
    () async {
      final availability = CloudAvailability(store, 'https://example.test');
      await store.setMeta(
        availability.key,
        DateTime.now().add(const Duration(days: 1)).toIso8601String(),
      );
      await store.setMeta('${availability.key}:failures', '9');
      CloudAvailability.shared = availability;
      var requests = 0;
      await CloudHttpClient(
        MockClient((_) async {
          requests++;
          return http.Response('{}', 200);
        }),
      ).get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      expect(requests, 1);
      expect(await availability.consecutiveFailures(), 0);
      expect(await availability.coolingDown(), false);
    },
  );

  test(
    'all isolates share a status probe lease even without a previous cooldown',
    () async {
      final availability = CloudAvailability(store, 'https://example.test');
      CloudAvailability.shared = availability;
      final release = Completer<void>();
      var requests = 0;
      final client = CloudHttpClient(
        MockClient((_) async {
          requests++;
          await release.future;
          return http.Response('{}', 200);
        }),
      );
      final first = client.get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      while (requests == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      final second = await client.get(
        Uri.parse('https://example.test/functions/v1/community-account/status'),
      );
      expect(second.statusCode, 503);
      expect(requests, 1);
      expect(await availability.consecutiveFailures(), 0);
      expect(await availability.coolingDown(), false);
      release.complete();
      expect((await first).statusCode, 200);
    },
  );

  test(
    'an older successful probe cannot clear a newer, longer server wait',
    () async {
      var clock = DateTime.utc(2026, 11, 8);
      final availability = CloudAvailability(
        store,
        'https://example.test',
        now: () => clock,
        random: const FixedRandom(),
      );
      await availability.failed(statusCode: 503);
      clock = clock.add(const Duration(seconds: 301));
      CloudAvailability.shared = availability;
      final release = Completer<void>();
      var entered = false;
      final future =
          CloudHttpClient(
            MockClient((_) async {
              entered = true;
              await release.future;
              return http.Response('{}', 200);
            }),
          ).get(
            Uri.parse(
              'https://example.test/functions/v1/community-account/status',
            ),
          );
      while (!entered) {
        await Future<void>.delayed(Duration.zero);
      }
      await availability.failed(statusCode: 503, retryAfterSeconds: 5000);
      release.complete();
      await future;
      expect(
        await availability.deadline(),
        clock.add(const Duration(seconds: 5000)),
      );
      expect(await availability.consecutiveFailures(), 2);
    },
  );
}
