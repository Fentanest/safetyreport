import '../../support/sharing_fixture.dart';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../../support/auth_product_restart_fixture.dart';
import 'auth_fence_fixture.dart';

// Restart/recovery demands ported from the retired v1 FakeNative harness to
// the actual Kotlin control host plus real SQLite. A restart always replaces
// the real OS process on the same host directory (never the host `restart`
// command), followed by a fresh Dart engine/auth session — a real app restart.
// The end obligation keeps its ORIGINAL ticket (nonce/consumer/capability/seq)
// across retries; a null or unknown reply is never an end.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late AuthProductRestartFixture control;
  late CommunityAuthService auth;
  var requests = 0;
  final credential = jsonEncode({
    'user_id': 'A',
    'login_instance': 'A-1',
    'access_token': 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 4102444800,
    'state': 'active',
    'display_name': 'synthetic',
    'connected_at': '2026-10-01T00:00:00Z',
  });
  final storage = FlutterSecureStorage();

  CommunityAuthService freshAuth() => CommunityAuthService(
    storage: storage,
    config: CommunityAuthConfig.validate(
      url: 'https://proj.supabase.test',
      key: 'sb_publishable_test',
    ),
    client: MockClient((_) async {
      requests++;
      return http.Response('', 204);
    }),
  );

  /// Real app restart: the native OS process is replaced on the same ledger
  /// file and the Dart engine/auth session starts fresh.
  Future<void> appRestart() async {
    await control.restartHostProcess();
    OwnershipBroker.resetEngineForTest();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    auth.state.dispose();
    auth = freshAuth();
  }

  setUp(() async {
    bindSelectedSharingFixture();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    await f.store.setMeta(
      'db_incarnation',
      AuthProductRestartFixture.dbUuid,
    );
    await f.store.db.update('auth_authority', {
      'db_incarnation': AuthProductRestartFixture.dbUuid,
    }, where: 'id=1');
    f.fence = AuthCommitFence(
      store: f.store,
      dbUuid: AuthProductRestartFixture.dbUuid,
    );
    control = await AuthProductRestartFixture.create();
    AuthControlWiring.invoker = control.invoke;
    control.calls.clear();
    control.verifiedCalls = 0;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: credential,
    });
    requests = 0;
    auth = freshAuth();
  });
  // 원래 순서(아래 정리 → fixture 검증·DB 닫기 → 폴더 삭제)를 지키고, 아래 정리가
  // 던져도 fixture를 닫고 폴더를 지운다.
  tearDown(
    () => closeFenceAfter(() => f, () async {
      auth.state.dispose();
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthControlWiring.invoker = null;
      await control.dispose();
    }),
  );

  CampaignControlClient statusClient() => CampaignControlClient(
    control.invoke,
    newRequestId: controlV2NewNonce,
  );

  Future<void> connectedAfterRetry() async {
    registerM1fAuthProduct(openStore: () async => f.store);
    await auth.load();
    expect(auth.state.value.phase, CommunityAccountPhase.connected);
    final status = await statusClient().status();
    expect(status.code, 'Ready');
    expect(status.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
  }

  Set<String> endCapabilities() => {
    for (final nonce in control.noncesFor('bootstrapActualEnd'))
      control.staged[nonce]!['capability'] as String,
  };

  Set<Object?> endSeqs() => {
    for (final c
        in control.callsFor('executeRequest', 'bootstrapActualEnd'))
      c['seq'],
  };

  test(
    'restart_bound_db_rebootstraps_installs_and_keeps_session',
    () async {
      final before = await storage.readAll();
      // Same ledger file, new process: Recovering, bound DB kept.
      await appRestart();
      registerM1fAuthProduct(openStore: () async => f.store);
      final restarted = await statusClient().status();
      expect(
        restarted.data['boundDbUuid'],
        AuthProductRestartFixture.dbUuid,
      );
      expect(restarted.code, isNot('Ready'));

      await AuthProductLifecycle.start(readSession: auth.externalAuthSession);
      await auth.load();
      expect(
        auth.state.value.phase,
        CommunityAccountPhase.connected,
        reason:
            'a stored healthy session must not ask for a new login after restart',
      );
      final ready = await statusClient().status();
      expect(ready.code, 'Ready');
      expect(ready.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
      expect(await storage.readAll(), before);
      expect(requests, 0);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'restart_different_incarnation_never_rebinds_session_untouched',
    () async {
      final before = await storage.readAll();
      await f.store.setMeta(
        'db_incarnation',
        '40000000-0000-4000-8000-000000000002',
      );
      await appRestart();
      registerM1fAuthProduct(openStore: () async => f.store);
      await auth.load();
      final status = await statusClient().status();
      expect(
        status.data['boundDbUuid'],
        AuthProductRestartFixture.dbUuid,
        reason: 'native binding is never replaced',
      );
      expect(status.code, 'Recovering');
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(auth.state.value.notice, contains('준비'));
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'restart_repeated_recovers_and_keeps_session',
    () async {
      final before = await storage.readAll();
      registerM1fAuthProduct(openStore: () async => f.store);
      for (var n = 0; n < 3; n++) {
        await appRestart();
        registerM1fAuthProduct(openStore: () async => f.store);
        await auth.load();
        expect(
          auth.state.value.phase,
          CommunityAccountPhase.connected,
          reason: 'restart #$n',
        );
        expect((await statusClient().status()).code, 'Ready');
      }
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
    // Three real host-process restarts (each a new JVM host) — like the other multi-process host tests, the bound is a
    // hang detector, not a speed assertion. The 30 s default was exceeded under verify's concurrent host load.
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'restart_unconfirmed_end_retried_with_same_original_intent',
    () async {
      final before = await storage.readAll();
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      // The new bootstrap cleanup sends its end once (bounded, not a loop).
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd'),
        hasLength(1),
      );
      // The native side still holds the capability: a fresh begin is Busy.
      // The scratch client uses its own broker so the pending lanes are
      // untouched; the probe sends no end and grants nothing.
      final probe = CampaignControlClient(
        control.invoke,
        newRequestId: controlV2NewNonce,
        broker: OwnershipBroker(),
      );
      String? held;
      final heldIntent = probe.request(
        method: 'beginBootstrap',
        payload: const {},
        consumerOwner: controlV2NewNonce(),
        consume: (request, reply) {
          if (reply.code == 'Granted') {
            held = reply.data['capability'] as String?;
          }
          return ControlConsumption.observed;
        },
      );
      expect((await probe.executeRequest(heldIntent)).code, 'Busy');
      expect(held, isNull);
      // The pending end carries the live process epoch (it will be retried
      // as is while the process lives).
      final liveEpoch =
          (await statusClient().status()).data['processEpoch'] as String;
      final oldNonce = control.noncesFor('bootstrapActualEnd').single;
      expect(
        control.staged[oldNonce]!['processEpoch'],
        liveEpoch,
        reason: 'the unconfirmed end belongs to the current process',
      );

      control.failBeforeNative = 0;
      await connectedAfterRetry();
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      // Every send was the SAME original ticket: one nonce, one capability,
      // one native sequence, one process epoch. The identity is never rewritten.
      expect(control.noncesFor('bootstrapActualEnd'), hasLength(1));
      expect(endCapabilities(), hasLength(1));
      expect(endSeqs(), hasLength(1));
      expect(
        control.staged[oldNonce]!['processEpoch'],
        liveEpoch,
        reason: 'the retried end kept its original identity',
      );
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'restart_lost_end_reply_resent_as_same_request',
    () async {
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.failAfterNative = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(
        OwnershipBroker.engine.bootstrapCleanupPending,
        isTrue,
        reason: 'native ended it, but the owner has no confirmation',
      );
      // The retry resolves against the already-accepted native execution.
      await connectedAfterRetry();
      expect(control.noncesFor('bootstrapActualEnd'), hasLength(1));
      expect(
        control.callsFor('resolveRequest', 'bootstrapActualEnd').map(
          (c) => c['disposition'],
        ),
        contains('AcceptedMine'),
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'restart_unconfirmed_end_blocks_new_bootstrap_io',
    () async {
      var opens = 0;
      await appRestart();
      var storeUp = false;
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1 << 30;
      registerM1fAuthProduct(
        openStore: () async {
          opens++;
          return storeUp ? f.store : null;
        },
      );
      await auth.load(); // store fails, end fails once
      final opensAfterFirst = opens;
      for (var n = 0; n < 3; n++) {
        storeUp =
            true; // even with a healthy store: the unconfirmed end blocks new bootstrap I/O
        await auth.load();
        expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      }
      expect(
        opens,
        opensAfterFirst,
        reason: 'no new bootstrap DB I/O while the end is unconfirmed',
      );
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd').length,
        // Exactly 1 (first-load cleanup, single send: auth_control_bootstrap
        // cleanup calls client.execute once) + 3 (one entrance retry each:
        // retryPendingCleanups runs the transport retry first, which throws
        // and aborts the entrance before the broker loop:
        // ownership.dart retryPendingCleanups). No loops, no duplicates.
        4,
        reason: '1 first-load send + 1 per entrance, bounded, never a loop',
      );
      expect(control.noncesFor('bootstrapActualEnd'), hasLength(1));
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      expect(
        OwnershipBroker.engine.pendingCleanups.where(
          (o) => o.kind == OpKind.bootstrap,
        ),
        hasLength(1),
      );
      expect((await statusClient().status()).code, 'Recovering');

      control.failBeforeNative = 0; // transport recovers
      await connectedAfterRetry();
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'restart_unknown_reply_is_not_an_end',
    () async {
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.unknownReply = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load();
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      await connectedAfterRetry();
      // The retry resolves against the already-accepted native execution:
      // the unknown reply never proved anything, the same intent did.
      expect(control.noncesFor('bootstrapActualEnd'), hasLength(1));
      expect(
        control.callsFor('resolveRequest', 'bootstrapActualEnd').map(
          (c) => c['disposition'],
        ),
        contains('AcceptedMine'),
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'restart_concurrent_loads_share_one_end_attempt',
    () async {
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load(); // pending
      control.calls.clear();
      control.delay = const Duration(milliseconds: 30);
      registerM1fAuthProduct(openStore: () async => f.store);
      await Future.wait([auth.load(), auth.load()]);
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd'),
        hasLength(1),
        reason: 'one in-flight end shared by both loads',
      );
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
    },
  );

  test(
    'restart_concurrent_cleanups_share_one_flight',
    () async {
      // One pending bootstrap end, made by actual calls.
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load();
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      control.calls.clear();
      control.failBeforeNative = 0;

      // Two overlapping cleanup runs on the same record share the single
      // in-flight attempt: both callers observe the identical future, and
      // only one end is ever sent.
      final op = OwnershipBroker.engine.pendingCleanups
          .where((o) => o.kind == OpKind.bootstrap)
          .single;
      final first = OwnershipBroker.engine.runBootstrapCleanup(op);
      final second = OwnershipBroker.engine.runBootstrapCleanup(op);
      expect(
        identical(first, second),
        isTrue,
        reason: 'one in-flight end shared by both callers',
      );
      await Future.wait([first, second]);
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd'),
        hasLength(1),
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);

      registerM1fAuthProduct(openStore: () async => f.store);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
    },
  );

  test(
    'restart_late_end_clears_nothing_and_stale_is_rejected',
    () async {
      // Scratch begins need a Recovering native with no held capability.
      await appRestart();
      Future<String?> begin(String consumer) async {
        String? capability;
        final intent = statusClient().request(
          method: 'beginBootstrap',
          payload: const {},
          consumerOwner: consumer,
          consume: (request, reply) {
            if (reply.code == 'Granted') {
              capability = reply.data['capability'] as String?;
            }
            return ControlConsumption.observed;
          },
        );
        final reply = await statusClient().executeRequest(intent);
        expect(reply.code, anyOf(['Granted', 'Busy']));
        return reply.code == 'Granted' ? capability : null;
      }

      Future<String> end(String consumer, String capability) async {
        final intent = statusClient().request(
          method: 'bootstrapActualEnd',
          payload: {'capability': capability},
          consumerOwner: consumer,
          consume: (request, reply) => ControlConsumption.cleanupConfirmed,
        );
        try {
          final raw = await statusClient().transport.execute(intent);
          return raw.code;
        } catch (e) {
          rethrow;
        }
      }

      // A late end for an already-ended capability confirms only its own
      // absence; the newer capability survives. Each end carries its begin's
      // original consumer (a foreign consumer is rejected, never applied).
      final consumerA = controlV2NewNonce();
      final capA = await begin(consumerA);
      expect(capA, isNotNull);
      final capAStr = capA as String;
      // The very same request object re-sent: retired replay, no new native
      // traffic, same confirmation. (A post-retirement native re-send of the
      // same ticket is impossible by construction: each intent owns a fresh
      // nonce — control_v2_transport.dart intent() — and a retired intent
      // replays locally — control_v2_transport.dart _execute retired branch.
      // Native identity is capability+consumer+epochs —
      // CampaignLedger.kt bootstrapActualEnd. The same-consumer, same-
      // capability re-send below covers the native side of this demand.)
      final endIntentA = statusClient().request(
        method: 'bootstrapActualEnd',
        payload: {'capability': capAStr},
        consumerOwner: consumerA,
        consume: (request, reply) => ControlConsumption.cleanupConfirmed,
      );
      expect(
        (await statusClient().executeRequest(endIntentA)).code,
        'Ended',
      );
      final endRpcs = control.calls.length;
      expect(
        (await statusClient().executeRequest(endIntentA)).code,
        'Ended',
      );
      expect(
        control.calls.length,
        endRpcs,
        reason: 'the same request replayed without new native traffic',
      );
      final consumerB = controlV2NewNonce();
      final capB = await begin(consumerB);
      expect(
        capB,
        isNotNull,
        reason: 'a new capability after the confirmed end',
      );
      expect(
        await end(consumerA, capA),
        'Ended',
        reason: 'the old end replays against a gone capability',
      );
      expect(
        await begin(controlV2NewNonce()),
        isNull,
        reason: 'B is still held',
      );
      expect(await end(consumerB, capB!), 'Ended');

      // An old identity is rejected after the process changes, never rewritten.
      // The probe client keeps the pre-restart transport so the ORIGINAL
      // ticket is re-sent as is (post-restart clients use a fresh identity).
      final probe = statusClient();
      final consumerC = controlV2NewNonce();
      final capC = await begin(consumerC);
      expect(capC, isNotNull);
      final staleEnd = probe.request(
        method: 'bootstrapActualEnd',
        payload: {'capability': capC},
        consumerOwner: consumerC,
        consume: (request, reply) => ControlConsumption.cleanupConfirmed,
      );
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1;
      await expectLater(
        probe.executeRequest(staleEnd),
        throwsA(isA<Exception>()),
      );
      control.failBeforeNative = 0;
      await appRestart();
      // A fresh app status first establishes the new native session (as a
      // real startup does); the old ticket is then rejected, never rewritten.
      final status = await statusClient().status();
      expect(status.code, isNot('Ready'));
      expect(status.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
      await expectLater(
        probe.executeRequest(staleEnd),
        throwsA(
          predicate(
            (e) => (e as dynamic).code == 'Stale',
            'Stale for the old identity',
          ),
        ),
      );
      await connectedAfterRetry();
    },
  );

  test(
    'restart_lost_verified_reply_still_confirms_end',
    () async {
      final before = await storage.readAll();
      await appRestart();
      control.calls.clear();
      control.failAfterVerified = 1;
      registerM1fAuthProduct(openStore: () async => f.store);
      await auth.load();
      // Native already verified and went Ready; the owner only saw an error
      // and still ended its capability.
      final status = await statusClient().status();
      expect(status.code, 'Ready');
      expect(status.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
      expect(control.verifiedCalls, 1);
      // The verify commit already consumed the capability natively, so the
      // cleanup re-resolution confirms completion (AcceptedMine) with no end
      // to send. The unverified branch (an end is still owed) is covered by
      // restart_unconfirmed_end_retried_with_same_original_intent.
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd'),
        isEmpty,
        reason: 'nothing left to end after the committed verify',
      );
      expect(
        control.callsFor('resolveRequest', 'bootstrapDbVerified').map(
          (c) => c['disposition'],
        ),
        contains('AcceptedMine'),
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isFalse);
      await connectedAfterRetry();
      expect(
        control.callsFor('stageRequest', 'bootstrapDbVerified'),
        hasLength(1),
        reason: 'no second bootstrap / re-bind: Ready skips it',
      );
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'restart_process_gone_recovers_with_fresh_bootstrap',
    () async {
      // A real unconfirmed end obligation, made by actual calls.
      await appRestart();
      control.failBusiness = 'bootstrapActualEnd';
      control.failBeforeNative = 1;
      registerM1fAuthProduct(openStore: () async => null);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      final oldNonce = control.noncesFor('bootstrapActualEnd').single;
      final oldEpoch =
          (await statusClient().status()).data['processEpoch'] as String;
      final callsBeforeRestart = control.calls.length;

      // The whole app restarts: the real OS process is replaced and the Dart
      // broker/auth session starts fresh with zero pending. Nothing old is
      // re-sent; the native side has already reclaimed the unfinished work.
      await appRestart();
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isFalse);
      final revived = await statusClient().status();
      expect(revived.code, isNot('Ready'));
      expect(revived.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
      expect(revived.data['processEpoch'], isNot(oldEpoch));

      // The new load bootstraps fresh and connects. The old ticket is never
      // re-sent: every post-restart bootstrap RPC carries a new ticket.
      registerM1fAuthProduct(openStore: () async => f.store);
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      final ready = await statusClient().status();
      expect(ready.code, 'Ready');
      expect(ready.data['boundDbUuid'], AuthProductRestartFixture.dbUuid);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      final freshNonces = {
        for (final c in control.calls.skip(callsBeforeRestart))
          if (c['nonce'] is String) c['nonce'] as String,
      };
      expect(freshNonces, isNot(contains(oldNonce)));
      expect(
        control.callsFor('executeRequest', 'bootstrapActualEnd'),
        hasLength(1),
        reason:
            'only the pre-restart end was ever attempted; the native side had already reclaimed the rest',
      );
      expect(requests, 0);
    },
  );

  test(
    'restart_malformed_status_stays_pending_until_healthy',
    () async {
      await appRestart();
      var opens = 0;
      registerM1fAuthProduct(
        openStore: () async {
          opens++;
          return f.store;
        },
      );
      Map<String, Object?> dropEpochs(Map<String, Object?> real) {
        final shaped = Map<String, Object?>.of(real)
          ..remove('ledgerEpoch')
          ..remove('processEpoch')
          ..remove('rootId');
        return shaped;
      }

      final malformed = <Map<String, Object?>? Function(Map<String, Object?>)>[
        (real) => null, // lost reply
        dropEpochs, // epochs missing
        (real) => Map<String, Object?>.of(real)..['processEpoch'] = 7,
        (real) => Map<String, Object?>.of(real)..['processEpoch'] = '',
        (real) => Map<String, Object?>.of(real)
          ..['processEpoch'] = 'not-a-uuid',
        (real) => Map<String, Object?>.of(real)..['code'] = 'Bogus',
      ];
      for (final corrupt in malformed) {
        control.statusReplies.add(corrupt);
        await auth.load();
        expect(
          auth.state.value.phase,
          CommunityAccountPhase.preparing,
          reason: 'malformed status is not process-gone',
        );
      }
      expect(
        opens,
        0,
        reason: 'no new bootstrap DB I/O while status is unconfirmed',
      );
      expect(
        control.callsFor('stageRequest', 'beginBootstrap'),
        isEmpty,
        reason: 'no bootstrap entered on malformed status',
      );

      // A healthy status proceeds and connects.
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect((await statusClient().status()).code, 'Ready');
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(requests, 0);
    },
  );

  test(
    'restart_foreign_engine_end_rejected_and_changes_nothing',
    () async {
      // A Recovering native with one held capability, made by actual calls.
      await appRestart();
      final attach = await statusClient().status();
      expect(attach.code, isNot('Ready'));
      final sessionA =
          ((await control.hostCommand({'op': 'snapshot'}))['currentSession']
              as Map)['sessionId'] as String;
      final consumerA = controlV2NewNonce();

      Future<String?> beginWith(
        CampaignControlClient client,
        String consumer,
      ) async {
        String? capability;
        final intent = client.request(
          method: 'beginBootstrap',
          payload: const {},
          consumerOwner: consumer,
          consume: (request, reply) {
            if (reply.code == 'Granted') {
              capability = reply.data['capability'] as String?;
            }
            return ControlConsumption.observed;
          },
        );
        final reply = await client.executeRequest(intent);
        expect(reply.code, anyOf(['Granted', 'Busy']));
        return reply.code == 'Granted' ? capability : null;
      }

      Future<String> endWith(
        CampaignControlClient client,
        String consumer,
        String capability,
      ) async {
        final intent = client.request(
          method: 'bootstrapActualEnd',
          payload: {'capability': capability},
          consumerOwner: consumer,
          consume: (request, reply) => ControlConsumption.cleanupConfirmed,
        );
        return (await client.executeRequest(intent)).code;
      }

      final capA = await beginWith(statusClient(), consumerA);
      expect(capA, isNotNull);

      // A real second engine session. Its end of the owner's capability is
      // rejected and changes nothing: the capability survives.
      await control.hostCommand({'op': 'new_session', 'kind': 'engine'});
      final foreign = CampaignControlClient(
        control.invoke,
        newRequestId: controlV2NewNonce,
        broker: OwnershipBroker(),
      );
      final foreignEnd = foreign.request(
        method: 'bootstrapActualEnd',
        payload: {'capability': capA},
        consumerOwner: controlV2NewNonce(),
        consume: (request, reply) => ControlConsumption.cleanupConfirmed,
      );
      await expectLater(
        foreign.executeRequest(foreignEnd),
        throwsA(
          predicate(
            (e) => (e as dynamic).code == 'Foreign',
            'a different engine cannot end the current capability',
          ),
        ),
      );
      expect(
        await beginWith(foreign, controlV2NewNonce()),
        isNull,
        reason: 'the capability survived the foreign end',
      );

      // Back on the owning engine, the same-consumer end removes it.
      await control.hostCommand({
        'op': 'use_session',
        'sessionId': sessionA,
      });
      expect(await endWith(statusClient(), consumerA, capA!), 'Ended');
      final consumerB = controlV2NewNonce();
      final capB = await beginWith(statusClient(), consumerB);
      expect(
        capB,
        isNotNull,
        reason: 'a new capability after the confirmed end',
      );
      expect(await endWith(statusClient(), consumerB, capB!), 'Ended');
    },
  );
}
