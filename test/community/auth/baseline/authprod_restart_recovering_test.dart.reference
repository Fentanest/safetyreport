import '../../support/sharing_fixture.dart';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late CH control;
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

  setUp(() async {
    bindSelectedSharingFixture();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    OwnershipBroker.resetEngineForTest();
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('db_incarnation', 'dbA');
    await f.store.db.update('auth_authority', {
      'db_incarnation': 'dbA',
    }, where: 'id=1');
    f.fence = AuthCommitFence(store: f.store, dbUuid: 'dbA');
    control = await CH.create();
    CampaignSliceWiring.invoker = FakeNative(control).invoke;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: credential,
    });
    requests = 0;
    auth = CommunityAuthService(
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
  });
  tearDown(() async {
    auth.state.dispose();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    CampaignSliceWiring.invoker = null;
    await control.dispose();
    await f.close();
  });

  CampaignControlClient statusClient() => CampaignControlClient(
    FakeNative(control).invoke,
    newRequestId: newUuidV4,
  );

  test(
    'U2: restart with a bound DB (native Recovering) re-bootstraps, installs and keeps the stored session',
    () async {
      final before = await storage.readAll();
      registerM1fAuthProduct(
        openStore: () async {
          return f.store;
        },
      );
      // process death: same ledger file, new process, health=Recovering, boundDbUuid kept
      await control.restart(recoverBoundOnBoot: true);
      CampaignSliceWiring.invoker = FakeNative(control).invoke;
      final st = await statusClient().status();
      expect(st.data['boundDbUuid'], 'dbA');
      expect(st.code, isNot('Ready'));

      await AuthProductLifecycle.start(readSession: auth.externalAuthSession);
      await auth.load();
      expect(
        auth.state.value.phase,
        CommunityAccountPhase.connected,
        reason:
            'a stored healthy session must not ask for a new login after restart',
      );
      expect((await statusClient().status()).code, 'Ready');
      expect((await statusClient().status()).data['boundDbUuid'], 'dbA');
      expect(await storage.readAll(), before);
      expect(requests, 0);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'U2: restart with a DIFFERENT local incarnation never re-binds native; startup shows preparing, session untouched',
    () async {
      final before = await storage.readAll();
      await f.store.setMeta('db_incarnation', 'dbOther');
      registerM1fAuthProduct(openStore: () async => f.store);
      await control.restart(recoverBoundOnBoot: true);
      CampaignSliceWiring.invoker = FakeNative(control).invoke;
      await auth.load();
      final st = await statusClient().status();
      expect(
        st.data['boundDbUuid'],
        'dbA',
        reason: 'native binding is never replaced',
      );
      expect(st.code, 'Recovering');
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(auth.state.value.notice, contains('준비'));
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'U2: repeated restarts keep recovering and keep the session (no re-login request)',
    () async {
      final before = await storage.readAll();
      registerM1fAuthProduct(openStore: () async => f.store);
      for (var n = 0; n < 3; n++) {
        await control.restart(recoverBoundOnBoot: true);
        CampaignSliceWiring.invoker = FakeNative(control).invoke;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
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
  );

  // ---- Astra 41e3c317: the end obligation survives until native CONFIRMS it ------------------------------------
  /// Transport wrapper in front of FakeNative (the Kotlin capability model): fails the end request before it
  /// reaches native, or after native processed it (lost reply), or answers with an unknown shape.
  late _Flaky flaky;

  Future<void> restartWith({bool storeUp = false}) async {
    await control.restart(recoverBoundOnBoot: true);
    flaky = _Flaky(control);
    CampaignSliceWiring.invoker = flaky.invoke;
    registerM1fAuthProduct(openStore: () async => storeUp ? f.store : null);
  }

  Future<void> connectedAfterRetry() async {
    registerM1fAuthProduct(openStore: () async => f.store);
    await auth.load();
    expect(auth.state.value.phase, CommunityAccountPhase.connected);
    expect((await statusClient().status()).code, 'Ready');
    expect((await statusClient().status()).data['boundDbUuid'], 'dbA');
  }

  test(
    'AUTH-REC-P2-A: store fails, end request lost BEFORE native -> pending, retried at the next load (same request) -> connected',
    () async {
      final before = await storage.readAll();
      await restartWith();
      flaky.failBeforeNative = 3; // the first load's bounded attempts all fail
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(
        control.bootstrapCapability,
        isNotNull,
        reason: 'native still holds it: the end is unconfirmed',
      );
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      expect(flaky.endCalls, hasLength(3));

      await connectedAfterRetry(); // same process, store and transport healthy again
      expect(control.bootstrapCapability, isNull);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      // every send was the SAME request: id, capability and original epochs
      expect(flaky.endCalls.map((c) => c['requestId']).toSet(), hasLength(1));
      expect(flaky.endCalls.map((c) => c['capability']).toSet(), hasLength(1));
      expect(
        flaky.endCalls.map((c) => c['processEpoch']).toSet(),
        hasLength(1),
      );
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test(
    'AUTH-REC-P2-A: native ended but the reply was lost -> the same request is re-sent and confirmed',
    () async {
      await restartWith();
      flaky.failAfterNative = 3;
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(control.bootstrapCapability, isNull, reason: 'native did end it');
      expect(
        OwnershipBroker.engine.bootstrapCleanupPending,
        isTrue,
        reason: 'but the owner has no confirmation',
      );
      await connectedAfterRetry();
      expect(flaky.endCalls.map((c) => c['requestId']).toSet(), hasLength(1));
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'AUTH-REC-P2-A: failing longer than one call keeps the obligation; no bootstrap I/O, no admission, no busy loop',
    () async {
      var opens = 0;
      await control.restart(recoverBoundOnBoot: true);
      flaky = _Flaky(control)..failBeforeNative = 1 << 30;
      CampaignSliceWiring.invoker = flaky.invoke;
      var storeUp = false;
      registerM1fAuthProduct(
        openStore: () async {
          opens++;
          return storeUp ? f.store : null;
        },
      );
      await auth.load(); // store fails, end fails 3x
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
        flaky.endCalls.length,
        inInclusiveRange(4, 3 + 3 * 3),
        reason: 'retried at the entrances, bounded, never a loop',
      );
      expect(flaky.endCalls.map((c) => c['requestId']).toSet(), hasLength(1));
      expect(control.bootstrapCapability, isNotNull);
      expect(
        OwnershipBroker.engine.pendingCleanups.where(
          (o) => o.kind == OpKind.bootstrap,
        ),
        hasLength(1),
      );
      expect(await statusClient().status().then((r) => r.code), 'Recovering');

      flaky.failBeforeNative = 0; // transport recovers
      await connectedAfterRetry();
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'AUTH-REC-P2-A: an unknown-shape reply is not an end (ProtocolUnknown stays pending)',
    () async {
      await restartWith();
      flaky.unknownReply = 3;
      await auth.load();
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      expect(
        control.bootstrapCapability,
        isNull,
        reason: 'native ended it, but the owner may not infer that',
      );
      await connectedAfterRetry();
    },
  );

  test(
    'AUTH-REC-P2-A: concurrent loads observe one end attempt (single-flight)',
    () async {
      await restartWith();
      flaky.failBeforeNative = 3;
      await auth.load(); // pending
      flaky.endCalls.clear();
      flaky.delay = const Duration(milliseconds: 30);
      registerM1fAuthProduct(openStore: () async => f.store);
      await Future.wait([auth.load(), auth.load()]);
      expect(
        flaky.endCalls,
        hasLength(1),
        reason: 'one in-flight end shared by both loads',
      );
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
    },
  );

  test(
    'AUTH-REC-P2-A: a late old end can never clear a later capability or run for a new identity',
    () async {
      await restartWith();
      final owner = statusClient();
      await owner.status();
      final a = await owner.beginBootstrap();
      final capA = a.data['capability'] as String;
      final ledgerA = owner.ledgerEpoch!, processA = owner.processEpoch!;
      const rid = '00000000-0000-4000-8000-0000000000aa';
      expect(
        (await owner.bootstrapActualEnd(
          capability: capA,
          requestId: rid,
          ledgerEpoch: ledgerA,
          processEpoch: processA,
        )).code,
        'Ended',
      );
      final b = await owner.beginBootstrap();
      expect(
        b.grant,
        isTrue,
        reason: 'a new capability after the confirmed end',
      );
      // the OLD request arrives again (replay / late): B must survive
      expect(
        (await owner.bootstrapActualEnd(
          capability: capA,
          requestId: rid,
          ledgerEpoch: ledgerA,
          processEpoch: processA,
        )).code,
        'Ended',
      );
      expect(
        (await owner.beginBootstrap()).code,
        'Busy',
        reason: 'B is still held',
      );
      // a different engine cannot end the owner's current capability
      final other = CampaignControlClient(
        FakeNative(control, engineId: 'engine-b').invoke,
        newRequestId: newUuidV4,
      );
      await other.status();
      expect(
        (await other.bootstrapActualEnd(
          capability: b.data['capability'] as String,
          requestId: newUuidV4(),
          ledgerEpoch: other.ledgerEpoch!,
          processEpoch: other.processEpoch!,
        )).code,
        'Ended',
      );
      expect(
        (await owner.beginBootstrap()).code,
        'Busy',
        reason: 'foreign end changed nothing',
      );
      // a process change: the old identity is rejected (Stale), never rewritten
      await control.restart(recoverBoundOnBoot: true);
      await expectLater(
        owner.bootstrapActualEnd(
          capability: capA,
          requestId: newUuidV4(),
          ledgerEpoch: ledgerA,
          processEpoch: processA,
        ),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Stale')),
      );
    },
  );

  test(
    'AUTH-REC-P2-A: after the process changed the old end is confirmed by process-gone (status), identity not rewritten',
    () async {
      await restartWith();
      flaky.failBeforeNative = 3;
      await auth.load(); // pending against the OLD process epoch
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      final oldProcess = flaky.endCalls.first['processEpoch'];
      await control.restart(
        recoverBoundOnBoot: true,
      ); // native process replaced: its capability is gone
      flaky = _Flaky(control);
      CampaignSliceWiring.invoker = flaky.invoke;
      await connectedAfterRetry();
      expect(
        flaky.endCalls.every((c) => c['processEpoch'] == oldProcess),
        isTrue,
        reason: 'the stale identity was re-sent as is, never rewritten',
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'AUTH-REC-P2-A: Stale then a null/malformed/ProtocolUnknown status stays Pending; a valid status + the same original request recovers',
    () async {
      await restartWith();
      flaky.failBeforeNative = 3;
      await auth.load(); // pending against the OLD process epoch
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isTrue);
      final oldProcess = flaky.endCalls.first['processEpoch'];
      final firstRequest = flaky.endCalls.first['requestId'];
      await control.restart(recoverBoundOnBoot: true); // end now answers Stale
      // the pending cleanup keeps the transport it was created with (flaky): inject through that same one
      const goodUuid = '30000000-0000-4000-8000-000000000003';
      final malformed = <Object?>[
        null, // lost / null reply -> ProtocolUnknown
        <Object?, Object?>{'code': 'Ready', 'grant': false}, // epochs missing
        <Object?, Object?>{
          'code': 'Ready',
          'grant': false,
          'processEpoch': 7,
          'ledgerEpoch': goodUuid,
        }, // wrong type
        <Object?, Object?>{
          'code': 'Ready',
          'grant': false,
          'processEpoch': '',
          'ledgerEpoch': goodUuid,
        }, // empty id
        <Object?, Object?>{
          'code': 'Ready',
          'grant': false,
          'processEpoch': 'not-a-uuid',
          'ledgerEpoch': goodUuid,
        },
        <Object?, Object?>{
          'code': 'Bogus',
          'grant': false,
          'processEpoch': goodUuid,
          'ledgerEpoch': goodUuid,
        }, // unknown code
      ];
      for (final reply in malformed) {
        flaky.statusReplies.add(reply);
        registerM1fAuthProduct(openStore: () async => f.store);
        await auth.load();
        expect(
          OwnershipBroker.engine.bootstrapCleanupPending,
          isTrue,
          reason: 'malformed status $reply is not process-gone',
        );
        expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      }
      // a healthy status: the very same original request is re-sent, Stale again, and the valid new epoch confirms it
      await connectedAfterRetry();
      expect(flaky.endCalls.map((c) => c['requestId']).toSet(), {firstRequest});
      expect(
        flaky.endCalls.every((c) => c['processEpoch'] == oldProcess),
        isTrue,
      );
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    },
  );

  test(
    'AUTH-REC-P2-A: bootstrapDbVerified succeeded but its reply was lost -> end confirmed, next load connected, binding preserved',
    () async {
      final before = await storage.readAll();
      await control.restart(recoverBoundOnBoot: true);
      flaky = _Flaky(control)..failAfterVerified = 1;
      CampaignSliceWiring.invoker = flaky.invoke;
      registerM1fAuthProduct(openStore: () async => f.store);
      await auth.load();
      // native already verified and went Ready; the owner only saw an error and still ended its capability
      expect((await statusClient().status()).code, 'Ready');
      expect((await statusClient().status()).data['boundDbUuid'], 'dbA');
      expect(flaky.verifiedCalls, 1);
      expect(
        flaky.endCalls,
        hasLength(1),
        reason: 'the failed owner still confirmed the end of its capability',
      );
      expect(control.bootstrapCapability, isNull);
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(OwnershipBroker.engine.bootstrapCleanupPending, isFalse);
      await connectedAfterRetry();
      expect(
        flaky.verifiedCalls,
        1,
        reason: 'no second bootstrap / re-bind: Ready skips it',
      );
      expect(await storage.readAll(), before);
      expect(requests, 0);
    },
  );

  test('D124 caller tags: business-unit entries and slices are told apart in SR_U2 lines', () async {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    List<Map<String, Object?>> parsed() => [
      for (final l in lines)
        (jsonDecode(l.substring('SR_U2 '.length)) as Map).cast<String, Object?>(),
    ];
    // (1) auth install (a business unit): tagged auth_business / install
    registerM1fAuthProduct(openStore: () async => f.store);
    await control.restart(recoverBoundOnBoot: true);
    CampaignSliceWiring.invoker = FakeNative(control).invoke;
    await auth.load();
    final units = parsed().where((r) => r['event'] == 'channel' && r['method'] == 'reserveUnit').toList();
    expect(units, isNotEmpty);
    expect(units.every((r) => r['caller'] == 'auth_business' && r['trigger'] == 'install'), isTrue);
    final calls = units.where((r) => r['stage'] == 'call').toList();
    expect(calls.map((r) => r['run']).toSet(), hasLength(calls.length), reason: 'each business entry is its own run number');
    // (2) a slice from the foreground trigger: tagged slice / foreground, never auth_business
    lines.clear();
    final wasEnabled = CampaignSliceWiring.enabled;
    CampaignSliceWiring.enabled = true;
    addTearDown(() => CampaignSliceWiring.enabled = wasEnabled);
    await CampaignSliceWiring.runSliceFromTrigger(f.store, 'foreground');
    final slice = parsed().where((r) => r['event'] == 'channel').toList();
    expect(slice, isNotEmpty);
    expect(slice.every((r) => r['caller'] == 'slice' && r['trigger'] == 'foreground'), isTrue);
    expect(slice.map((r) => r['run']).toSet(), hasLength(1), reason: 'one slice = one run number');
  });
}

class _Flaky {
  _Flaky(this.control);
  final CH control;
  int failBeforeNative = 0,
      failAfterNative = 0,
      unknownReply = 0,
      failAfterVerified = 0,
      verifiedCalls = 0;
  final statusReplies = <Object?>[];
  Duration? delay;
  final endCalls = <Map<String, Object?>>[];
  Future<Map<Object?, Object?>?> invoke(
    String m,
    Map<String, Object?> a,
  ) async {
    final native = FakeNative(control);
    if (m == 'status' && statusReplies.isNotEmpty) {
      return statusReplies.removeAt(0) as Map<Object?, Object?>?;
    }
    if (m == 'bootstrapDbVerified') {
      verifiedCalls++;
      final r = await native.invoke(m, a);
      if (failAfterVerified > 0) {
        failAfterVerified--;
        throw PlatformException(
          code: 'Unavailable',
        ); // native committed Ready, the reply is lost
      }
      return r;
    }
    if (m != 'bootstrapActualEnd') return native.invoke(m, a);
    endCalls.add({...a});
    if (delay != null) await Future<void>.delayed(delay!);
    if (failBeforeNative > 0) {
      failBeforeNative--;
      throw PlatformException(code: 'Unavailable');
    }
    final r = await native.invoke(m, a);
    if (failAfterNative > 0) {
      failAfterNative--;
      throw PlatformException(code: 'Unavailable');
    }
    if (unknownReply > 0) {
      unknownReply--;
      return null;
    }
    return r;
  }
}
