// OPTLINK-CONTROL-INT14: the 14 `dart_native` contract cases run by the real
// Dart product transport against the actual Kotlin JSON-lines host.
//
// Explicit invocation, after the Kotlin owner builds the host:
// SR_CONTROL_V2_HOST=/absolute/launcher flutter test <this file>
//
// Rules (see .team/briefs/OPTLINK-CONTROL-INT14-muse.md):
// - Expected values come from contracts/campaign-control-v2/golden-transitions.json
//   and are asserted ONLY on the Dart side. The host receives action/args only.
// - Dart drives real public product APIs (ControlV2Transport typed v2 intents).
//   No fake gateway, no fake session, no weakened assertions.
// - Cases that cannot run at this baseline are markTestSkipped as
//   NOT_IMPLEMENTED/NOT_RUN with the missing piece named. Skips never count as PASS.
// - Capability/ticket/nonce/session material is never printed or logged.
//
// Without SR_CONTROL_V2_HOST the host-backed cases report NOT_RUN (skip) instead
// of failing, so a plain `flutter test` run stays green.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/worker_finish.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/gate/gate_state.dart';

import '../../support/control_v2_int14_harness.dart';
import '../../support/fixture_first_bind.dart';
import '../../support/sharing_fixture.dart';

const _consumer = '30000000-0000-4000-8000-000000000001';
const _database = '30000000-0000-4000-8000-000000000002';

/// case21 shared kit: real host bootstrap + real file store with the sharing
/// context UPLOAD's writer requires + real native business units. The held
/// HTTP legs are gated MockClients (the fake server); everything else —
/// writer, fence, native control, SQLite — is the real product path.
final class _Case21Kit {
  late CommunityStore store;
  late Directory directory;
  late CampaignControlClient client;
  late OwnershipBroker broker;
  late SharingStatusService sharing;
  ExternalAuthSession? session = const ExternalAuthSession(
    ownerId: 'A',
    loginInstance: 'A-1',
    usable: true,
  );
  Future<ExternalAuthSession?> readSession() async => session;
  Future<void> put(Transaction tx, String key) =>
      tx.insert('probe', {'k': key, 'v': '1'});
  Future<List<String>> get keys async =>
      (await store.db.query('probe')).map((r) => r['k'] as String).toList();

  Future<void> open(ControlV2Invoker invoke) async {
    sqfliteFfiInit();
    bindSelectedSharingFixture();
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
      AuthCommitFence.requireOutsideSql();
      if (call.method == 'authLockSessionAcquire') return true;
      if (call.method == 'authLockSessionRelease') return null;
      throw MissingPluginException();
    });
    broker = OwnershipBroker();
    client = CampaignControlClient(
      invoke,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    directory = await Directory.systemTemp.createTemp('int14-21-');
    store = await CommunityStore.open(
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
      scopeRoot: '${directory.path}/creation-scope',
    );
    try {
      final bootstrapped = await AuthControlBootstrap(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
        firstBind: FixtureFirstBind(),
        bootstrapDb: () async {
          await store.setMeta('db_incarnation', _database);
          return _database;
        },
      ).run(endCapabilityOnFailure: true);
      expect(bootstrapped.status, ControlBootstrapStatus.ran);
      await store.setMeta('local_dataset_id', 'local');
      await store.setContext({
        'dataset_key': 'dataset',
        'consent_grant_id': 'grant',
        'connection_id': 'connection',
        'writer_epoch': 1,
        'contributor_fingerprint': sha256
            .convert(utf8.encode('sr-community-account|v1|A'))
            .toString()
            .substring(0, 32),
      });
      await store.db.execute(AuthCommitFence.schema);
      await store.db.execute(
        'CREATE TABLE probe(k TEXT PRIMARY KEY,v TEXT)',
      );
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': _database,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'A',
        'login_instance': 'A-1',
      });
      sharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
      );
      AuthCommitFenceBindings.businessUnits = M1fAuthBusinessUnits(
        client: client,
        newId: controlV2NewNonce,
        broker: broker,
      );
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> close() async {
    AuthCommitFenceBindings.businessUnits = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    AuthControlSharing.unbind();
    if (store.db.isOpen) await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
  }

  Future<T> run<T>(Future<T> Function(NormalV3Writer) body) =>
      NormalV3Writer.run(
        store: store,
        sharing: sharing,
        owner: 'A',
        readSession: readSession,
        body: body,
      );

  Future<void> heldHttp(
    Completer<void> entered,
    Completer<void> release,
  ) async {
    final client = MockClient((_) async {
      entered.complete();
      await release.future;
      return http.Response('{}', 200);
    });
    try {
      await client.post(Uri.parse('https://example.invalid/held-http'));
    } finally {
      client.close();
    }
  }

  /// Signals when the real account protection starts, then delegates to it.
  AuthTransitionProtectionPort drainOf(Completer<void> entered) =>
      _Case21Drain(
        M1fAuthProtection(client: client, broker: broker),
        entered,
      );
}

final class _Case21Drain implements AuthTransitionProtectionPort {
  _Case21Drain(this.inner, this.entered);
  final M1fAuthProtection inner;
  final Completer<void> entered;
  @override
  Future<T> runOwnedSource<T>(Future<T> Function() body) =>
      inner.broker.runOwnedSource(body);
  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) {
    if (!entered.isCompleted) entered.complete();
    return inner.enterProtection(dbUuid, kind, requestId);
  }
  @override
  Future<T> runActual<T>(AuthProtectedGrant grant, Future<T> Function() start) =>
      inner.runActual(grant, start);
  @override
  Future<void> actualProtectedEnd(AuthProtectedGrant grant) =>
      inner.actualProtectedEnd(grant);
  @override
  Future<void> releaseBarrier(AuthProtectedGrant grant) =>
      inner.releaseBarrier(grant);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Creation-scope file reads (record + SQL receipt v2) open through the
  // global factory. Point it at ffi like the other creation-scope host
  // tests do; every store open in this file still passes its factory
  // explicitly.
  databaseFactory = databaseFactoryFfi;

  late Int14Host host;
  late ControlV2Transport transport;
  late Int14WireLog wire;

  Future<void> withHost(
    Future<void> Function() body,
  ) async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      // NOTE: markTestSkipped does not abort the body here — return explicitly.
      markTestSkipped(
        'NOT_RUN: SR_CONTROL_V2_HOST가 실제 Kotlin v2 launcher를 가리켜야 함',
      );
      return;
    }
    host = await Int14Host.boot();
    wire = Int14WireLog();
    transport = ControlV2Transport(
      wire.wrap(host.process.invoke),
      newNonce: controlV2NewNonce,
    );
    try {
      await body();
    } finally {
      await host.close();
    }
  }

  ControlRequestIntent req(
    String method,
    Map<String, Object?> payload, {
    ControlV2Reducer? consume,
  }) => transport.intent(
    method: method,
    payload: payload,
    consumerOwner: _consumer,
    consume: consume ?? (_, _) => ControlConsumption.metadataRegistered,
  );

  Future<String> bootstrap() async {
    String? capability;
    await transport.execute(
      req(
        'beginBootstrap',
        {},
        consume: (_, result) {
          expect(result.code, 'Granted');
          capability = result.data['capability'] as String;
          return ControlConsumption.bootstrapOwned;
        },
      ),
    );
    await transport.execute(
      req('bootstrapDbVerified', {
        'capability': capability,
        'dbUuid': _database,
      }, consume: (_, result) {
        expect(result.code, 'Ready');
        return ControlConsumption.cleanupConfirmed;
      }),
    );
    return capability!;
  }

  Future<(String, int)> acquireHeldBarrier(String owner) async {
    String? barrier;
    int? generation;
    await transport.execute(
      req('acquireStop', {'ownerId': owner, 'ttlMs': 60000},
          consume: (_, result) {
        expect(result.code, 'Held');
        barrier = result.data['barrierId'] as String;
        generation = result.data['generation'] as int;
        return ControlConsumption.metadataRegistered;
      }),
    );
    await transport.execute(
      req('drain', {
        'barrierId': barrier,
        'ownerId': owner,
        'generation': generation,
      }, consume: (_, result) {
        expect(result.code, 'Drained');
        return ControlConsumption.metadataRegistered;
      }),
    );
    return (barrier!, generation!);
  }

  Future<int> settleAccepted() async =>
      Int14Host.laneCursors(await host.snapshot(), 'settle')['acceptedThrough']!;

  // Golden 15: unselected phone. CONTROL-side reading of the five golden
  // entrances — every entrance that could touch sharing is driven through a
  // real product gate, plus one real personal unit through the personal
  // admission gate (personal work needs no sharing). Mapping (explicit):
  //   startup → AuthProductLifecycle.ensureInstalled (real M1f bootstrap reg)
  //   resume → AuthProductLifecycle.start
  //   personal_notification → SyncOperationAdmission.runPersonal (personal gate)
  //   old_shared_work → legacy shared worker finish attempt (real worker path)
  //   personal_secure_reset → scope re-install after reset + gate re-check
  // Full notification/worker-dispatch app entries need app channels and are
  // out of this harness; the gates they must pass are all exercised here.
  test(
    'case15 unselected_phone_all_three_native_gates',
    () async {
      await withHost(() async {
        int14GoldenExpects(15);
        sqfliteFfiInit();
        SharedPreferences.setMockInitialValues({});
        var opens = 0;
        var serverQueries = 0;
        final nativeCalls = <String>[];
        AuthControlWiring.invoker = (method, args) async {
          nativeCalls.add(method);
          return host.process.invoke(method, args);
        };
        final directory = await Directory.systemTemp.createTemp('int14-w15-');
        CommunityStore? store;
        CommunityStore? personalStore;
        const channel =
            MethodChannel('com.fentanest.mysafetyreport/community_work');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        Future<void> installUnselectedScope() async {
          await installSharingScope(
            store: store,
            requireFreshSharing: () async {
              serverQueries++;
              throw StateError('must_not_query_server');
            },
            dbOwner: () async => null,
            sessionFingerprint: () async => null,
          );
          final sharing = SharingScope.service!;
          AuthControlSharing.bind(
            service: sharing,
            mayQueryServer: sharing.mayQueryServer,
            isSharingActive: sharing.isSharingActive,
          );
        }

        try {
          OwnershipBroker.resetEngineForTest();
          store = await CommunityStore.open(
            path: '${directory.path}/community.db',
            factory: databaseFactoryFfi,
            scopeRoot: '${directory.path}/creation-scope',
          );
          await installUnselectedScope();
          registerM1fAuthProduct(
            openStore: () async {
              opens++;
              throw StateError('must_not_open');
            },
          );
          bool sharingNotAllowed(Object e) =>
              e is AuthFenceWait && e.code == 'sharing_not_allowed';
          // 1. startup. 2. resume.
          await expectLater(
            AuthProductLifecycle.ensureInstalled(),
            throwsA(predicate(sharingNotAllowed)),
          );
          await expectLater(
            AuthProductLifecycle.start(readSession: () async => null),
            throwsA(predicate(sharingNotAllowed)),
          );
          expect(opens, 0, reason: 'golden bootstrapCount: 0');
          expect(nativeCalls, isEmpty);
          expect(AuthCommitFenceBindings.sessionTransitions, isNull);
          // 3. personal_notification: one real personal unit, no sharing.
          personalStore = await CommunityStore.open(
            path: '${directory.path}/personal.db',
            factory: databaseFactoryFfi,
            scopeRoot: '${directory.path}/creation-scope',
          );
          await personalStore.db.execute(
            'CREATE TABLE personal_probe(k TEXT PRIMARY KEY)',
          );
          final personalResult = await SyncOperationAdmission.runPersonal(
            () async {
              await personalStore!.db.insert('personal_probe', {'k': 'p1'});
              return 'done';
            },
            'busy',
            openStore: () async => personalStore!,
          );
          expect(personalResult, 'done');
          expect(
            await personalStore.db.query('personal_probe'),
            hasLength(1),
            reason: 'golden personalWorkCompleted: 1',
          );
          // 4. old_shared_work: a legacy finish attempt on the unselected
          // broker completes only as UNUSED (same as case28) — no owned work
          // exists to complete, no root is created, nothing attaches.
          var finishes = 0;
          final packets = <Map<String, Object?>>[];
          messenger.setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'finish') {
              finishes++;
              packets.add(Map<String, Object?>.from(call.arguments as Map));
            }
            return host.process.command({
              'op': 'worker.${call.method}',
              if (call.arguments != null) 'args': call.arguments,
            });
          });
          final workerBroker = OwnershipBroker();
          await host.process.command({
            'op': 'new_session',
            'kind': 'worker',
            'task': 'community-upload-wake-v3',
          });
          workerBroker.observeWorkerReady(
            (await channel.invokeMapMethod<String, Object?>('ready'))!,
          );
          final worker = workerBroker.bindWorkerSession(WorkerMode.legacy)!;
          expect(
            await sendWorkerFinish(
              channel,
              worker,
              const OwnedDispatchOutcome('executed'),
              broker: workerBroker,
            ),
            OwnedWorkerFinishState.sent,
          );
          expect(finishes, 1);
          expect(
            (packets.single['completion'] as Map)['control'],
            'unused',
          );
          expect(
            Int14Host.intField(await host.snapshot(), 'rootCount'),
            -1,
            reason: 'no root created for unselected work',
          );
          // 5. personal_secure_reset: fresh scope, gates still closed.
          SharingScope.resetForTest();
          AuthControlSharing.unbind();
          await installUnselectedScope();
          await expectLater(
            AuthProductLifecycle.ensureInstalled(),
            throwsA(predicate(sharingNotAllowed)),
          );
          expect(opens, 0, reason: 'golden bootstrapCount: 0');
          // End-state projections.
          expect(serverQueries, 0, reason: 'golden http206Count: 0');
          final snap = await host.snapshot();
          expect(snap['rows'], isNull,
              reason: 'golden nativeAttachDbRows: 0');
          expect(
            host.process.directory.listSync().whereType<File>().where(
                  (f) => f.path.endsWith('.db'),
                ),
            isEmpty,
            reason: 'golden nativeAttachDbRows: 0',
          );
          expect(
            nativeCalls,
            isEmpty,
            reason: 'golden sharedWorkScheduled: 0 (no shared worker work)',
          );
        } finally {
          messenger.setMockMethodCallHandler(channel, null);
          AuthControlSharing.unbind();
          SharingScope.resetForTest();
          AuthCommitFenceBindings.productBootstrap = null;
          AuthCommitFenceBindings.businessUnits = null;
          AuthCommitFenceBindings.sessionTransitions = null;
          AuthControlWiring.invoker = null;
          OwnershipBroker.resetEngineForTest();
          if (store != null && store.db.isOpen) {
            await CommunityStore.closeForTest(store.path);
          }
          if (personalStore != null && personalStore.db.isOpen) {
            await CommunityStore.closeForTest(personalStore.path);
          }
          await directory.delete(recursive: true);
        }
      });
    },
  );

  // Golden 16: selected phone without active consent. Preparation installs
  // (authPreparationCount 1) on may-query alone; the business and normal
  // entries refuse without active sharing; one server check runs with no
  // recursion and schedules nothing.
  test(
    'case16 auth_preparation_does_not_require_active_consent',
    () async {
      await withHost(() async {
        int14GoldenExpects(16);
        sqfliteFfiInit();
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.sharingSelected: true,
        });
        var opens = 0;
        var freshCalls = 0;
        var recursion = 0;
        var depth = 0;
        final nativeCalls = <String>[];
        AuthControlWiring.invoker = (method, args) async {
          nativeCalls.add(method);
          return host.process.invoke(method, args);
        };
        final directory = await Directory.systemTemp.createTemp('int14-w16-');
        CommunityStore? store;
        try {
          OwnershipBroker.resetEngineForTest();
          store = await CommunityStore.open(
            path: '${directory.path}/community.db',
            factory: databaseFactoryFfi,
            scopeRoot: '${directory.path}/creation-scope',
          );
          // The first open already pinned the genesis D into the creation
          // record + receipt (CREATION-SCOPE §3). Bind with that D: the
          // file-based first bind refuses anything else (db_mismatch).
          final dbUuid = await AuthControlWiring.ensureDbIncarnation(store);
          await store.db.execute(AuthCommitFence.schema);
          await store.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': dbUuid,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'A',
            'login_instance': 'A-1',
          });
          await installSharingScope(
            store: store,
            requireFreshSharing: () async {
              freshCalls++;
              depth++;
              if (depth > 1) recursion++;
              try {
                await Future<void>.delayed(Duration.zero);
                return const GateState(
                  state: 'consent_required',
                  canEnter: false,
                );
              } finally {
                depth--;
              }
            },
            dbOwner: () async => null,
            sessionFingerprint: () async => null,
          );
          final sharing = SharingScope.service!;
          AuthControlSharing.bind(
            service: sharing,
            mayQueryServer: sharing.mayQueryServer,
            isSharingActive: sharing.isSharingActive,
          );
          registerM1fAuthProduct(
            openStore: () async {
              opens++;
              return store!;
            },
          );
          await AuthProductLifecycle.ensureInstalled();
          expect(opens, 1, reason: 'golden authPreparationCount: 1');
          expect(
            freshCalls,
            0,
            reason: 'preparation must not query the server',
          );
          expect(AuthCommitFenceBindings.sessionTransitions, isNotNull);
          // The shared business entry refuses without active sharing.
          var bodies = 0;
          await expectLater(
            AuthCommitFenceBindings.businessUnits!.withUnit(
              dbUuid,
              (_) async {
                bodies++;
              },
            ),
            throwsA(
              predicate(
                (Object e) =>
                    e is AuthFenceWait && e.code == 'sharing_not_allowed',
              ),
            ),
          );
          expect(bodies, 0, reason: 'golden sharedBusinessCount: 0');
          // Each gate evaluates the server decision at most once: the
          // business refusal above queried once, preparation queried zero
          // times (asserted above).
          expect(freshCalls, 1);
          // The normal writer entry refuses the same way.
          var normalBodies = 0;
          await expectLater(
            NormalV3Writer.run(
              store: store,
              sharing: sharing,
              owner: 'A',
              readSession: () async => null,
              body: (_) async {
                normalBodies++;
              },
            ),
            throwsA(
              predicate(
                (Object e) =>
                    e is V3Failure && e.code == 'sharing_not_allowed',
              ),
            ),
          );
          expect(normalBodies, 0, reason: 'golden normalJsonCount: 0');
          // Explicit server checks, one evaluation each, no recursion,
          // still inactive, nothing scheduled.
          final decision = await sharing.check();
          expect(decision.server, SharingServerDecision.denied);
          expect(freshCalls, 3);
          expect(recursion, 0, reason: 'golden serverCheckRecursion: 0');
          expect(await sharing.isSharingActive(), isFalse);
          expect(freshCalls, 4);
          expect(recursion, 0, reason: 'golden serverCheckRecursion: 0');
          expect(
            nativeCalls.where(
              (m) => m == 'finishOwnedScope' || m == 'worker.finish',
            ),
            isEmpty,
            reason: 'golden sharedWorkScheduled: 0',
          );
        } finally {
          AuthControlSharing.unbind();
          SharingScope.resetForTest();
          AuthCommitFenceBindings.productBootstrap = null;
          AuthCommitFenceBindings.businessUnits = null;
          AuthCommitFenceBindings.sessionTransitions = null;
          AuthControlWiring.invoker = null;
          OwnershipBroker.resetEngineForTest();
          if (store != null && store.db.isOpen) {
            await CommunityStore.closeForTest(store.path);
          }
          await directory.delete(recursive: true);
        }
      });
    },
  );

  test('case17 release_stop_reply_loss_retains_original_cleanup', () async {
    await withHost(() async {
      int14GoldenExpects(17);
    await bootstrap();
    final (barrier, generation) = await acquireHeldBarrier('int14-case17');
    final before = await settleAccepted();
    const owner = 'int14-case17';

    final release = req('releaseStop', {
      'barrierId': barrier,
      'ownerId': owner,
      'generation': generation,
    }, consume: (_, _) => ControlConsumption.cleanupConfirmed);
    // The lane sequence (and request id) is issued by the first attempt even
    // when its reply is lost afterwards.
    expect(release.requestId, isNull);

    // Real delivery loss AFTER the native commit.
    host.process.dropReply = 'executeRequest';
    await expectLater(transport.execute(release), throwsStateError);
    expect(host.process.dropReply, isNull,
        reason: 'one-shot drop must be consumed');
    final firstRequestId = release.requestId;
    expect(firstRequestId, isNotNull);

    // Retry is the SAME logical intent: no new request id is minted.
    await transport.execute(release);
    expect(release.retired, isTrue);
    expect(release.requestId, firstRequestId,
        reason: 'golden newIntentOnRetry: 0');

    // Exactly one native release execution (golden releaseLogicalRequestCount: 1).
    expect(await settleAccepted(), before + 1);
    // No leftover barrier, receipts, heads or bodies (barrier/bodyCount: 0).
    int14ExpectNoLeftoverWork(await host.counts());
    // No pending Dart intent (pendingCleanupCount: 0).
    expect(transport.pendingCount, 0);
    });
  });

  test('case18 release_stop_failure_is_pending_not_swallowed', () async {
    await withHost(() async {
      int14GoldenExpects(18);
    await bootstrap();
    final (barrier, generation) = await acquireHeldBarrier('int14-case18');
    final before = await settleAccepted();
    const owner = 'int14-case18';

    // Arm a real storage rollback on the next releaseStop receipt.
    final armed = await host.process.command({
      'op': 'inject_tx_failure',
      'businessMethod': 'releaseStop',
      'point': 'before_receipt',
    });
    expect(armed['ok'], true);

    final release = req('releaseStop', {
      'barrierId': barrier,
      'ownerId': owner,
      'generation': generation,
    }, consume: (_, _) => ControlConsumption.cleanupConfirmed);

    // The failure surfaces as an error — it is not swallowed into a release.
    await expectLater(
      transport.execute(release),
      throwsA(isA<ControlV2NativeError>()),
    );
    final firstRequestId = release.requestId;
    expect(firstRequestId, isNotNull);
    expect(release.retired, isFalse,
        reason: 'failed release stays pending, not confirmed');

    // Pending, not collected, not falsely released (golden mid-step expects).
    expect(transport.pendingCount, 1);
    expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
        reason: 'golden rootGcCount: 0');
    await transport.execute(
      req('drain', {
        'barrierId': barrier,
        'ownerId': owner,
        'generation': generation,
      }, consume: (_, result) {
        expect(result.code, 'Drained',
            reason: 'golden falseReleasedCount: 0 — barrier still held');
        return ControlConsumption.metadataRegistered;
      }),
    );

    // Retry is the SAME logical intent; the one-shot rollback is consumed.
    await transport.execute(release);
    expect(release.retired, isTrue);
    expect(release.requestId, firstRequestId,
        reason: 'golden newIntentOnRetry: 0');
    // Exactly one native release execution for this logical request
    // (golden releaseLogicalRequestCount: 1): the failed attempt rolled back
    // and the retry committed once. The wire reply shape of the retry
    // (replay-suppressed grant) is a transport detail; native lane truth is
    // the accepted cursor, which must advance by exactly one.
    expect(await settleAccepted(), before + 1);
    int14ExpectNoLeftoverWork(await host.counts());
    expect(transport.pendingCount, 0,
        reason: 'golden pendingCleanupCount: 0 after retry');
    });
  });

  // Golden contract: 11112 cycles x 9 retained auth-write controls = 100008
  // completed controls bound to 11112 actual SQL commits. One retained cycle
  // is the real product path M1fAuthBusinessUnits.withUnit ->
  // beginWrite/enterWrite/actualTxnEnd + one committed SQL row.
  // Full scale (~3h at ~1s/cycle) runs by default; a reduced count is ONLY
  // mechanism evidence via --dart-define=INT14_SOAK_CYCLES=<n> and is reported
  // as NOT_RUN, never as PASS.
  test(
    'case12 auth_write_100008_controls_bound_to_real_sql',
    // Wall-clock bound only: shared-machine contention dominates the
    // per-cycle cost. Asserts are unchanged; a timeout is never a pass.
    timeout: const Timeout(Duration(hours: 8)),
    () async {
      await withHost(() async {
        final golden = int14GoldenExpects(12);
        final step = (golden['steps'] as List).single as Map;
        final want = (step['expect'] as Map).cast<String, Object?>();
        const fullCycles = 11112;
        const cycles = int.fromEnvironment(
          'INT14_SOAK_CYCLES',
          defaultValue: fullCycles,
        );
        final isFull = cycles == fullCycles;

        sqfliteFfiInit();
        bindSelectedSharingFixture();
        final broker = OwnershipBroker();
        final client = CampaignControlClient(
          wire.wrap(host.process.invoke),
          newRequestId: controlV2NewNonce,
          broker: broker,
        );
        final directory = await Directory.systemTemp.createTemp(
          'int14-soak-',
        );
        CommunityStore? store;
        try {
          final bootstrapped = await AuthControlBootstrap(
            client: client,
            broker: broker,
            newId: controlV2NewNonce,
            firstBind: FixtureFirstBind(),
            bootstrapDb: () async {
              store ??= await CommunityStore.open(
                path: '${directory.path}/community.db',
                factory: databaseFactoryFfi,
                scopeRoot: '${directory.path}/creation-scope',
              );
              await store!.setMeta('db_incarnation', _database);
              return _database;
            },
          ).run(endCapabilityOnFailure: true);
          expect(bootstrapped.status, ControlBootstrapStatus.ran);
          await store!.db.execute(AuthCommitFence.schema);
          await store!.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
          await store!.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': _database,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'A',
            'login_instance': 'A-1',
          });

          final units = M1fAuthBusinessUnits(
            client: client,
            newId: controlV2NewNonce,
            broker: broker,
          );
          final stagedBefore = wire.methods
              .where((m) => m == 'stageRequest')
              .length;
          final attemptsBefore = wire.executeAttemptsByRequestId.values.fold(
            0,
            (a, b) => a + b,
          );
          for (var i = 0; i < cycles; i++) {
            await units.withUnit(_database, (execution) async {
              final fence = AuthCommitFence(store: store!, dbUuid: _database);
              final ticket = await fence.captureTicket(
                readSession: () async => const ExternalAuthSession(
                  ownerId: 'A',
                  loginInstance: 'A-1',
                  usable: true,
                ),
                execution: execution,
              );
              await fence.withAuthWrite(
                ticket: ticket,
                action: (tx, _) async {
                  await tx.insert('probe', {'k': 'cycle-$i'});
                },
              );
            });
          }

          // One actual SQL commit per cycle (golden actualSqlCommits).
          final rows = await store!.db.query('probe');
          expect(rows.length, cycles);
          // Exactly 9 completed native executions per soak cycle, each
          // request id issued and executed exactly once (golden
          // completedControlResults = 9 * cycles; full: 100008).
          // Bootstrap intents are excluded via the pre-loop baseline.
          final attempts = wire.executeAttemptsByRequestId;
          expect(
            attempts.values.fold(0, (a, b) => a + b) - attemptsBefore,
            9 * cycles,
          );
          expect(
            wire.methods.where((m) => m == 'stageRequest').length -
                stagedBefore,
            9 * cycles,
            reason: 'one stage per completed execution, no retry re-stage',
          );
          for (final entry in attempts.entries) {
            expect(entry.value, 1,
                reason: 'request ${entry.key} executed exactly once');
          }
          // No pending or leftover work (golden receipt/head/participant/
          // permit/barrier/evaluation counts 0).
          expect(client.transport.pendingCount, 0);
          expect(broker.pendingCleanups, isEmpty);
        int14ExpectNoLeftoverWork(await host.counts());
          final counts = await host.counts();
          expect(counts['evaluation_event'], 0);
          // One root, created once, generation unchanged, two producers
          // (golden rootCount/rootCreationCount/rootGenerationChangedCount/
          // producerRowCount).
          final snap = await host.snapshot();
          expect(Int14Host.intField(snap, 'rootCount'), 1);
          expect(counts['request_producer'], 2);
          expect(
            (snap['controlBinding'] as Map)['generation'],
            1,
            reason: 'golden rootGenerationChangedCount: 0',
          );
          // No owned-completion notice exists yet (golden completionNoticeCount
          // 0): the collector API is not in this baseline.
          expect(snap['scopeClosed'], false);

          if (!isFull) {
            markTestSkipped(
              'NOT_RUN: 축소 $cycles/$fullCycles-cycle — 메커니즘 확인, 전체 soak 미실행',
            );
            return;
          }
          expect(cycles, fullCycles);
          expect(want['completedControlResults'], 100008);
          expect(want['actualSqlCommits'], 11112);
        } finally {
          if (store != null) await CommunityStore.closeForTest(store!.path);
          await directory.delete(recursive: true);
          AuthControlSharing.unbind();
        }
      });
    },
  );

  /// Product-level selected-engine setup shared by the owned-lifecycle
  /// skeletons: real AuthControlBootstrap + real file SQLite store + real
  /// authority row. Returns the open resources; the caller closes them.
  /// preparation only — no case verdict is claimed from it.
  ///
  /// With [enrollStore], the store file is opened inside the broker's related
  /// scope so the owned collector's related close actually governs it (case
  /// 26). Otherwise the store stays unenrolled and survives collection.
  Future<({
    CampaignControlClient client,
    OwnershipBroker broker,
    CommunityStore store,
    Directory directory,
  })>
  productSetUp({bool enrollStore = false}) async {
    sqfliteFfiInit();
    bindSelectedSharingFixture();
    final broker = OwnershipBroker();
    final client = CampaignControlClient(
      wire.wrap(host.process.invoke),
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    final directory = await Directory.systemTemp.createTemp('int14-rt-');
    Future<CommunityStore> openStore() => CommunityStore.open(
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
      scopeRoot: '${directory.path}/creation-scope',
    );
    var store = enrollStore
        ? await broker.runRelatedActual(openStore)
        : await openStore();
    try {
      final bootstrapped = await AuthControlBootstrap(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
        firstBind: FixtureFirstBind(),
        bootstrapDb: () async {
          await store.setMeta('db_incarnation', _database);
          return _database;
        },
      ).run(endCapabilityOnFailure: true);
      expect(bootstrapped.status, ControlBootstrapStatus.ran);
      await store.db.execute(AuthCommitFence.schema);
      await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': _database,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'A',
        'login_instance': 'A-1',
      });
    } catch (_) {
      if (store.db.isOpen) await CommunityStore.closeForTest(store.path);
      await directory.delete(recursive: true);
      AuthControlSharing.unbind();
      rethrow;
    }
    return (client: client, broker: broker, store: store, directory: directory);
  }

  Future<void> productTearDown(CommunityStore store, Directory directory) async {
    if (store.db.isOpen) await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
    AuthControlSharing.unbind();
  }

  /// One real retained auth-write cycle on the given product client/broker.
  Future<void> writeOnce(
    CampaignControlClient client,
    OwnershipBroker broker,
    CommunityStore store,
    String key,
  ) async {
    await M1fAuthBusinessUnits(
      client: client,
      newId: controlV2NewNonce,
      broker: broker,
    ).withUnit(_database, (execution) async {
      final fence = AuthCommitFence(store: store, dbUuid: _database);
      final ticket = await fence.captureTicket(
        readSession: () async => const ExternalAuthSession(
          ownerId: 'A',
          loginInstance: 'A-1',
          usable: true,
        ),
        execution: execution,
      );
      await fence.withAuthWrite(
        ticket: ticket,
        action: (tx, _) async {
          await tx.insert('probe', {'k': key});
        },
      );
    });
  }

  test('case22 closed_root_never_reopens_for_late_callback', () async {
    await withHost(() async {
      int14GoldenExpects(22);
      final setup = await productSetUp();
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c22');
        final binding = setup.broker.nativeCompletionBinding;
        expect(binding, isNotNull);
        final result = await setup.broker.prepareOwnedCompletion(binding);
        expect(result.state, OwnedCompletionState.ready, reason: result.reason);
        final proof = result.proof!;
        await setup.client.transport.finishOwnedScope(proof);
        // The owned scope is closed and the root is gone (rootGc).
        var snap = await host.snapshot();
        expect(snap['scopeClosed'], isTrue);
        expect(Int14Host.intField(snap, 'rootCount'), 0);
        // A late ordinary start is rejected before any grant (freshGrant 0):
        // the sealed transport admits no new work-lane intent.
        expect(
          () => setup.client.transport.intent(
            method: 'enterOrCoalesceDriver',
            payload: {'dbUuid': _database},
            consumerOwner: _consumer,
            consume: (_, _) => ControlConsumption.metadataRegistered,
          ),
          throwsA(isA<ControlV2Wait>()),
        );
        // A late ordinary observation is rejected too — and re-observing the
        // native state cannot recreate the closed root (rootRecreated 0,
        // body 0: no successful business ran after close).
        await expectLater(
          setup.client.status(),
          throwsA(isA<ControlError>()),
        );
        snap = await host.snapshot();
        expect(Int14Host.intField(snap, 'rootCount'), 0,
            reason: 'golden rootRecreatedCount: 0');
        int14ExpectNoLeftoverWork(await host.counts());
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case24 owned_worker_session_then_real_completion_source', () async {
    await withHost(() async {
      int14GoldenExpects(24);
      sqfliteFfiInit();
      bindSelectedSharingFixture();
      final broker = OwnershipBroker();
      final client = CampaignControlClient(
        wire.wrap(host.process.invoke),
        newRequestId: controlV2NewNonce,
        broker: broker,
      );
      var finishes = 0;
      final packets = <Map<String, Object?>>[];
      const channel =
          MethodChannel('com.fentanest.mysafetyreport/community_work');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'finish') {
          finishes++;
          packets.add(Map<String, Object?>.from(call.arguments as Map));
        }
        return host.process.command({
          'op': 'worker.${call.method}',
          if (call.arguments != null) 'args': call.arguments,
        });
      });
      final directory = await Directory.systemTemp.createTemp('int14-w24-');
      CommunityStore? store;
      try {
        await host.process.command({
          'op': 'new_session',
          'kind': 'worker',
          'task': 'community-upload-wake-v3',
        });
        broker.observeWorkerReady(
          (await channel.invokeMapMethod<String, Object?>('ready'))!,
        );
        expect(broker.nativeCompletionBinding, isNotNull);
        expect((await host.snapshot())['rows'], isNull,
            reason: 'controlGetCount 0: ready initialized no SQLite');
        final worker = broker.bindWorkerSession(WorkerMode.legacy);
        expect(worker, isNotNull);
        final session = worker!;
        store = await CommunityStore.open(
          path: '${directory.path}/community.db',
          factory: databaseFactoryFfi,
          scopeRoot: '${directory.path}/creation-scope',
        );
        await store.db.execute(AuthCommitFence.schema);
        await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
        await store.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': _database,
          'auth_generation': 1,
          'phase': 'stable',
          'owner_id': 'A',
          'login_instance': 'A-1',
        });
        final bootstrapped = await AuthControlBootstrap(
          client: client,
          broker: broker,
          newId: controlV2NewNonce,
          firstBind: FixtureFirstBind(),
          bootstrapDb: () async {
            await store!.setMeta('db_incarnation', _database);
            return _database;
          },
        ).run(endCapabilityOnFailure: true);
        expect(bootstrapped.status, ControlBootstrapStatus.ran);
        await writeOnce(client, broker, store, 'w24');
        // The production sole encoder: worker ready re-observation, the
        // original source/collector, finishOwnedScope ACK and the exact
        // workerFinish packet to the real host worker facade.
        final result = await sendWorkerFinish(
          channel,
          session,
          const OwnedDispatchOutcome('executed'),
          broker: broker,
        );
        expect(result, OwnedWorkerFinishState.sent);
        expect(session.finishSent, isTrue);
        expect(packets, hasLength(1));
        expect(packets.single.containsKey('resourcesEnded'), isFalse);
        expect((packets.single['completion'] as Map)['control'], 'closed');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootGcCount: 1');
        // A second finish reuses the exact packet: one lifecycle.
        expect(
          await sendWorkerFinish(
            channel,
            worker,
            const OwnedDispatchOutcome('executed'),
            broker: broker,
          ),
          OwnedWorkerFinishState.sent,
        );
        expect(finishes, 1, reason: 'golden completionIdChangedOnRetry: 0');
        // The production disposal entrypoint over the same broker: a second
        // caller gets the identical operation, and done completes on actual
        // closure (same proof packet reused through the transport cache).
        final disposal = beginOwnedControlDisposal(broker: broker);
        expect(
          identical(beginOwnedControlDisposal(broker: broker), disposal),
          isTrue,
          reason: 'one disposal operation per broker',
        );
        final ended = await disposal.done;
        expect(ended.complete, isTrue);
        expect(ended.proof, isNotNull);
        expect(
          disposal.status.value.stage,
          OwnedControlDisposalStage.complete,
        );
        // The real engine destroy and the WM work result belong to the
        // production worker teardown — golden engineDestroyCount/workResultCount
        // need a real engine, which this harness has not. Sole encoder·rootGc·
        // 동일 패킷 재시도·reply tuple·disposal done은 실측.
        markTestSkipped(
          'NOT_IMPLEMENTED: production worker/engine teardown — '
          'engineDestroyCount/workResultCount 미관측 (실기기 필요)',
        );
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        if (store != null && store.db.isOpen) {
          await CommunityStore.closeForTest(store.path);
        }
        await directory.delete(recursive: true);
        AuthControlSharing.unbind();
      }
    });
  });

  test('case26 related_close_failure_never_mints_completion', () async {
    await withHost(() async {
      int14GoldenExpects(26);
      // The store is opened inside the broker's related scope so the owned
      // collector's related close genuinely governs it.
      final setup = await productSetUp(enrollStore: true);
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c26');
        // Hold a live independent transaction: the related close really
        // throws (busy original manager resource) instead of minting.
        final gate = Completer<void>();
        var entered = false;
        final held = setup.store.db.transaction((txn) async {
          entered = true;
          await txn.rawInsert('INSERT INTO probe(k) VALUES(?)', ['held']);
          await gate.future;
        });
        while (!entered) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // The legacy void helper really runs (and really swallows its own
        // close failure by design); it mints no proof.
        var voidCalled = false;
        var closeThrew = false;
        await finishWorkerAfterDbClose(
          () async {
            voidCalled = true;
          },
          closeDatabase: () async {
            closeThrew = true;
            throw StateError('int14-real-related-close-failure');
          },
        );
        expect(voidCalled, isTrue, reason: 'golden voidFinishCalled: true');
        expect(closeThrew, isTrue);
        // Collecting now finds the related close unconfirmed: no proof, no
        // finish call, no GC (golden mid-step expects).
        final pending = await setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        expect(pending.state, OwnedCompletionState.pending);
        expect(pending.proof, isNull,
            reason: 'golden proofAvailable: false');
        expect(pending.reason, 'related_close_pending');
        expect(
          wire.methods.where((m) => m == 'finishOwnedScope'),
          isEmpty,
          reason: 'golden finishOwnedScopeCallCount: 0',
        );
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
            reason: 'golden rootGcCount: 0');
        // Confirm the actual related close, then collection mints the proof
        // and the owned scope closes (golden final step).
        gate.complete();
        await held;
        final ready = await setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        expect(ready.state, OwnedCompletionState.ready, reason: ready.reason);
        expect(ready.proof, isNotNull,
            reason: 'golden proofAvailable: true');
        await setup.client.transport.finishOwnedScope(ready.proof!);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootGcCount: 1');
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case27 owned_completion_reply_loss_is_one_lifecycle', () async {
    await withHost(() async {
      int14GoldenExpects(27);
      final setup = await productSetUp();
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c27');
        final binding = setup.broker.nativeCompletionBinding;
        expect(binding, isNotNull);
        final result = await setup.broker.prepareOwnedCompletion(binding);
        expect(result.state, OwnedCompletionState.ready, reason: result.reason);
        final proof = result.proof!;
        // The first finish reply is really lost after the native commit.
        host.process.dropReply = 'finishOwnedScope';
        await expectLater(
          setup.client.transport.finishOwnedScope(proof),
          throwsStateError,
        );
        expect(host.process.dropReply, isNull,
            reason: 'one-shot drop must be consumed');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'native committed the close before the reply was lost');
        // Retrying the same sealed proof reuses the one lifecycle: the
        // native cache returns the identical completion (no new GC, no
        // recreated root, no extra body).
        final again = await setup.broker.prepareOwnedCompletion(binding);
        expect(identical(again.proof, proof), isTrue);
        final ack = await setup.client.transport.finishOwnedScope(proof);
        expect(ack.completionId, proof.completionId,
            reason: 'golden completionIdChangedOnRetry: 0');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootGcCount: 1, rootRecreatedCount: 0');
        int14ExpectNoLeftoverWork(await host.counts());
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case28 never_attached_worker_has_zero_control_calls', () async {
    await withHost(() async {
      int14GoldenExpects(28);
      sqfliteFfiInit();
      bindSelectedSharingFixture();
      // No broker transport is created on purpose: the unused path must
      // prove non-use without any v2 ledger call at all.
      final broker = OwnershipBroker();
      var finishes = 0;
      final packets = <Map<String, Object?>>[];
      const channel =
          MethodChannel('com.fentanest.mysafetyreport/community_work');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'finish') {
          finishes++;
          packets.add(Map<String, Object?>.from(call.arguments as Map));
        }
        return host.process.command({
          'op': 'worker.${call.method}',
          if (call.arguments != null) 'args': call.arguments,
        });
      });
      try {
        await host.process.command({
          'op': 'new_session',
          'kind': 'worker',
          'task': 'community-upload-wake-v3',
        });
        broker.observeWorkerReady(
          (await channel.invokeMapMethod<String, Object?>('ready'))!,
        );
        final worker = broker.bindWorkerSession(WorkerMode.legacy);
        expect(worker, isNotNull);
        final session = worker!;
        // The production sole encoder proves the unused scope and sends the
        // exact unused packet without any v2 ledger call.
        final result = await sendWorkerFinish(
          channel,
          session,
          const OwnedDispatchOutcome('not_eligible'),
          broker: broker,
        );
        expect(result, OwnedWorkerFinishState.sent);
        expect(session.finishSent, isTrue);
        expect(packets, hasLength(1));
        expect(packets.single.containsKey('resourcesEnded'), isFalse);
        expect(
          (packets.single['completion'] as Map)['control'],
          'unused',
        );
        expect(wire.methods, isEmpty, reason: 'golden controlRpcCount: 0');
        // Ready performed no get/attach and created no control rows, no
        // roots, no database file (golden controlGet/rootRows 0).
        final snap = await host.snapshot();
        expect(snap['rows'], isNull, reason: 'golden controlGetCount: 0');
        expect(Int14Host.intField(snap, 'rootCount'), -1,
            reason: 'golden rootRowsCreated: 0');
        expect(
          host.process.directory.listSync().whereType<File>().where(
                (f) => f.path.endsWith('.db'),
              ),
          isEmpty,
          reason: 'no SQLite file was ever created',
        );
        // The production single-attempt helper over the same broker+worker:
        // the unused scope completes with its unused proof and still issues
        // no v2 call.
        final closed = await closeOwnedControlBeforeEngineDisposal(
          broker: broker,
          worker: session,
        );
        expect(closed.complete, isTrue);
        expect(closed.proof?.unused, isTrue);
        expect(wire.methods, isEmpty, reason: 'golden controlRpcCount: 0');
        // A second finish sends nothing new: the unused completion is one
        // lifecycle. Engine destroy belongs to the production worker
        // teardown — golden engineDestroyCount needs a real engine, which
        // this harness has not (sole encoder·control 0 계열·unused reply tuple·
        // 단일 시도 helper complete는 실측).
        expect(
          await sendWorkerFinish(
            channel,
            worker,
            const OwnedDispatchOutcome('not_eligible'),
            broker: broker,
          ),
          OwnedWorkerFinishState.sent,
        );
        expect(finishes, 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: production worker/engine teardown — '
          'engineDestroyCount 미관측 (실기기 필요)',
        );
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        AuthControlSharing.unbind();
      }
    });
  });

  test('case29 completion_barrier_orders_late_native_and_finalizer', () async {
    await withHost(() async {
      int14GoldenExpects(29);
      final setup = await productSetUp();
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c29');
        // Hold accepted native work and its related actual: a second real
        // unit whose body stays open behind a gate (reserved driver, running
        // unit, granted permit all live). Collection must wait (rootGc 0).
        final gate = Completer<void>();
        final inOpenTransaction = Completer<void>();
        var bodyRan = false;
        final held = M1fAuthBusinessUnits(
          client: setup.client,
          newId: controlV2NewNonce,
          broker: setup.broker,
        ).withUnit(_database, (execution) async {
          final fence = AuthCommitFence(store: setup.store, dbUuid: _database);
          final ticket = await fence.captureTicket(
            readSession: () async => const ExternalAuthSession(
              ownerId: 'A',
              loginInstance: 'A-1',
              usable: true,
            ),
            execution: execution,
          );
          await fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) async {
              await tx.insert('probe', {'k': 'c29-held'});
              // The unit's permit is entered and its transaction is open.
              inOpenTransaction.complete();
              // Hold the commit (and the open unit/permit/driver) while the
              // collection attempt runs. Settle-lane closes stay admissible
              // after the attempt seals work-lane admission.
              await gate.future;
            },
          );
          bodyRan = true;
        });
        // Let the unit reach its open transaction (signal, not a fixed delay: under load a 2 s wait sealed
        // work-lane admission before the unit entered its permit, and the product rightly refused the late
        // enterWrite with AuthFenceWait(permit_not_owned)). If the body fails first, surface that failure.
        await Future.any([inOpenTransaction.future, held]);
        expect(inOpenTransaction.isCompleted, isTrue, reason: 'held unit reached its open transaction');
        final blocked = setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        await expectLater(
          blocked.timeout(const Duration(seconds: 10)),
          throwsA(isA<TimeoutException>()),
          reason: 'open related finalizer blocks completion',
        );
        expect(bodyRan, isFalse);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
            reason: 'golden rootGcCount: 0 while blocked');
        expect(
          wire.methods.where((m) => m == 'finishOwnedScope'),
          isEmpty,
        );
        // Complete the prior native work and the actual finalizer through
        // the real product path, then the same collection closes the
        // root (rootGc 1).
        gate.complete();
        await held;
        expect(bodyRan, isTrue);
        final ready = await setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        expect(ready.state, OwnedCompletionState.ready, reason: ready.reason);
        final proof = ready.proof!;
        final ack = await setup.client.transport.finishOwnedScope(proof);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootGcCount: 1');
        // A stale completion from a new session cannot pass the sealed
        // product API: the transport cache returns the already-acked close
        // without putting any stale wire on native, and no new root is
        // created (contract `case29-sealed-source`, expects 3 keys, all 0).
        // The native CompletionMismatch itself is native-kernel territory
        // (`case29-native-step5`, native_only) — not reachable through the
        // sealed public path by design.
        final nativeFinishCallsBefore =
            wire.methods.where((m) => m == 'finishOwnedScope').length;
        await host.process.command({'op': 'new_session', 'kind': 'engine'});
        final stale = await setup.client.transport.finishOwnedScope(proof);
        expect(identical(stale, ack), isTrue);
        expect(stale.completionId, proof.completionId);
        final newNativeCompletionCallCount =
            wire.methods.where((m) => m == 'finishOwnedScope').length -
                nativeFinishCallsBefore;
        expect(
          newNativeCompletionCallCount,
          0,
          reason: 'golden newNativeCompletionCallCount: 0',
        );
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootRecreatedCount: 0');
        // The sealed boundary admits exactly one legal outcome for a stale
        // proof: the cached ack with no new wire. A fresh ack object or any
        // new native completion call would be a bypass — both are counted
        // from real observations above.
        final sealedBoundaryBypassedCount =
            (identical(stale, ack) ? 0 : 1) + newNativeCompletionCallCount;
        expect(
          sealedBoundaryBypassedCount,
          0,
          reason: 'golden sealedBoundaryBypassedCount: 0',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case19 actual_sql_child_raw_future_and_finalizer_delay_gc', () async {
    await withHost(() async {
      int14GoldenExpects(19);
      final setup = await productSetUp();
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c19');
        // Hold a related actual future: the end cannot be collected while
        // it is open (actualEnd 0, resourceGc 0).
        final gate = Completer<void>();
        var actualDone = false;
        final actual = setup.broker.runRelatedActual(() async {
          await gate.future;
          actualDone = true;
        });
        final blocked = setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        await expectLater(
          blocked.timeout(const Duration(seconds: 10)),
          throwsA(isA<TimeoutException>()),
          reason: 'open related actual blocks the end',
        );
        expect(actualDone, isFalse, reason: 'golden actualEndCount: 0');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
            reason: 'golden resourceGcCount: 0');
        expect(
          wire.methods.where((m) => m == 'finishOwnedScope'),
          isEmpty,
        );
        // A new related finalizer cannot enroll after the seal
        // (newActivityUnregistered 0) and the root still stands.
        expect(
          () => setup.broker.runRelatedActual(() async {}),
          throwsA(isA<DatabaseStorageBusy>()),
        );
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        // Complete the related future and close: the end is collected once
        // (actualEnd 1) and the root is gone (resourceGc 1).
        gate.complete();
        await actual;
        expect(actualDone, isTrue, reason: 'golden actualEndCount: 1');
        final ready = await setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        expect(ready.state, OwnedCompletionState.ready, reason: ready.reason);
        await setup.client.transport.finishOwnedScope(ready.proof!);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden resourceGcCount: 1');
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test(
    'case13 normal_short_roots_1000_leave_zero',
    timeout: const Timeout(Duration(minutes: 40)),
    () async {
      await withHost(() async {
        int14GoldenExpects(13);
        sqfliteFfiInit();
        bindSelectedSharingFixture();
        final directory = await Directory.systemTemp.createTemp('int14-13-');
        final shared = await CommunityStore.open(
          path: '${directory.path}/community.db',
          factory: databaseFactoryFfi,
          scopeRoot: '${directory.path}/creation-scope',
        );
        try {
          await shared.db.execute(AuthCommitFence.schema);
          await shared.db.execute(
            'CREATE TABLE IF NOT EXISTS probe(k TEXT PRIMARY KEY)',
          );
          await shared.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': _database,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'A',
            'login_instance': 'A-1',
          });
          // One engine lifetime per iteration: a fresh broker on a fresh
          // native session bootstraps, runs one normal write, collects the
          // owned end and closes it. The ledger binding persists across
          // sessions, so only the first iteration bootstraps.
          var bootstrappedOnce = false;
          for (var i = 0; i < 1000; i++) {
            final broker = OwnershipBroker();
            final client = CampaignControlClient(
              wire.wrap(host.process.invoke),
              newRequestId: controlV2NewNonce,
              broker: broker,
            );
            await host.process.command({
              'op': 'new_session',
              'kind': 'engine',
            });
            if (!bootstrappedOnce) {
              final bootstrapped = await AuthControlBootstrap(
                client: client,
                broker: broker,
                newId: controlV2NewNonce,
                firstBind: FixtureFirstBind(),
                bootstrapDb: () async {
                  await shared.setMeta('db_incarnation', _database);
                  return _database;
                },
              ).run(endCapabilityOnFailure: true);
              expect(
                bootstrapped.status,
                ControlBootstrapStatus.ran,
                reason: 'iteration $i bootstrap',
              );
              bootstrappedOnce = true;
            }
            await writeOnce(client, broker, shared, 'r$i');
            final result = await broker.prepareOwnedCompletion(
              broker.nativeCompletionBinding,
            );
            expect(
              result.state,
              OwnedCompletionState.ready,
              reason: 'iteration $i: ${result.reason}',
            );
            await client.transport.finishOwnedScope(result.proof!);
            expect(
              Int14Host.intField(await host.snapshot(), 'rootCount'),
              0,
              reason: 'iteration $i leaves no engine root',
            );
            expect(client.transport.pendingCount, 0);
            expect(broker.pendingCleanups, isEmpty);
          }
          final rows = await shared.db.query('probe');
          expect(rows.length, 1000);
          expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
              reason: 'golden engineRootsAfter: 0');
          int14ExpectNoLeftoverWork(await host.counts());
        } finally {
          if (shared.db.isOpen) {
            await CommunityStore.closeForTest(shared.path);
          }
          await directory.delete(recursive: true);
          AuthControlSharing.unbind();
        }
      });
    },
  );

  const database2 = '30000000-0000-4000-8000-000000000003';

  /// case39 shared product setup: real bootstrap + real store + authority.
  /// Each variant boots its own host (via withHost) and engine.
  Future<({
    CampaignControlClient client,
    OwnershipBroker broker,
    CommunityStore store,
    Directory directory,
  })>
  case39SetUp() async {
    sqfliteFfiInit();
    bindSelectedSharingFixture();
    final broker = OwnershipBroker();
    final client = CampaignControlClient(
      wire.wrap(host.process.invoke),
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    final directory = await Directory.systemTemp.createTemp('int14-39-');
    var store = await CommunityStore.open(
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
      scopeRoot: '${directory.path}/creation-scope',
    );
    try {
      final bootstrapped = await AuthControlBootstrap(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
        firstBind: FixtureFirstBind(),
        bootstrapDb: () async {
          await store.setMeta('db_incarnation', _database);
          return _database;
        },
      ).run(endCapabilityOnFailure: true);
      expect(bootstrapped.status, ControlBootstrapStatus.ran);
      await store.db.execute(AuthCommitFence.schema);
      await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': _database,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'A',
        'login_instance': 'A-1',
      });
    } catch (_) {
      await CommunityStore.closeForTest(store.path);
      await directory.delete(recursive: true);
      AuthControlSharing.unbind();
      rethrow;
    }
    return (client: client, broker: broker, store: store, directory: directory);
  }

  Future<void> case39TearDown(CommunityStore store, Directory directory) async {
    if (store.db.isOpen) await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
    AuthControlSharing.unbind();
  }

  /// Real owned close + zero-leftover projection shared by case39 variants.
  Future<void> case39ClosedRoot(
    CampaignControlClient client,
    OwnershipBroker broker,
  ) async {
    final completed = await broker.prepareOwnedCompletion(
      broker.nativeCompletionBinding,
    );
    expect(
      completed.state,
      OwnedCompletionState.ready,
      reason: completed.reason,
    );
    await client.transport.finishOwnedScope(completed.proof!);
    expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0);
    final rows = (await host.snapshot())['rows'] as Map;
    for (final table in [
      'participant',
      'permit',
      'barrier',
      'request_head',
      'operation_receipt',
      'request_stream',
      'request_producer',
    ]) {
      expect(rows[table], 0, reason: table);
    }
    expect(client.transport.pendingCount, 0);
    expect(broker.pendingCleanups, isEmpty);
  }

  Future<Map<String, Object?>> case39PeerHold() async {
    final held = await host.process.command({
      'op': 'native_request',
      'args': {
        'businessMethod': 'acquireStop',
        'payload': {'ownerId': 'peer-owner', 'ttlMs': 60000},
      },
    });
    expect(held['disposition'], 'AcceptedMine');
    return ((held['reply'] as Map)['result'] as Map).cast<String, Object?>();
  }

  Future<void> case39PeerRelease(Map<String, Object?> held) async {
    final released = await host.process.command({
      'op': 'native_request',
      'args': {
        'businessMethod': 'releaseStop',
        'payload': {
          'barrierId': held['barrierId'],
          'ownerId': 'peer-owner',
          'generation': held['generation'],
        },
      },
    });
    expect(((released['reply'] as Map)['result'] as Map)['code'], 'Released');
  }

  Future<void> case39RunObservation({
    required CampaignControlClient client,
    required OwnershipBroker broker,
    required CommunityStore store,
    required String? observedUuid,
    required String key,
    bool observeOnly = false,
  }) async {
    await M1fAuthBusinessUnits(
      client: client,
      newId: controlV2NewNonce,
      broker: broker,
    ).withUnit(_database, (execution) async {
      final fence = AuthCommitFence(store: store, dbUuid: _database);
      if (observeOnly) {
        // Fenced scope: the write grant itself is refused under a peer
        // stop, so the observation goes through the verify-only path,
        // exactly like the product's fenced observation.
        final peer = await case39PeerHold();
        try {
          if (observedUuid == null) {
            await store.db.delete(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            );
          } else if (observedUuid != _database) {
            await store.setMeta('db_incarnation', observedUuid);
          }
          await fence.verifyExecutionDb(execution);
        } finally {
          await case39PeerRelease(peer);
        }
        return;
      }
      final ticket = await fence.captureTicket(
        execution: execution,
        readSession: () async => const ExternalAuthSession(
          ownerId: 'A',
          loginInstance: 'A-1',
          usable: true,
        ),
      );
      if (observedUuid == null) {
        await store.db.delete(
          'meta',
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        );
      } else if (observedUuid != _database) {
        await store.setMeta('db_incarnation', observedUuid);
      }
      await fence.withAuthWrite(
        ticket: ticket,
        action: (tx, _) async {
          await tx.insert('probe', {'k': key});
        },
      );
    });
  }

  int case39NotifyExecutes() =>
      wire.executeCountByBusiness['dbResetObserved'] ?? 0;

  int case39NotifyStages() =>
      wire.stageCountByBusiness['dbResetObserved'] ?? 0;

  Future<void> case39ExpectResetFence(CampaignControlClient client) async {
    final status = await client.status();
    expect(status.data['resetState'], 'InProgress');
    expect(status.data['boundDbUuid'], _database);
  }

  for (final observed in <String?>[null, database2, _database]) {
    test(
      'case39 Running observes ${observed ?? 'null'} '
      '(${observed == _database ? 'no' : 'one'} original notify intent)',
      () async {
        await withHost(() async {
          int14GoldenExpects(39);
          final setup = await case39SetUp();
          try {
            if (observed == _database) {
              await case39RunObservation(
                client: setup.client,
                broker: setup.broker,
                store: setup.store,
                observedUuid: observed,
                key: 'same',
              );
              expect(await setup.store.db.query('probe'), hasLength(1));
              expect(case39NotifyStages(), 0,
                  reason: 'same UUID notifies nothing');
              expect(case39NotifyExecutes(), 0);
            } else {
              await expectLater(
                case39RunObservation(
                  client: setup.client,
                  broker: setup.broker,
                  store: setup.store,
                  observedUuid: observed,
                  key: 'mismatch',
                ),
                throwsA(isA<AuthDbObservedMismatch>()),
              );
              expect(await setup.store.db.query('probe'), isEmpty,
                  reason: 'rollback settled before notification');
              expect(case39NotifyStages(), 1);
              expect(case39NotifyExecutes(), 1,
                  reason: 'exactly one original notify intent');
              await case39ExpectResetFence(setup.client);
            }
            await case39ClosedRoot(setup.client, setup.broker);
          } finally {
            await case39TearDown(setup.store, setup.directory);
          }
        });
      },
    );
  }

  test('case39 original notify reply loss keeps one intent and the fence',
      () async {
    await withHost(() async {
      int14GoldenExpects(39);
      final setup = await case39SetUp();
      try {
        var lost = false;
        wire.beforeInvoke = (method, business) async {
          if (method == 'executeRequest' && business == 'dbResetObserved') {
            expect(AuthCommitFence.sqlActive, isFalse);
            expect(await setup.store.db.query('probe'), isEmpty,
                reason:
                    'rollback settled BEFORE original-scope notification');
          }
          if (!lost &&
              method == 'executeRequest' &&
              business == 'dbResetObserved') {
            lost = true;
            host.process.dropReply = 'executeRequest';
          }
        };
        await expectLater(
          M1fAuthBusinessUnits(
            client: setup.client,
            newId: controlV2NewNonce,
            broker: setup.broker,
          ).withUnit(_database, (execution) async {
            final fence =
                AuthCommitFence(store: setup.store, dbUuid: _database);
            final ticket = await fence.captureTicket(
              execution: execution,
              readSession: () async => const ExternalAuthSession(
                ownerId: 'A',
                loginInstance: 'A-1',
                usable: true,
              ),
            );
            await fence.withAuthWrite(
              ticket: ticket,
              action: (tx, _) async {
                await tx.insert('probe', {'k': 'rollback'});
                await tx.delete(
                  'meta',
                  where: 'key=?',
                  whereArgs: ['db_incarnation'],
                );
              },
            );
          }),
          throwsA(isA<AuthDbObservedMismatch>()),
        );
        expect(lost, isTrue);
        expect(await setup.store.meta('db_incarnation'), _database);
        expect(await setup.store.db.query('probe'), isEmpty);
        expect(case39NotifyStages(), 1, reason: 'golden newIntentOnRetry: 0');
        expect(case39NotifyExecutes(), 1);
        await case39ExpectResetFence(setup.client);
        await case39ClosedRoot(setup.client, setup.broker);
      } finally {
        wire.beforeInvoke = null;
        await case39TearDown(setup.store, setup.directory);
      }
    });
  });

  for (final observed in <String?>[null, database2, _database]) {
    test(
      'case39 Fenced observes ${observed ?? 'null'} '
      '(${observed == _database ? 'no' : 'one'} original notify intent)',
      () async {
        await withHost(() async {
          int14GoldenExpects(39);
          final setup = await case39SetUp();
          try {
            if (observed == _database) {
              await case39RunObservation(
                client: setup.client,
                broker: setup.broker,
                store: setup.store,
                observedUuid: observed,
                key: 'fenced-same',
                observeOnly: true,
              );
              // Same UUID under a peer stop: verified clean, nothing to
              // notify, no write attempted (writes stay refused while
              // fenced), no reset fence raised.
              expect(case39NotifyStages(), 0);
              expect(case39NotifyExecutes(), 0);
              expect((await setup.client.status()).data['resetState'], 'Ready');
            } else {
              await expectLater(
                case39RunObservation(
                  client: setup.client,
                  broker: setup.broker,
                  store: setup.store,
                  observedUuid: observed,
                  key: 'fenced-mismatch',
                  observeOnly: true,
                ),
                throwsA(isA<AuthDbObservedMismatch>()),
              );
              expect(case39NotifyStages(), 1);
              expect(case39NotifyExecutes(), 1,
                  reason: 'fenced scope still notifies once');
              await case39ExpectResetFence(setup.client);
            }
            await case39ClosedRoot(setup.client, setup.broker);
          } finally {
            await case39TearDown(setup.store, setup.directory);
          }
        });
      },
    );
  }

  for (final observed in <String?>[null, database2, _database]) {
    test(
      'case39 Revoking observes ${observed ?? 'null'} '
      '(${observed == _database ? 'no' : 'one'} original notify intent)',
      () async {
        await withHost(() async {
          int14GoldenExpects(39);
          final setup = await case39SetUp();
          try {
            // Hold a unit with a truly open permit (granted + entered + tx
            // open), revoke it while the permit stands, then let the commit
            // observe the mismatch. All native effects are real.
            final gate = Completer<void>();
            final entered = Completer<void>();
            AuthExecutionContext? heldExecution;
            final action = M1fAuthBusinessUnits(
              client: setup.client,
              newId: controlV2NewNonce,
              broker: setup.broker,
            ).withUnit(_database, (execution) async {
              final fence =
                  AuthCommitFence(store: setup.store, dbUuid: _database);
              final ticket = await fence.captureTicket(
                execution: execution,
                readSession: () async => const ExternalAuthSession(
                  ownerId: 'A',
                  loginInstance: 'A-1',
                  usable: true,
                ),
              );
              await fence.withAuthWrite(
                ticket: ticket,
                action: (tx, _) async {
                  await tx.insert('probe', {'k': 'revoking'});
                  if (observed == null) {
                    await tx.delete(
                      'meta',
                      where: 'key=?',
                      whereArgs: ['db_incarnation'],
                    );
                  } else if (observed != _database) {
                      // NOTE: write through tx, not store: the tx holds the
                      // connection and a store-level write would deadlock.
                      await tx.update(
                        'meta',
                        {'value': observed},
                        where: 'key=?',
                        whereArgs: ['db_incarnation'],
                      );
                    }
                  heldExecution = execution;
                  if (!entered.isCompleted) entered.complete();
                  await gate.future;
                },
              );
            });
            await entered.future.timeout(const Duration(seconds: 20));
            // Revoke while the write permit stands open: covered + open
            // permit is the true Revoking state (a bare revoke settles to
            // Fenced). Handle and consumer come from the real objects.
            final unitHandle = heldExecution!.identity.handle;
            final unitOwner = setup.broker.active(unitHandle);
            await setup.client.transport.execute(
              setup.client.transport.intent(
                method: 'revoke',
                payload: {'handle': unitHandle},
                consumerOwner: unitOwner?.consumerOwner ?? _consumer,
                consume: (_, result) {
                  expect(result.code, 'Revoking');
                  return ControlConsumption.metadataRegistered;
                },
              ),
            );
            gate.complete();
            if (observed == _database) {
              await action;
              expect(case39NotifyStages(), 0);
              expect(case39NotifyExecutes(), 0);
            } else {
              await expectLater(
                action,
                throwsA(isA<AuthDbObservedMismatch>()),
              );
              expect(case39NotifyStages(), 1);
              expect(case39NotifyExecutes(), 1,
                  reason: 'revoking scope still notifies once');
              await case39ExpectResetFence(setup.client);
            }
            await case39ClosedRoot(setup.client, setup.broker);
          } finally {
            await case39TearDown(setup.store, setup.directory);
          }
        });
      },
    );
  }
  test(
    'case21 original writer holds no lease during shared HTTP, personal work proceeds',
    () async {
      await withHost(() async {
        int14GoldenExpects(21);
        final kit = _Case21Kit();
        await kit.open(wire.wrap(host.process.invoke));
        try {
          final atHttp = Completer<void>(), response = Completer<void>();
          final upload = kit.run((writer) async {
            await writer.atomic((tx) async {
              expect(SyncOperationAdmission.ownsCurrentSync, isTrue);
              expect(await kit.store.leaseRow('personal_sync', tx), isNotNull);
              await kit.put(tx, 'before');
              expect(await writer.currentInTx(tx), isTrue,
                  reason: 'golden transactionExecutorIdentityPreserved');
            });
            expect(await kit.store.leaseRow('personal_sync'), isNull,
                reason: 'golden personalSyncHeld: false during held HTTP');
            expect(kit.broker.pendingCleanups, isEmpty);
            await kit.heldHttp(atHttp, response);
            await writer.atomic((tx) async {
              expect(await writer.currentInTx(tx), isTrue);
              await kit.put(tx, 'after');
            });
          });
          await atHttp.future;
          final privateWork = await SyncOperationAdmission.run(
            () async {
              await kit.store.db.insert(
                  'probe', {'k': 'private', 'v': '1'});
              return true;
            },
            false,
            openStore: () async => kit.store,
          );
          expect(privateWork, isTrue, reason: 'golden personalSaveCount: 1');
          response.complete();
          await upload;
          expect(await kit.keys, containsAll(['before', 'private', 'after']));
          int14ExpectNoLeftoverWork(await host.counts());
        } finally {
          await kit.close();
        }
      });
    },
  );

  for (final interrupted in ['cancelAll', 'access_denial_revision_v1']) {
    test(
      'case21 fixed original $interrupted rejects late SQL after a fresh admission',
      () async {
        await withHost(() async {
          int14GoldenExpects(21);
          final kit = _Case21Kit();
          await kit.open(wire.wrap(host.process.invoke));
          try {
            final atHttp = Completer<void>(), response = Completer<void>();
            final upload = kit.run((writer) async {
              await writer.atomic((tx) => kit.put(tx, 'before'));
              await kit.heldHttp(atHttp, response);
              await expectLater(
                writer.atomic((tx) => kit.put(tx, 'late-interruption')),
                throwsA(isA<AuthFenceWait>()),
              );
            });
            await atHttp.future;
            if (interrupted == 'cancelAll') {
              await SyncOperationAdmission.cancelAll(kit.store);
            } else {
              await kit.store.setMeta('access_denial_revision_v1', '1');
            }
            response.complete();
            await upload;
            expect(await kit.keys, ['before'],
                reason: 'golden lateWriteCount: 0');
          } finally {
            await kit.close();
          }
        });
      },
    );
  }

  test('case21 account transition during HTTP rejects the old writer',
      () async {
    await withHost(() async {
      int14GoldenExpects(21);
      final kit = _Case21Kit();
      await kit.open(wire.wrap(host.process.invoke));
      try {
        final atHttp = Completer<void>(), response = Completer<void>();
        final upload = kit.run((writer) async {
          await writer.atomic((tx) => kit.put(tx, 'before'));
          await kit.heldHttp(atHttp, response);
          await expectLater(
            writer.atomic((tx) => kit.put(tx, 'late-owner')),
            throwsA(isA<AuthFenceWait>()),
          );
        });
        await atHttp.future;
        final controller = AuthTransitionController(
          fence: AuthCommitFence(store: kit.store, dbUuid: _database),
          protection:
              M1fAuthProtection(client: kit.client, broker: kit.broker),
        );
        await controller.run(
          await controller.prepare(AuthTransitionTarget.login('B', 'B-1')),
          effect: (_) async {
            kit.session = const ExternalAuthSession(
              ownerId: 'B',
              loginInstance: 'B-1',
              usable: true,
            );
          },
          readSession: kit.readSession,
        );
        response.complete();
        await upload;
        expect(await kit.keys, ['before'],
            reason: 'golden lateWriteCount: 0');
        int14ExpectNoLeftoverWork(await host.counts());
      } finally {
        await kit.close();
      }
    });
  });

  test('case21 account change holding personal_sync drains without deadlock',
      () async {
    await withHost(() async {
      int14GoldenExpects(21);
      final kit = _Case21Kit();
      await kit.open(wire.wrap(host.process.invoke));
      try {
        final atHttp = Completer<void>(), response = Completer<void>();
        final upload = kit.run((writer) async {
          await writer.atomic((tx) => kit.put(tx, 'before'));
          await kit.heldHttp(atHttp, response);
          await writer.atomic((tx) => kit.put(tx, 'late-deadlock'));
        });
        final uploadDenied = expectLater(
          upload,
          throwsA(
            isA<V3Failure>().having(
              (e) => e.code,
              'code',
              'normal_admission_busy',
            ),
          ),
        );
        await atHttp.future;
        final entered = Completer<void>();
        final controller = AuthTransitionController(
          fence: AuthCommitFence(store: kit.store, dbUuid: _database),
          protection: kit.drainOf(entered),
        );
        final request =
            await controller.prepare(AuthTransitionTarget.login('B', 'B-1'));
        final changed = SyncOperationAdmission.runAccountChange<
            AuthTransitionResult?>(
          (guard) => controller.runWithAccountChangeGuard(
            guard,
            request,
            effect: (_) async {
              kit.session = const ExternalAuthSession(
                ownerId: 'B',
                loginInstance: 'B-1',
                usable: true,
              );
            },
            readSession: kit.readSession,
          ),
          null,
          refreshScope: () async {},
          checkMemory: () {},
          openStore: () async => kit.store,
        );
        await entered.future;
        response.complete();
        // golden deadlockCount: 0 — a deadlock would time out here.
        await uploadDenied.timeout(const Duration(seconds: 15));
        expect(await changed.timeout(const Duration(seconds: 15)), isNotNull);
        expect(await kit.keys, ['before']);
        expect(await kit.store.leaseRow('personal_sync'), isNull,
            reason: 'no guard bypass: the lease is released');
      } finally {
        await kit.close();
      }
    });
  });

  Future<(String, int)> case37Acquire(
    CampaignControlClient client,
    String owner,
  ) async {
    String? barrier;
    int? generation;
    await client.transport.execute(
      client.transport.intent(
        method: 'acquireStop',
        payload: {'ownerId': owner, 'ttlMs': 60000},
        consumerOwner: _consumer,
        consume: (_, result) {
          expect(result.code, 'Held');
          barrier = result.data['barrierId'] as String?;
          generation = result.data['generation'] as int?;
          return ControlConsumption.metadataRegistered;
        },
      ),
    );
    return (barrier!, generation!);
  }

  ControlRequestIntent case37Release(
    CampaignControlClient client,
    String barrier,
    String owner,
    int generation,
  ) =>
      client.transport.intent(
        method: 'releaseStop',
        payload: {'barrierId': barrier, 'ownerId': owner, 'generation': generation},
        consumerOwner: _consumer,
        consume: (_, _) => ControlConsumption.cleanupConfirmed,
      );

  Future<int> case37Settled() async =>
      Int14Host.laneCursors(await host.snapshot(), 'settle')['acceptedThrough']!;

  test('case37 reply loss keeps one logical intent and grants nothing on replay',
      () async {
    await withHost(() async {
      int14GoldenExpects(37);
      final setup = await productSetUp();
      try {
        const owner = 'int14-case37-v1';
        final acquired = await case37Acquire(setup.client, owner);
        final before = await case37Settled();
        final release = case37Release(
            setup.client, acquired.$1, owner, acquired.$2);
        expect(release.requestId, isNull);
        host.process.dropReply = 'executeRequest';
        await expectLater(
            setup.client.transport.execute(release), throwsStateError);
        expect(host.process.dropReply, isNull);
        final firstId = release.requestId;
        expect(firstId, isNotNull);
        await setup.client.transport.execute(release);
        expect(release.requestId, firstId,
            reason: 'golden newIntentOnRetry: 0');
        // A further replay must not grant or execute anything new.
        await setup.client.transport.execute(release);
        expect(await case37Settled(), before + 1,
            reason:
                'golden releaseLogicalIntentCountPerVariant: 1, newGrantOnReplay: 0');
        int14ExpectNoLeftoverWork(await host.counts());
        expect(setup.client.transport.pendingCount, 0);
        await case39ClosedRoot(setup.client, setup.broker);
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case37 ack reply loss keeps one logical intent', () async {
    await withHost(() async {
      int14GoldenExpects(37);
      final setup = await productSetUp();
      try {
        const owner = 'int14-case37-v2';
        final acquired = await case37Acquire(setup.client, owner);
        final before = await case37Settled();
        final release = case37Release(
            setup.client, acquired.$1, owner, acquired.$2);
        host.process.dropReply = 'ackRequest';
        await expectLater(
            setup.client.transport.execute(release), throwsStateError);
        expect(host.process.dropReply, isNull);
        final firstId = release.requestId;
        expect(firstId, isNotNull);
        await setup.client.transport.execute(release);
        expect(release.requestId, firstId,
            reason: 'golden newIntentOnRetry: 0');
        expect(await case37Settled(), before + 1,
            reason: 'golden releaseLogicalIntentCountPerVariant: 1');
        int14ExpectNoLeftoverWork(await host.counts());
        expect(setup.client.transport.pendingCount, 0);
        await case39ClosedRoot(setup.client, setup.broker);
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case37 rollback stays pending and the retry releases once', () async {
    await withHost(() async {
      int14GoldenExpects(37);
      final setup = await productSetUp();
      try {
        const owner = 'int14-case37-v3';
        final acquired = await case37Acquire(setup.client, owner);
        final before = await case37Settled();
        final armed = await host.process.command({
          'op': 'inject_tx_failure',
          'businessMethod': 'releaseStop',
          'point': 'before_receipt',
        });
        expect(armed['ok'], true);
        final release = case37Release(
            setup.client, acquired.$1, owner, acquired.$2);
        await expectLater(
          setup.client.transport.execute(release),
          throwsA(isA<ControlV2NativeError>()),
        );
        final firstId = release.requestId;
        expect(firstId, isNotNull);
        expect(release.retired, isFalse);
        await setup.client.transport.execute(release);
        expect(release.retired, isTrue);
        expect(release.requestId, firstId,
            reason: 'golden newIntentOnRetry: 0');
        // Exactly one native release execution for this logical request
        // (golden releaseLogicalIntentCountPerVariant: 1). The retry's wire
        // reply shape is replay-suppressed, so native lane truth decides.
        expect(await case37Settled(), before + 1);
        int14ExpectNoLeftoverWork(await host.counts());
        expect(setup.client.transport.pendingCount, 0);
        await case39ClosedRoot(setup.client, setup.broker);
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case37 B acquire versus A release never confuses owners', () async {
    await withHost(() async {
      int14GoldenExpects(37);
      final setup = await productSetUp();
      try {
        const ownerA = 'int14-case37-a';
        const ownerB = 'int14-case37-b';
        final heldA = await case37Acquire(setup.client, ownerA);
        expect((await host.counts())['barrier'], 1);
        // B's concurrent acquire does not mint a parallel barrier and does
        // not steal A's: it is refused while A holds. (A Busy refusal ends
        // the attempt, so B's later acquire is a new attempt by design —
        // the same-intent retry rule covers loss/rollback replays.)
        final acquireB = setup.client.transport.intent(
          method: 'acquireStop',
          payload: {'ownerId': ownerB, 'ttlMs': 60000},
          consumerOwner: _consumer,
          consume: (_, result) {
            expect(result.code, 'Busy');
            return ControlConsumption.observed;
          },
          onCancelled: (_) {},
        );
        String? barrierB;
        int? generationB;
        await setup.client.transport.execute(acquireB);
        final bidB = acquireB.requestId;
        expect(bidB, isNotNull);
        // Withdraw the refused head so the lane stays usable for B's real
        // attempt below. (Already-consumed heads resolve without a callback.)
        await setup.client.transport.cancelUnaccepted(acquireB);
        expect((await host.counts())['barrier'], 1,
            reason: 'no second barrier while A holds');
        // A releases only its own barrier.
        await setup.client.transport.execute(
            case37Release(setup.client, heldA.$1, ownerA, heldA.$2));
        expect((await host.counts())['barrier'], 0);
        // B's later acquire binds B's own barrier. A cannot release it.
        await setup.client.transport.execute(
          setup.client.transport.intent(
            method: 'acquireStop',
            payload: {'ownerId': ownerB, 'ttlMs': 60000},
            consumerOwner: _consumer,
            consume: (_, result) {
              expect(result.code, 'Held');
              barrierB = result.data['barrierId'] as String?;
              generationB = result.data['generation'] as int?;
              return ControlConsumption.metadataRegistered;
            },
          ),
        );
        // A cannot release B's barrier: foreign is an error, never success.
        final foreign = setup.client.transport.intent(
          method: 'releaseStop',
          payload: {
            'barrierId': barrierB!,
            'ownerId': ownerA,
            'generation': generationB!,
          },
          consumerOwner: _consumer,
          consume: (_, _) => ControlConsumption.metadataRegistered,
          onCancelled: (_) {},
        );
        await expectLater(
          setup.client.transport.execute(foreign),
          throwsA(isA<ControlV2NativeError>()),
          reason: 'golden foreignTreatedSuccessCount: 0',
        );
        // Withdraw the refused head so the settle lane stays usable.
        await setup.client.transport.cancelUnaccepted(foreign);
        // B releases its own barrier; everything is clean.
        await setup.client.transport.execute(
            case37Release(setup.client, barrierB!, ownerB, generationB!));
        int14ExpectNoLeftoverWork(await host.counts());
        expect(setup.client.transport.pendingCount, 0);
        await case39ClosedRoot(setup.client, setup.broker);
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case36 fenced future and last native pending delay root close',
      () async {
    await withHost(() async {
      int14GoldenExpects(36);
      final setup = await productSetUp();
      try {
        await writeOnce(setup.client, setup.broker, setup.store, 'c36');
        // Hold two original related actuals and observe: holding Dart work
        // creates no native side effects on its own.
        var firstDone = false;
        final firstGate = Completer<void>();
        final first = setup.broker.runRelatedActual(() async {
          await firstGate.future;
          firstDone = true;
        });
        final holdGate = Completer<void>();
        final held = setup.broker.runRelatedActual(() => holdGate.future);
        expect((await host.counts())['barrier'], 0,
            reason: 'golden internalBarrierCount: 0');
        expect(firstDone, isFalse,
            reason: 'golden actualFutureCompleted: false');
        // Fence with an explicit native barrier of our own (settle-lane
        // closes stay admissible until a proof is minted).
        String? barrierId;
        int? generation;
        await setup.client.transport.execute(
          setup.client.transport.intent(
            method: 'acquireStop',
            payload: {'ownerId': 'int14-case36', 'ttlMs': 60000},
            consumerOwner: _consumer,
            consume: (_, result) {
              expect(result.code, 'Held');
              barrierId = result.data['barrierId'] as String?;
              generation = result.data['generation'] as int?;
              return ControlConsumption.metadataRegistered;
            },
          ),
        );
        // Attempt completion while the raw future is pending: the end is
        // withheld and no native close happens.
        final blocked = setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        await expectLater(
          blocked.timeout(const Duration(seconds: 10)),
          throwsA(isA<TimeoutException>()),
          reason: 'open raw future blocks completion',
        );
        expect(firstDone, isFalse, reason: 'golden actualEndCount: 0');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
            reason: 'golden rootGcCount: 0');
        expect(
          wire.methods.where((m) => m == 'finishOwnedScope'),
          isEmpty,
        );
        // Complete the first raw future. The native barrier still stands:
        // one native pending remains and the root still stands.
        firstGate.complete();
        await first;
        expect(firstDone, isTrue);
        expect((await host.counts())['barrier'], 1,
            reason: 'golden nativePendingCount: 1');
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1,
            reason: 'golden rootGcCount: 0');
        // Remove the last native pending and its effect, then finish the
        // same collection: no other owner is ever required.
        await setup.client.transport.execute(
          setup.client.transport.intent(
            method: 'releaseStop',
            payload: {
              'barrierId': barrierId,
              'ownerId': 'int14-case36',
              'generation': generation,
            },
            consumerOwner: _consumer,
            consume: (_, result) {
              expect(result.code, 'Released');
              return ControlConsumption.cleanupConfirmed;
            },
          ),
        );
        holdGate.complete();
        await held;
        final ready = await setup.broker.prepareOwnedCompletion(
          setup.broker.nativeCompletionBinding,
        );
        expect(ready.state, OwnedCompletionState.ready, reason: ready.reason);
        await setup.client.transport.finishOwnedScope(ready.proof!);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden engineRootsAfter: 0');
        int14ExpectNoLeftoverWork(await host.counts());
        expect(setup.client.transport.pendingCount, 0);
        expect(setup.broker.pendingCleanups, isEmpty);
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case41 Ready pending recovers without normal admission, then normal resumes',
      () async {
    await withHost(() async {
      int14GoldenExpects(41);
      sqfliteFfiInit();
      SharedPreferences.setMockInitialValues({});
      OwnershipBroker.resetEngineForTest();
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthCommitFenceBindings.productBootstrap = null;
      AuthControlSharing.unbind();
      final directory =
          await Directory.systemTemp.createTemp('int14-41-');
      final store = await CommunityStore.open(
        path: '${directory.path}/community.db',
        factory: databaseFactoryFfi,
        scopeRoot: '${directory.path}/creation-scope',
      );
      var active = false;
      var activeChecks = 0;
      var session = const ExternalAuthSession(
        ownerId: 'A',
        loginInstance: 'A-1',
        usable: true,
      );
      final sharing = SharingStatusService(
        serverCheck: () async {
          activeChecks++;
          return active
              ? SharingServerDecision.allowed
              : SharingServerDecision.unknown;
        },
      );
      AuthControlSharing.bind(
        service: sharing,
        mayQueryServer: sharing.mayQueryServer,
        isSharingActive: sharing.isSharingActive,
      );
      await sharing.markSharingSelected();
      AuthControlWiring.invoker = wire.wrap(host.process.invoke);
      String? physicalSessionOwner;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          AuthSessionWriterLatch.channel, (call) async {
        final id = (call.arguments as Map)['lease_id'] as String;
        if (call.method == 'authLockSessionAcquire') {
          if (physicalSessionOwner != null && physicalSessionOwner != id) {
            return false;
          }
          physicalSessionOwner = id;
          return true;
        }
        if (call.method == 'authLockSessionRelease') {
          physicalSessionOwner = null;
          return null;
        }
        throw MissingPluginException();
      });
      final client = CampaignControlClient(
        AuthControlWiring.invoker!,
        newRequestId: controlV2NewNonce,
      );
      registerM1fAuthProduct(
        openStore: () async => store,
      );
      try {
        await store.setMeta('db_incarnation', _database);
        await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
        await store.db.execute(AuthCommitFence.schema);
        final boot = await AuthControlBootstrap(
          client: client,
          broker: OwnershipBroker.engine,
          newId: controlV2NewNonce,
          firstBind: FixtureFirstBind(),
          bootstrapDb: () async => _database,
        ).run();
        expect(boot.status, ControlBootstrapStatus.ran);
        await store.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': _database,
          'auth_generation': 1,
          'phase': 'stable',
          'owner_id': 'A',
          'login_instance': 'A-1',
        });
        await AuthProductLifecycle.ensureInstalled();
        expect(activeChecks, 0);
        // A real unfinished account change: the finish is cut, the pending
        // row stays with the original descriptor.
        await store.db.execute(
          "CREATE TRIGGER fail_finish BEFORE UPDATE ON auth_authority WHEN NEW.phase!='transitioning' BEGIN SELECT RAISE(ABORT,'fixture finish cut'); END",
        );
        AuthAuthoritySnapshot? pending;
        await expectLater(
          AuthCommitFenceBindings.sessionTransitions!.apply(
            AuthSessionChange(AuthTransitionTarget.login('B', 'B-1')),
            effect: () async {
              session = const ExternalAuthSession(
                ownerId: 'B',
                loginInstance: 'B-1',
                usable: true,
              );
            },
            readSession: () async => session,
          ),
          throwsA(isA<AuthStorageWait>()),
        );
        final row = (await AuthCommitFence(
          store: store,
          dbUuid: _database,
        ).readAuthority())!;
        expect(row.phase, AuthPhase.transitioning);
        await store.db.execute('DROP TRIGGER fail_finish');
        pending = row;
        // A normal body while the pending is unresolved is refused before
        // any native admission and starts nothing.
        final beforeNative = wire.methods.length;
        active = true;
        var bodies = 0;
        await expectLater(
          NormalProductAuthority.run(
            store: store,
            owner: 'B',
            readSession: () async => session,
            isSharingActive: sharing.isSharingActive,
            body: (_) async {
              bodies++;
            },
          ),
          throwsA(isA<AuthFenceWait>()),
        );
        expect(bodies, 0, reason: 'golden normalBodyCount: 0 while pending');
        expect(wire.methods.length, beforeNative,
            reason: 'pending normal fails before native admission');
        // Recovery completes the original pending without server checks and
        // without inventing anything.
        active = false;
        activeChecks = 0;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        expect(
          await AuthProductLifecycle.start(readSession: () async => session),
          AuthStartupRecovery.completed,
        );
        final after = (await AuthCommitFence(
          store: store,
          dbUuid: _database,
        ).readAuthority())!;
        expect(after.phase, AuthPhase.stable);
        expect(after.generation, pending.generation);
        expect(after.row['last_completed_op_id'], pending.pendingOpId);
        expect(after.ownerId, 'B');
        expect(activeChecks, 0,
            reason: 'golden recoveryWaitsForActiveConsent: false');
        expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
        expect(client.transport.pendingCount, 0);
        // Gap fill beyond the vertical: the first normal body after
        // recovery runs and commits; nothing frozen, nothing invented.
        final tablesBefore = (await store.db.query('sqlite_master'))
            .map((r) => r['name'])
            .toSet();
        AuthCommitFenceBindings.businessUnits = M1fAuthBusinessUnits(
          client: client,
          newId: controlV2NewNonce,
          broker: OwnershipBroker.engine,
        );
        active = true;
        // The account change left B's dataset context behind; refresh it the
        // way the real change path would before normal work resumes.
        await store.setContext({
          'dataset_key': 'dataset',
          'consent_grant_id': 'grant',
          'connection_id': 'connection',
          'writer_epoch': 1,
          'contributor_fingerprint': sha256
              .convert(utf8.encode('sr-community-account|v1|B'))
              .toString()
              .substring(0, 32),
        });
        await NormalProductAuthority.run(
          store: store,
          owner: 'B',
          readSession: () async => session,
          isSharingActive: sharing.isSharingActive,
          body: (authority) async {
            await authority.atomic((tx) async {
              await tx.insert('probe', {'k': 'resumed'});
            });
          },
        );
        expect(
          await store.db.query('probe'),
          hasLength(1),
          reason: 'golden normalBodyCount: 1',
        );
        final tablesAfter = (await store.db.query('sqlite_master'))
            .map((r) => r['name'])
            .toSet();
        expect(tablesAfter, tablesBefore,
            reason: 'golden newFrozenRequestCount: 0');
        final still = (await AuthCommitFence(
          store: store,
          dbUuid: _database,
        ).readAuthority())!;
        expect(still.generation, pending.generation,
            reason: 'golden unverifiedUuidCreationCount: 0');
        expect(still.ownerId, 'B');
        expect(still.stamp, after.stamp,
            reason: 'the normal body invents no auth state');
        expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
        int14ExpectNoLeftoverWork(await host.counts());
        // The DB-reset InProgress original-target variant needs the
        // OWNER/provenance target SOURCE (next Dart SHA): the Ready variant
        // and the post-recovery normal write above are fully verified, but
        // the case stays NOT_IMPLEMENTED until that variant lands.
        markTestSkipped(
          'NOT_IMPLEMENTED: db_reset InProgress original target SOURCE 대기 — '
          'OWNER/provenance 접점',
        );
      } finally {
        messenger.setMockMethodCallHandler(
            AuthSessionWriterLatch.channel, null);
        AuthControlWiring.invoker = null;
        AuthControlSharing.unbind();
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        AuthCommitFenceBindings.productBootstrap = null;
        if (store.db.isOpen) await CommunityStore.closeForTest(store.path);
        await directory.delete(recursive: true);
      }
    });
  });

  test(
    'case44 normal and db-observed root lifetimes close cleanly',
    timeout: const Timeout(Duration(minutes: 60)),
    () async {
      await withHost(() async {
        int14GoldenExpects(44);
        sqfliteFfiInit();
        bindSelectedSharingFixture();
        final directory = await Directory.systemTemp.createTemp('int14-44-');
        final shared = await CommunityStore.open(
          path: '${directory.path}/community.db',
          factory: databaseFactoryFfi,
          scopeRoot: '${directory.path}/creation-scope',
        );
        try {
          await shared.db.execute(AuthCommitFence.schema);
          await shared.db.execute(
            'CREATE TABLE IF NOT EXISTS probe(k TEXT PRIMARY KEY)',
          );
          await shared.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': _database,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'A',
            'login_instance': 'A-1',
          });
          var bootstrappedOnce = false;
          Future<(CampaignControlClient, OwnershipBroker)> freshEngine() async {
            final broker = OwnershipBroker();
            final client = CampaignControlClient(
              wire.wrap(host.process.invoke),
              newRequestId: controlV2NewNonce,
              broker: broker,
            );
            await host.process.command({
              'op': 'new_session',
              'kind': 'engine',
            });
            if (!bootstrappedOnce) {
              final bootstrapped = await AuthControlBootstrap(
                client: client,
                broker: broker,
                newId: controlV2NewNonce,
                firstBind: FixtureFirstBind(),
                bootstrapDb: () async {
                  await shared.setMeta('db_incarnation', _database);
                  return _database;
                },
              ).run(endCapabilityOnFailure: true);
              expect(
                bootstrapped.status,
                ControlBootstrapStatus.ran,
                reason: 'bootstrap once',
              );
              bootstrappedOnce = true;
            }
            return (client, broker);
          }

          Future<void> writeOnce(
            CampaignControlClient client,
            OwnershipBroker broker,
            String key,
          ) =>
              M1fAuthBusinessUnits(
                client: client,
                newId: controlV2NewNonce,
                broker: broker,
              ).withUnit(_database, (execution) async {
                final fence =
                    AuthCommitFence(store: shared, dbUuid: _database);
                final ticket = await fence.captureTicket(
                  readSession: () async => const ExternalAuthSession(
                    ownerId: 'A',
                    loginInstance: 'A-1',
                    usable: true,
                  ),
                  execution: execution,
                );
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    await tx.insert('probe', {'k': key});
                  },
                );
              });

          Future<void> closeRoot(
            CampaignControlClient client,
            OwnershipBroker broker,
          ) async {
            final result = await broker.prepareOwnedCompletion(
              broker.nativeCompletionBinding,
            );
            expect(result.state, OwnedCompletionState.ready,
                reason: result.reason);
            await client.transport.finishOwnedScope(result.proof!);
            expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0);
          }

          // Phase 1: 1000 normal controlled-disposal root lifetimes.
          var normalCompleted = 0;
          for (var i = 0; i < 1000; i++) {
            final setup = await freshEngine();
            await writeOnce(setup.$1, setup.$2, 'n$i');
            await closeRoot(setup.$1, setup.$2);
            expect(setup.$1.transport.pendingCount, 0);
            expect(setup.$2.pendingCleanups, isEmpty);
            normalCompleted++;
          }
          expect(normalCompleted, 1000,
              reason: 'golden normalCompletedCount: 1000');
          // Phase 2: a db-observed close notifies once and closes cleanly.
          {
            final setup = await freshEngine();
            var notified = false;
            final client = setup.$1, broker = setup.$2;
            await M1fAuthBusinessUnits(
              client: client,
              newId: controlV2NewNonce,
              broker: broker,
            ).withUnit(_database, (execution) async {
              final fence = AuthCommitFence(store: shared, dbUuid: _database);
              final ticket = await fence.captureTicket(
                readSession: () async => const ExternalAuthSession(
                  ownerId: 'A',
                  loginInstance: 'A-1',
                  usable: true,
                ),
                execution: execution,
              );
              await shared.db.delete(
                'meta',
                where: 'key=?',
                whereArgs: ['db_incarnation'],
              );
              try {
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    await tx.insert('probe', {'k': 'observed-0'});
                  },
                );
              } on AuthDbObservedMismatch {
                notified = true;
                rethrow;
              }
            }).then((_) {}, onError: (_) {});
            expect(notified, isTrue);
            expect(wire.stageCountByBusiness['dbResetObserved'], 1);
            await closeRoot(client, broker);
            int14ExpectNoLeftoverWork(await host.counts());
            expect(client.transport.pendingCount, 0);
            expect(broker.pendingCleanups, isEmpty);
            // Further db-observed closes need the InProgress fence resolved
            // (original DB-reset target from OWNER/provenance): a second
            // mismatch attempt is fenced, not silently passed.
            var blocked = false;
            try {
              final setup2 = await freshEngine();
              await writeOnce(setup2.$1, setup2.$2, 'blocked-probe');
            } on ControlError {
              blocked = true;
            } on AuthFenceWait {
              blocked = true;
            }
            expect(blocked, isTrue,
                reason: 'unresolved InProgress fence blocks further normal work');
          }
          // The blocked probe above intentionally leaves one unresolved
          // native head: the fence holds it for the real reset flow instead
          // of silently dropping it. Cleanliness was asserted before it.
          markTestSkipped(
            'NOT_IMPLEMENTED: 1000회 db-관측 soak은 InProgress fence 해소(원 DB-reset '
            'target SOURCE — OWNER/provenance 접점)가 필요해 1회 실측 + 차단 확인까지만 '
            '진행. normal 1000회는 PASS 상당으로 완료.',
          );
        } finally {
          if (shared.db.isOpen) {
            await CommunityStore.closeForTest(shared.path);
          }
          await directory.delete(recursive: true);
          AuthControlSharing.unbind();
        }
      });
    },
  );

  // optlink-3 additions: 36/37/39/41/44 are implemented above (41/44 keep a
  // terminal NOT_IMPLEMENTED for the missing OWNER/provenance fence
  // resolution); only 43 waits here for FLOW/OWNER integration.
  for (final entry in const [
    (43, 'corrupt_control_unselected_zero_and_personal_separation',
        'NOT_IMPLEMENTED: FLOW/OWNER 진입점 + lazy native 경계 필요 — FLOW·OWNER 갈래 몫'),
  ]) {
    test('case${entry.$1} ${entry.$2}', () {
      int14GoldenExpects(entry.$1);
      markTestSkipped(entry.$3);
    });
  }
}
