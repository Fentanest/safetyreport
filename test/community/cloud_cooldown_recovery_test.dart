// 결함 1 회귀 (cloud-retry-brief): 쿨다운 마감 바로 그 순간 포그라운드 게이트와 WorkManager 복구가
// 함께 깨어나면, probe lease 를 못 잡은 쪽은 로컬에서 합성한 503 cloud_cooldown 을 받는다. 수정 전
// `CommunityGate._cloudUnavailable` 은 이 합성 응답도 `ensureCooldown()` 으로 새 쿨다운을 썼다 —
// probe 가 곧 성공해도 그 쪽이 기억한 마감(`at`)과 저장된 마감이 달라져 지우지 못해(107-113 의
// `current == isoUtc(at)` 비교) 회복이 5분+ 늦어졌다. 가짜 시계 + Completer 로 그 경합을 재현한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';
import 'fixed_random.dart';
import 'sharing_fixture.dart' show seedBoundWriterAuthority;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;

  setUp(() async {
    setUpSecureStorage();
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('cloud_recovery_test_');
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

  test('unscoped account status keeps personal access and leaves sending pending', () async {
    const username = 'local-writer';
    const pending = 'pending:11111111-1111-4111-8111-111111111111';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.appMode, 'standalone');
    await prefs.setString(AppPrefsKeys.standaloneUsername, username);
    await store.setMeta('local_dataset_id', 'fixture-local');
    await store.setMeta(statusVerificationKey, pending);
    final cfg = testAuthConfig();
    final auth = BoundWriterAuthFixture();
    final server = FakeAccountServer(
      status: () => {
        ...statusJson(),
        'official_account': {'dataset_key': datasetKeyForOfficialId(username)},
      },
    );
    final gate = CommunityGate(
      config: cfg, auth: auth, store: store, accountClient: server.accountClient(),
      configStatus: () => 'ok', appMode: () => 'standalone',
      checkDataOwner: ownerOk, officialAccountId: () async => username,
    );
    addTearDown(gate.dispose);

    final verdict = await gate.refreshNow();
    expect(server.count('/connections'), 1);
    expect(await AccessBinding.current(
      store, prefs, auth: auth, dbOwner: () async => auth.kakaoId,
      namespace: projectNamespace(cfg.supabaseUrl),
    ), isNotNull);
    expect(verdict.canEnter, isTrue);
    expect(await store.meta(statusVerificationKey), pending);
    expect(prefs.getString(processingIdentityKey), isNull);
    expect((await gate.requireFreshSharing()).canEnter, isFalse);
  });

  test('a stale unknown result closes the previous in-memory permissive verdict', () async {
    const winner = 'confirmed:22222222-2222-4222-8222-222222222222';
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    var race = false;
    final gate = CommunityGate(
      checkDataOwner: ownerOk, config: testAuthConfig(), auth: auth, store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok', appMode: () => 'standalone',
      officialAccountId: () async => 'official',
      mayQuerySharingOverride: () async {
        if (!race) return true;
        // Another engine publishes after this check has captured its attempt.
        await store.setMeta(statusVerificationKey, winner);
        throw StateError('synthetic observation failure');
      },
    );
    addTearDown(gate.dispose);
    expect((await gate.refreshNow()).canEnter, isTrue);
    final context = await store.activeContext();
    expect(context, isNotNull);
    final requests = server.statusCalls;
    race = true;
    final failed = await gate.refreshNow();
    expect(failed.state, 'verification_required');
    expect(gate.canEnter, isFalse);
    expect(server.statusCalls, requests);
    expect(await store.meta(statusVerificationKey), winner);
    expect(await store.activeContext(), context);
  });

  test('upload entry refreshes a 50-second status outside its unit', () async {
    var clock = DateTime.now();
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer();
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
      statusClock: () => clock,
    );
    addTearDown(gate.dispose);
    expect((await gate.refreshNow()).canEnter, isTrue);
    final initial = server.statusCalls;
    clock = clock.add(const Duration(seconds: 50));
    expect((await gate.requireFresh()).canEnter, isTrue);
    expect(server.statusCalls, initial);
    Future<T> write<T>(Future<T> Function(Transaction tx) body) =>
        store.transaction(body);
    await expectLater(
      CloudAvailability.withWriteExecutor(
        write,
        () => gate.uploadFreshness(const Duration(seconds: 35), true),
      ),
      throwsA(isA<AuthFreshSharingRequired>()),
    );
    expect(server.statusCalls, initial);
    expect(
      (await gate.uploadFreshness(const Duration(seconds: 35), true)).canEnter,
      isTrue,
    );
    expect(server.statusCalls, initial + 1);
    final verifiedAt = clock;
    clock = verifiedAt.add(communityGateFreshMaxAge);
    expect((await gate.requireFresh()).canEnter, isTrue);
    clock = clock.add(const Duration(microseconds: 1));
    await expectLater(
      CloudAvailability.withWriteExecutor(write, gate.requireFresh),
      throwsA(isA<AuthFreshSharingRequired>()),
    );
    clock = verifiedAt.subtract(const Duration(seconds: 1));
    await expectLater(
      gate.uploadFreshness(const Duration(seconds: 45), false),
      throwsA(isA<AuthFreshSharingRequired>()),
    );
    clock = verifiedAt;
    for (final pending in [
      'pending:11111111-1111-4111-8111-111111111111',
      statusProbeWait(await store.meta(statusVerificationKey)),
    ]) {
      await store.setMeta(statusVerificationKey, pending);
      await expectLater(
        CloudAvailability.withWriteExecutor(write, gate.requireFresh),
        throwsA(isA<AuthFreshSharingRequired>()),
      );
    }
    expect(server.statusCalls, initial + 1);
  });

  test(
    'V3 cannot refresh inside its write unit after the 60-second fence',
    () async {
      expect(communityGateFreshMaxAge, const Duration(seconds: 60));
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      var calls = 0;
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: testAuthConfig(),
        auth: auth,
        store: store,
        httpClient: MockClient((_) async {
          calls++;
          return http.Response(jsonEncode(statusJson()), 200);
        }),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      addTearDown(gate.dispose);
      Future<T> write<T>(Future<T> Function(Transaction tx) body) =>
          store.transaction(body);
      await expectLater(
        CloudAvailability.withWriteExecutor(write, gate.requireFresh),
        throwsA(isA<AuthFreshSharingRequired>()),
      );
      expect(calls, 0);
    },
  );

  test(
    'upload refresh replays reconnect and rechecks the stored writer',
    () async {
      const username = 'local-writer';
      const connection = '11111111-1111-4111-8111-111111111111';
      final dataset = datasetKeyForOfficialId(username);
      final auth = BoundWriterAuthFixture();
      final writer = {
        'connection_id': connection,
        'writer_epoch': 3,
        'dataset_key': dataset,
      };
      const secure = FlutterSecureStorage();
      await secure.write(
        key: CommunityGate.connectionStorageKey,
        value: jsonEncode(writer),
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, username);
      await store.setMeta('local_dataset_id', 'fixture-local');
      await store.setContext({
        ...writer,
        'contributor_fingerprint': auth.fingerprint,
        'consent_grant_id': 'grant-1',
        'policy_version': '2026-09-28.1',
        'consent_text_sha256': fakePolicyHash,
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      final server = FakeAccountServer(
        status: () => {
          ...statusJson(fingerprint: auth.fingerprint),
          'official_account': {'dataset_key': dataset},
          'connection': {
            ...writer,
            'status': 'active',
            'bound_to_current_session': true,
          },
        },
      );
      var manifestReads = 0;
      final previousManifest = CommunityUploadHooks.refreshServerCompleted;
      CommunityUploadHooks.refreshServerCompleted = () async {
        manifestReads++;
        return true;
      };
      addTearDown(
        () => CommunityUploadHooks.refreshServerCompleted = previousManifest,
      );
      var clock = DateTime.now();
      int? replaceWriterAfterStatus;
      var replacedWriter = false;
      var ownerChecks = 0;
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        secureStorage: secure,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => username,
        checkDataOwner: (_) async {
          final after = replaceWriterAfterStatus;
          if (after != null && server.statusCalls > after && ++ownerChecks == 2) {
            await secure.write(
              key: CommunityGate.connectionStorageKey,
              value: jsonEncode({...writer, 'writer_epoch': 4}),
            );
            replacedWriter = true;
          }
          return 'ok';
        },
        statusClock: () => clock,
      );
      addTearDown(gate.dispose);
      final context = await store.activeContext();
      expect(
        (await gate.uploadFreshness(
          const Duration(seconds: 35),
          true,
        )).canEnter,
        isTrue,
      );
      expect(manifestReads, 0);
      expect(await store.activeContext(), context);

      await prepareReconnectOutbox(
        store,
        fingerprint: auth.fingerprint,
        consentGrantId: 'grant-1',
        stored: {...writer, 'connection_id': 'previous-writer'},
        current: () {},
      );
      expect(await store.meta(reconnectOutboxKey), isNotNull);
      clock = clock.add(const Duration(seconds: 40));
      expect(
        (await gate.uploadFreshness(
          const Duration(seconds: 35),
          true,
        )).canEnter,
        isTrue,
      );
      expect(manifestReads, 1);
      expect(await store.meta(reconnectOutboxKey), isNull);
      expect((await store.activeContext())?['connection_id'], connection);

      // A storage change after the writer check must reach activation.
      replaceWriterAfterStatus = server.statusCalls;
      clock = clock.add(const Duration(seconds: 40));
      await gate.uploadFreshness(const Duration(seconds: 35), true);
      expect(replacedWriter, isTrue);
      expect(manifestReads, 1);
      expect((await store.activeContext())?['writer_epoch'], 4);
    },
  );

  test(
    '마감 직후 합성 cloud_cooldown 응답은 쿨다운을 새로 쓰지 않아, probe 성공과 함께 바로 회복한다',
    () async {
      final cfg = testAuthConfig();
      var clock = DateTime.utc(2026, 10, 7);
      CloudAvailability.shared = CloudAvailability(
        store,
        cfg.supabaseUrl,
        now: () => clock,
        random: const FixedRandom(),
      );

      // 1번째 실패로 첫 쿨다운을 만든다(n=1 → 300초, 지터 없음).
      await CloudAvailability.shared!.failed(statusCode: 503);
      final firstDeadline = await CloudAvailability.shared!.deadline();
      expect(firstDeadline, clock.add(const Duration(seconds: 300)));

      // 마감 시각에 정확히 도달 — 시간 기준으로는 더 이상 "쿨다운 중"이 아니다.
      clock = firstDeadline!;

      // "WorkManager 복구"가 먼저 probe lease 를 잡고 느린 네트워크 요청을 보내는 중이라고 한다.
      final releaseProbe = Completer<void>();
      final probeStarted = Completer<void>();
      final probeClient = CloudHttpClient(
        MockClient((r) async {
          if (!probeStarted.isCompleted) probeStarted.complete();
          await releaseProbe.future;
          return http.Response('{}', 200);
        }),
      );
      final probeFuture = probeClient.get(
        Uri.parse('${cfg.supabaseUrl}/auth/v1/user'),
      );
      // The probe request has actually entered the client; no fixed sleep.
      await probeStarted.future;

      // 거의 같은 순간 포그라운드 게이트가 깨어나 상태를 다시 확인한다 — lease 를 못 잡아
      // 실제 서버에는 묻지도 못하고 로컬에서 합성한 cloud_cooldown(503) 을 받는다.
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      var gateCalls = 0;
      final gateClient = MockClient((r) async {
        gateCalls++;
        return http.Response(jsonEncode(statusJson()), 200);
      });
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        config: cfg,
        auth: auth,
        store: store,
        httpClient: gateClient,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official',
      );
      addTearDown(gate.dispose);

      await store.setContext({
        'connection_id': 'fixture', 'contributor_fingerprint': 'fixture',
        'consent_grant_id': 'fixture',
      });
      await store.setMeta('db_incarnation', 'fixture-bound-db');
      await seedBoundWriterAuthority(store);
      final active = await store.activeContext();
      final logs = <String>[];
      final sink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = logs.add;
      addTearDown(() => RuntimeDiagnostics.sink = sink);
      final state = await gate.refreshNow();
      expect(state.state, 'cloud_unavailable');
      expect(await store.activeContext(), active);
      expect(await hasPendingStatusVerification(store.db), isTrue);
      expect(gateCalls, 0, reason: '합성 cloud_cooldown 이면 실제 서버까지 가면 안 된다');
      final response = logs.where((line) => line.contains('"reason":"status_response"'));
      expect(response, hasLength(1));
      expect(response.single, contains('"actual_http":false'));
      expect(response.single, isNot(contains('http_status')));
      expect(logs, contains(contains('"reason":"status_probe_busy"')));

      // 결함 1 수정 전에는 여기서 ensureCooldown() 이 (지난 마감을 보고) 새 쿨다운을 써서
      // firstDeadline 보다 늦은 마감으로 덮어쓴다 — 이 비교에서 실패한다.
      expect(
        await CloudAvailability.shared!.deadline(),
        firstDeadline,
        reason: '합성 cloud_cooldown 응답은 쿨다운을 새로 쓰면 안 된다',
      );

      // 이제 WorkManager 쪽 probe 가 성공한다.
      releaseProbe.complete();
      await probeFuture;

      // probe 가 기억한 마감과 저장된 마감이 그대로 같으므로 바로 지워져 즉시 회복한다.
      expect(await CloudAvailability.shared!.coolingDown(), isFalse);
      expect(await CloudAvailability.shared!.deadline(), isNull);
    },
  );
}
