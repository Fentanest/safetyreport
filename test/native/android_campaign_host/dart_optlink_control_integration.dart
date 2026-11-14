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
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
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
  /// This is preparation only — no case verdict is claimed from it.
  Future<({
    CampaignControlClient client,
    OwnershipBroker broker,
    CommunityStore store,
    Directory directory,
  })>
  productSetUp() async {
    sqfliteFfiInit();
    bindSelectedSharingFixture();
    final broker = OwnershipBroker();
    final client = CampaignControlClient(
      wire.wrap(host.process.invoke),
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    final directory = await Directory.systemTemp.createTemp('int14-skel-');
    var store = await CommunityStore.open(
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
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
      await CommunityStore.closeForTest(store.path);
      await directory.delete(recursive: true);
      AuthControlSharing.unbind();
      rethrow;
    }
    return (client: client, broker: broker, store: store, directory: directory);
  }

  Future<void> productTearDown(CommunityStore store, Directory directory) async {
    await CommunityStore.closeForTest(store.path);
    await directory.delete(recursive: true);
    AuthControlSharing.unbind();
  }

  test('case22 closed_root_never_reopens_for_late_callback :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(22);
      final setup = await productSetUp();
      try {
        // Pre-condition the real root exists before the (missing) close.
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — Dart prepareOwnedCompletion + '
          'transport.finishOwnedScope로 scope를 닫은 뒤 late start/enter가 '
          'freshGrant 0/body 0/root 재생성 0임을 관측 (Dart 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case24 owned_worker_session_then_real_completion_source :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(24);
      // Host-side worker session binding through the real facade. This
      // exercises the native session, not the Dart collector.
      final created = await host.process.command({
        'op': 'new_session',
        'kind': 'worker',
        'task': 'community-upload-wake-v3',
      });
      final current = (created['currentSession'] as Map).cast<String, Object?>();
      expect(current['kind'], 'worker');
      final ready = await host.process.command({'op': 'worker.ready'});
      final bound = (ready['completionSession'] as Map).cast<String, Object?>();
      expect(
        bound['sessionId'],
        current['sessionId'],
        reason: 'ready re-observes the same native session, no new session',
      );
      expect(bound['kind'], 'worker');
      expect(bound['runId'], isNotNull);
      // No SQLite attachment from ready (native get0).
      final snap = await host.snapshot();
      expect(snap['rows'], isNull);
      expect(Int14Host.intField(snap, 'rootCount'), -1);
      markTestSkipped(
        'NOT_IMPLEMENTED: SLOT — Dart bindWorkerSession/collector로 실제 소유 '
        '작업을 수행하고 sendWorkerFinish→finishOwnedScope→community_work.finish '
        '연쇄로 rootGc 1/engineDestroy 1/workResult 1을 관측 (Dart 담당 대기)',
      );
    });
  });

  test('case26 related_close_failure_never_mints_completion :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(26);
      final setup = await productSetUp();
      try {
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — 수집기 sealed RelatedCloseResult 경로: '
          '실패한 related close 뒤 collect는 proof 없음/finishOwnedScope 호출 0/'
          'rootGc 0, 실제 close 확인 뒤 collect는 proof 있음/rootGc 1 (Dart 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case27 owned_completion_reply_loss_is_one_lifecycle :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(27);
      final setup = await productSetUp();
      try {
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — 수집기 + transport.finishOwnedScope: '
          'finish reply loss 뒤 같은 completion ID 재시도로 rootGc 1/재생성 0/'
          '추가 body 0 (Dart 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case28 never_attached_worker_has_zero_control_calls :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(28);
      // Never-attached worker through the real host facade: ready performs
      // no get/attach and creates no control rows or roots.
      final created = await host.process.command({
        'op': 'new_session',
        'kind': 'worker',
        'task': 'community-upload-wake-v3',
      });
      expect((created['currentSession'] as Map)['kind'], 'worker');
      await host.process.command({'op': 'worker.ready'});
      final snap = await host.snapshot();
      expect(snap['rows'], isNull,
          reason: 'controlGetCount 0: ready initializes no SQLite');
      expect(Int14Host.intField(snap, 'rootCount'), -1,
          reason: 'rootRowsCreated 0: no root attached');
      markTestSkipped(
        'NOT_IMPLEMENTED: SLOT — Dart worker 완료 배선의 NoControlScope 경로: '
        'v2 호출 없이 private proof로 완료하고 engine을 destroy '
        '(controlRpc 0 포함, Dart 담당 대기)',
      );
    });
  });

  test('case29 completion_barrier_orders_late_native_and_finalizer :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(29);
      final setup = await productSetUp();
      try {
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — 수집기 + finishOwnedScope + barrier 순서: '
          '선행 native/관련 종료가 끝난 뒤 재시도 rootGc 1, '
          '옛 session completion은 CompletionMismatch/재생성 0 (Dart 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case19 actual_sql_child_raw_future_and_finalizer_delay_gc :: skeleton',
      () async {
    await withHost(() async {
      int14GoldenExpects(19);
      final setup = await productSetUp();
      try {
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — runActual 보유 + finish_transport인 '
          'finishOwnedScope: 관련 future가 살아있는 동안 종료 보류, 완료 뒤 '
          'actualEnd 1/resourceGc 1 (Dart 수집기 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

  test('case13 normal_short_roots_1000_leave_zero :: skeleton', () async {
    await withHost(() async {
      int14GoldenExpects(13);
      final setup = await productSetUp();
      try {
        expect(Int14Host.intField(await host.snapshot(), 'rootCount'), 1);
        markTestSkipped(
          'NOT_IMPLEMENTED: SLOT — 수집기 engine-dispose 경로의 정상 root 1000회 '
          '수명(원시 end()가 아닌 실제 폐기 경로)으로 engineRoots 0/pending 0/'
          '고정 root 0 (Dart 담당 대기)',
        );
      } finally {
        await productTearDown(setup.store, setup.directory);
      }
    });
  });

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
}
