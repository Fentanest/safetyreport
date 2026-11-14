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
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:app_file_storage/app_file_storage.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/worker_finish.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_int14_harness.dart';
import '../../support/sharing_fixture.dart';

const _consumer = '30000000-0000-4000-8000-000000000001';
const _database = '30000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
    timeout: const Timeout(Duration(hours: 4)),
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
            bootstrapDb: () async {
              store ??= await CommunityStore.open(
                path: '${directory.path}/community.db',
                factory: databaseFactoryFfi,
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
    );
    var store = enrollStore
        ? await broker.runRelatedActual(openStore)
        : await openStore();
    try {
      final bootstrapped = await AuthControlBootstrap(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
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
        // The real engine destroy and the WM work result belong to the
        // production worker teardown — no real engine exists in this harness.
        markTestSkipped(
          'NOT_IMPLEMENTED: production worker/engine teardown 연결 대기 — '
          'engineDestroyCount/workResultCount 미관측 (sole encoder·rootGc·동일 패킷 재시도·reply tuple은 실측)',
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
        // A second finish sends nothing new: the unused completion is one
        // lifecycle. Engine destroy belongs to the production worker
        // teardown — no real engine exists in this harness.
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
          'NOT_IMPLEMENTED: production worker/engine teardown 연결 대기 — '
          'engineDestroyCount 미관측 (sole encoder·control 0 계열·unused reply tuple은 실측)',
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
              // Hold the commit (and the open unit/permit/driver) while the
              // collection attempt runs. Settle-lane closes stay admissible
              // after the attempt seals work-lane admission.
              await gate.future;
            },
          );
          bodyRan = true;
        });
        // Let the unit reach its open transaction.
        await Future<void>.delayed(const Duration(seconds: 2));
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
        // created. The native CompletionMismatch itself is native-kernel
        // territory (not reachable through the sealed public path by
        // design), so this case stays NOT_IMPLEMENTED below.
        await host.process.command({'op': 'new_session', 'kind': 'engine'});
        final stale = await setup.client.transport.finishOwnedScope(proof);
        expect(identical(stale, ack), isTrue);
        expect(stale.completionId, proof.completionId);
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 0,
            reason: 'golden rootRecreatedCount: 0');
        markTestSkipped(
          'NOT_IMPLEMENTED: golden step-5의 native CompletionMismatch wire는 '
          'sealed public API로 도달 불가(transport cache + proof 봉인) — native는 '
          'case 25 등 kernel에서 검증. steps 1-4 + stale 거부 실측',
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

  for (final entry in const [
    (15, 'unselected_phone_all_three_native_gates',
        'NOT_IMPLEMENTED(통합 뒤 실행): 실제 FLOW SharingStatusService의 미선택 판정 + '
        'lazy attach 배선 필요 — FLOW 갈래 소유이므로 이 브랜치로 가져오지 않음'),
    (16, 'auth_preparation_does_not_require_active_consent',
        'NOT_IMPLEMENTED(통합 뒤 실행): 실제 FLOW 서비스의 mayQueryServer/isSharingActive '
        '구분 + typed-v2 위 auth 준비 제품 경로 필요 — FLOW 갈래 소유이므로 이 브랜치로 가져오지 않음'),
    (21, 'original_revision_normal_writer_and_lock_order',
        'NOT_IMPLEMENTED: UPLOAD normal writer 실제 경로 + HTTP 구간(서버 없음) — '
        '제품 client typed-v2 이행(c8155631)으로 host 진입은 해소됨, UPLOAD 이행 대기'),
  ]) {
    test('case${entry.$1} ${entry.$2}', () {
      int14GoldenExpects(entry.$1);
      markTestSkipped(entry.$3);
    });
  }

  // optlink-3 additions (contract 1a92ac90, not merged into this tree):
  // listed only, never counted. The golden asset for cases 30-45 is absent
  // here, so no expects are loaded for these — Dart 담당 병합 뒤 구현.
  for (final entry in const [
    (36, 'actual_fenced_future_and_last_native_pending_delay_root',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 (Dart 담당 몫)'),
    (37, 'original_release_response_ack_loss_rollback_b_race',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 (Dart 담당 몫)'),
    (39, 'uuid_observation_outside_sql_before_original_end',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 (Dart 담당 몫)'),
    (41, 'limited_original_recovery_never_waits_for_normal_admission',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 (Dart 담당 몫)'),
    (43, 'corrupt_control_with_unselected_selected_personal_use',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 — FLOW/OWNER 진입점 필요 (Dart 담당 몫)'),
    (44, 'normal1000_db_observed1000_actual_root_lifetimes',
        'NOT_IMPLEMENTED(계약 미반입): optlink-3 계약 병합 뒤 구현 (Dart 담당 몫)'),
  ]) {
    test('case${entry.$1} ${entry.$2}', () {
      markTestSkipped(entry.$3);
    });
  }
}
