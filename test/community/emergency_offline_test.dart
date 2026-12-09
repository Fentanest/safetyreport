import '../support/auth_protocol_adapter.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_client_rules.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'fake_account.dart';
import 'fixed_random.dart';
import 'upload_control_test.dart' as u;

void main() {
  setUp(installAuthProtocolAdapter);
  tearDown(clearAuthProtocolAdapter);
  TestWidgetsFlutterBinding.ensureInitialized();
  late u.Harness h;
  setUp(() async {
    CloudAvailability.shared = null;
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    h = u.Harness();
    await h.open();
  });
  tearDown(() async {
    CloudAvailability.shared = null;
    await h.close();
  });

  for (final code in [429, 503]) {
    test(
      '$code, Retry-After date 600, process restart and repeated requests',
      () async {
        var time = DateTime.utc(2026, 10, 7);
        var calls = 0;
        final raw = MockClient((r) async {
          calls++;
          return http.Response(
            'busy',
            code,
            headers: {
              'retry-after': HttpDate.format(
                time.add(const Duration(seconds: 600)),
              ),
            },
          );
        });
        CloudAvailability.shared = CloudAvailability(
          h.store,
          u.url,
          now: () => time,
          random: const FixedRandom(),
        );
        final client = CloudHttpClient(raw);
        await client.get(Uri.parse('${u.url}/auth/v1/user'));
        final at = await CloudAvailability.shared!.deadline();
        expect(at, time.add(const Duration(seconds: 600)));
        await h.restart();
        CloudAvailability.shared = CloudAvailability(
          h.store,
          u.url,
          now: () => time,
          random: const FixedRandom(),
        );
        await Future.wait(
          List.generate(
            8,
            (_) => client.get(
              Uri.parse('${u.url}/functions/v1/community-account/status'),
            ),
          ),
        );
        expect(calls, 1);
        expect(await CloudAvailability.shared!.deadline(), at);
        time = time.add(const Duration(seconds: 601));
        final blocker = Completer<void>();
        final probeStarted = Completer<void>();
        final probe = CloudHttpClient(
          MockClient((r) async {
            calls++;
            if (!probeStarted.isCompleted) probeStarted.complete();
            await blocker.future;
            return http.Response('{}', 200);
          }),
        );
        final first = probe.get(Uri.parse('${u.url}/auth/v1/user'));
        // The first probe is in flight (its client handler entered) before the rest.
        await probeStarted.future;
        final rest = await Future.wait(
          List.generate(
            5,
            (_) => probe.get(Uri.parse('${u.url}/auth/v1/user')),
          ),
        );
        expect(rest.every((r) => r.statusCode == 503), isTrue);
        blocker.complete();
        await first;
        expect(calls, 2);
        expect(await CloudAvailability.shared!.coolingDown(), isFalse);
      },
    );
  }
  test(
    'ingest snake case, camel case and header share the longest cooldown',
    () async {
      var clock = DateTime.utc(2026, 10, 7);
      var calls = 0;
      CloudAvailability.shared = CloudAvailability(
        h.store,
        u.url,
        now: () => clock,
        random: const FixedRandom(),
      );
      final client = CloudHttpClient(
        MockClient((r) async {
          calls++;
          return http.Response(
            jsonEncode({
              'error': {'retryAfterSeconds': 600, 'retry_after_seconds': 900},
            }),
            503,
            headers: {'retry-after': '450'},
          );
        }),
      );
      await client.post(Uri.parse('${u.url}/functions/v1/community-ingest'));
      expect(
        await CloudAvailability.shared!.deadline(),
        clock.add(const Duration(seconds: 900)),
      );
      await h.restart();
      clock = clock.add(const Duration(seconds: 301));
      CloudAvailability.shared = CloudAvailability(
        h.store,
        u.url,
        now: () => clock,
        random: const FixedRandom(),
      );
      await client.get(Uri.parse('${u.url}/auth/v1/user'));
      await client.get(
        Uri.parse('${u.url}/functions/v1/community-account/status'),
      );
      expect(calls, 1);
    },
  );
  test(
    'local revoke never hides suspension, even after restart or acceptance',
    () async {
      var history = ConsentHistory(h.store);
      await history.event(
        'a',
        'consent_required',
        'local',
        grant: 'g',
        localRevoke: true,
      );
      await history.event(
        'a',
        'suspended',
        'server',
        grant: 'g',
        status: statusJson(contributor: 'suspended'),
      );
      await h.restart();
      history = ConsentHistory(h.store);
      await history.event('a', 'unknown', 'timeout');
      await history.acceptedExplicitly('a');
      await history.event('a', 'consent_required', 'local');
      expect((await history.latest('a'))?['result'], 'suspended');
      await history.event(
        'a',
        'ok',
        'server',
        grant: 'g',
        status: statusJson(),
      );
      expect((await history.latest('a'))?['suspended'], false);
    },
  );
  test(
    'initial active status does not schedule a crawl; real consent transition does',
    () async {
      final history = ConsentHistory(h.store);
      await history.event(
        'a',
        'ok',
        'server',
        grant: 'g',
        status: statusJson(),
      );
      expect(await history.needsCatchup('a', 'g'), false);
      await history.event(
        'a',
        'consent_required',
        'server',
        grant: 'g',
        status: statusJson(consentState: 'revoked'),
      );
      await history.event(
        'a',
        'ok',
        'server',
        grant: 'g2',
        status: statusJson(),
      );
      expect(await history.needsCatchup('a', 'g2'), true);
    },
  );
  test(
    'browser OAuth honors an observed outage but healthy login starts immediately',
    () async {
      var time = DateTime.utc(2026, 10, 7);
      var launches = 0;
      final auth = CommunityAuthService(
        config: testAuthConfig(),
        launcher: (_) async {
          launches++;
          return true;
        },
      );
      CloudAvailability.shared = CloudAvailability(
        h.store,
        testAuthConfig().supabaseUrl,
        now: () => time,
        random: const FixedRandom(),
      );
      expect(await auth.startLogin(), CommunityStartOutcome.launched);
      await CloudAvailability.shared!.failed(statusCode: 503);
      expect(await auth.startLogin(), CommunityStartOutcome.coolingDown);
      expect(launches, 1);
      time = time.add(const Duration(seconds: 301));
      expect(await auth.startLogin(), CommunityStartOutcome.launched);
      expect(launches, 2);
    },
  );
  test(
    'timeout has no durable service wait; plain 429 remains a bounded retry',
    () async {
      final clock = DateTime.utc(2026, 10, 7);
      CloudAvailability.shared = CloudAvailability(
        h.store,
        u.url,
        now: () => clock,
        random: const FixedRandom(),
      );
      final client = CloudHttpClient(
        MockClient((r) async => throw TimeoutException('fixture')),
      );
      await expectLater(
        client.get(Uri.parse('${u.url}/auth/v1/token')),
        throwsA(isA<TimeoutException>()),
      );
      expect(await CloudAvailability.shared!.deadline(), isNull);
      expect(
        classifyAccountResponse(429, 'rate limited', {}).transient,
        isTrue,
      );
    },
  );
  test(
    'secure history: transitions only, unknown does not overwrite; no DB audit',
    () async {
      final history = ConsentHistory(h.store);
      await history.event(
        'a',
        'consent_required',
        'server',
        grant: 'g',
        status: statusJson(consentState: 'none'),
      );
      final before = await const FlutterSecureStorage().read(
        key: ConsentHistory.key('a'),
      );
      await history.event('a', 'unknown', 'timeout');
      await history.event(
        'a',
        'consent_required',
        'server',
        grant: 'g',
        status: statusJson(consentState: 'none'),
      );
      expect(
        await const FlutterSecureStorage().read(key: ConsentHistory.key('a')),
        before,
      );
      await history.event(
        'a',
        'consent_required',
        'local-revoke',
        grant: 'g',
        localRevoke: true,
      );
      await history.event(
        'a',
        'ok',
        'server',
        grant: 'g',
        status: statusJson(),
      );
      expect(await history.uploadBlocked('a', 'g'), isTrue);
      await history.event(
        'a',
        'ok',
        'server',
        grant: 'g2',
        status: statusJson(),
      );
      expect(await history.uploadBlocked('a', 'g2'), isFalse);
      expect(
        await h.store.db.rawQuery(
          "SELECT name FROM sqlite_master WHERE name='consent_events'",
        ),
        isEmpty,
      );
    },
  );
  // 'offline denial collection, restart, reconsent reshare...' 시험은
  // _retained_requirements/emergency_offline_catchup_test.dart.reference로 옮겼다.
  // 요구(재동의 후 미전송분 전송)는 남고 UPLOAD full-sync 커버리지를 기다린다(대기).
  // 'account switch and explicit deletion...' 시험은
  // reshare_account_guard_test.dart로 이식했다(같은 값 0/0).
  for (final denied in ['none', 'revoked']) {
    test('consent $denied then 503 stays locked', () async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      var fail = false;
      final client = CommunityAccountClient(
        supabaseUrl: testAuthConfig().supabaseUrl,
        publishableKey: 'test',
        client: MockClient(
          (r) async => fail
              ? http.Response('busy', 503)
              : http.Response.bytes(
                  utf8.encode(jsonEncode(statusJson(consentState: denied))),
                  200,
                ),
        ),
      );
      final gate = CommunityGate(
        auth: auth,
        store: h.store,
        config: testAuthConfig(),
        accountClient: client,
        appMode: () => 'standalone',
        checkDataOwner: ownerOk,
        officialAccountId: () async => 'official',
      );
      addTearDown(gate.dispose);
      expect((await gate.refreshNow()).canEnter, isFalse);
      expect(gate.canBrowse, isFalse);
      fail = true;
      await gate.refreshNow();
      expect(gate.canBrowse, isFalse);
      expect(gate.canEnter, isFalse);
    });
  }
  test('suspension persists across failed refresh and gate restart', () async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    var fail = false;
    final client = CommunityAccountClient(
      supabaseUrl: testAuthConfig().supabaseUrl,
      publishableKey: 'test',
      client: MockClient(
        (r) async => fail
            ? http.Response('busy', 503)
            : http.Response.bytes(
                utf8.encode(jsonEncode(statusJson(contributor: 'suspended'))),
                200,
              ),
      ),
    );
    CommunityGate make() => CommunityGate(
      auth: auth,
      store: h.store,
      config: testAuthConfig(),
      accountClient: client,
      appMode: () => 'standalone',
      checkDataOwner: ownerOk,
      officialAccountId: () async => 'official',
    );
    final first = make();
    expect((await first.refreshNow()).state, 'suspended');
    expect(
      (await ConsentHistory(h.store).latest('fp-32hex'))?['result'],
      'suspended',
    );
    first.dispose();
    fail = true;
    final restarted = make();
    addTearDown(restarted.dispose);
    await restarted.refreshNow();
    expect(restarted.canBrowse, isFalse);
  });
}
