// D229: actual typed v2/native host and the production worker encoder. Legacy
// product assertions are preserved/mapped in baseline/*.reference and the team
// migration table. Session-latch/plugin engine E2E remains a device-only check.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/worker_finish.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthProductHostFixture native;
  late OwnershipBroker broker;
  late Directory directory;
  CommunityStore? store;
  final records = <Map<String, Object?>>[];
  const workerChannel = MethodChannel(
    'com.fentanest.mysafetyreport/community_work',
  );
  const secret = '11111111-1111-4111-8111-111111111111';
  final uuid = RegExp(
    r'[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}',
  );
  void capture(String line) => records.add(
    (jsonDecode(line.substring('SR_U2 '.length)) as Map)
        .cast<String, Object?>(),
  );
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    broker = OwnershipBroker.engine;
    native = await AuthProductHostFixture.createUnbound();
    directory = await Directory.systemTemp.createTemp('typed-diag-');
    records.clear();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = capture;
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
  });
  tearDown(() async {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
    AuthControlSharing.unbind();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, null);
    if (store != null) {
      await CommunityStore.closeForTest(store!.path);
      store = null;
    }
    await native.dispose();
    await directory.delete(recursive: true);
  });
  List<Map<String, Object?>> wire({
    String? method,
    String channel = 'campaign_control_v2',
  }) => records
      .where(
        (r) =>
            r['event'] == 'channel' &&
            r['channel'] == channel &&
            (method == null || r['method'] == method),
      )
      .toList();
  void correlated(List<Map<String, Object?>> rows) {
    final groups = <int, List<Map<String, Object?>>>{};
    for (final row in rows) {
      expect(row['call'], isA<int>());
      groups.putIfAbsent(row['call'] as int, () => []).add(row);
    }
    expect(groups, isNotEmpty);
    for (final attempt in groups.values) {
      expect(attempt, hasLength(2));
      expect(attempt.first['stage'], 'call');
      expect(attempt.last['stage'], anyOf('reply', 'error'));
      expect(attempt.first['method'], attempt.last['method']);
      expect(attempt.first['channel'], attempt.last['channel']);
    }
  }

  void masked() {
    final text = jsonEncode(records);
    expect(
      uuid.hasMatch(text),
      isFalse,
      reason: 'only hashed refs, never raw resource/session/account UUIDs',
    );
    for (final forbidden in [
      'token-canary',
      '/data/user/0/secret',
      'capability',
      'intentNonce',
      'sessionId',
      'ownerId',
      'account_id',
      'report_id',
      'lease_id',
    ]) {
      expect(text, isNot(contains(forbidden)));
    }
  }

  Future<void> bootstrap({
    Completer<void>? entered,
    Completer<void>? release,
  }) async {
    final result = await AuthControlBootstrap(
      firstBind: FixtureFirstBind(),
      client: native.client,
      newId: controlV2NewNonce,
      bootstrapDb: () async {
        entered?.complete();
        if (release != null) await release.future;
        sqfliteFfiInit();
        store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
          path: '${directory.path}/community.db',
          factory: databaseFactoryFfi,
        );
        await store!.setMeta('db_incarnation', AuthProductHostFixture.dbUuid);
        await store!.db.execute(AuthCommitFence.schema);
        await store!.db.execute('CREATE TABLE probe(value TEXT)');
        await store!.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': AuthProductHostFixture.dbUuid,
          'auth_generation': 1,
          'phase': 'stable',
          'owner_id': 'A',
          'login_instance': 'A-1',
        });
        return AuthProductHostFixture.dbUuid;
      },
    ).run(endCapabilityOnFailure: true);
    expect(result.status, ControlBootstrapStatus.ran);
  }

  test(
    'actual typed status records one pair and never invents unsupported recovery counts',
    () async {
      final reply = await native.client.status();
      correlated(wire());
      expect(wire().map((r) => r['stage']), ['call', 'reply']);
      final observed = records.singleWhere((r) => r['event'] == 'nativeState');
      expect(observed['ledger_ref'], matches(r'^h:[0-9a-f]{16}$'));
      expect(observed.containsKey('participants'), isFalse);
      expect(
        jsonEncode(records),
        isNot(contains(reply.data['producerCapability'])),
      );
      masked();
    },
  );
  test(
    'D124 auth install reserve uses original caller trigger and one unit per run',
    () async {
      await bootstrap();
      final reserves = <Map<String, Object?>>[];
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      AuthControlWiring.invoker = native.invoke;
      native.beforeCall = (method, args) {
        if (method == 'stageRequest' &&
            (args['command'] as Map)['businessMethod'] == 'reserveUnit') {
          reserves.add(
            Map.of(
              records.lastWhere(
                (r) => r['method'] == method && r['stage'] == 'call',
              ),
            ),
          );
        }
      };
      registerM1fAuthProduct(openStore: () async => store);
      try {
        await AuthProductLifecycle.ensureInstalled();
        expect(AuthCommitFenceBindings.sessionTransitions, isNotNull);
        expect(
          reserves,
          hasLength(2),
        ); // source verification then actual install
        final runs = <int, int>{};
        for (final reserve in reserves) {
          expect(reserve['caller'], 'auth_business');
          expect(
            reserve['run'],
            isA<int>().having((n) => n, 'positive', greaterThan(0)),
          );
          final run = reserve['run'] as int;
          runs[run] = (runs[run] ?? 0) + 1;
        }
        expect(runs.values, everyElement(1));
        expect(reserves.where((r) => r['trigger'] == 'install'), hasLength(1));
        expect(reserves.where((r) => r['trigger'] == 'other'), hasLength(1));
        correlated(wire());
        masked();
      } finally {
        native.beforeCall = null;
        AuthControlWiring.invoker = null;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
      }
    },
  );

  test(
    'legacy optional recovery DTO keeps its masked counts without changing the wire schema',
    () {
      RuntimeDiagnostics.nativeSnapshot({
        'health': 'Ready',
        'boundDbUuid': secret,
        'ledgerEpoch': secret,
        'processEpoch': secret,
        'engineId': secret,
        'lastRecovery': {'participants': 7, 'permits': 3, 'barriers': 1},
      });
      final observation = records.single;
      expect(
        (
          observation['participants'],
          observation['permits'],
          observation['barriers'],
        ),
        (7, 3, 1),
      );
      masked();
    },
  );
  test(
    'concurrent real replies retain different call IDs and observed completion order',
    () async {
      final first = Completer<void>(), release = Completer<void>();
      var calls = 0;
      final client = CampaignControlClient((method, args) async {
        final index = calls++;
        final result = await native.host.invoke(method, args);
        if (index == 0) {
          first.complete();
          await release.future;
        }
        return result;
      }, newRequestId: controlV2NewNonce);
      final pending = client.status();
      await first.future;
      try {
        await client.status();
      } finally {
        release.complete();
      }
      await pending;
      final rows = wire();
      expect(rows.map((r) => r['stage']), ['call', 'call', 'reply', 'reply']);
      expect(rows[0]['call'], rows[3]['call']);
      expect(rows[1]['call'], rows[2]['call']);
      expect(rows[0]['call'], isNot(rows[1]['call']));
      correlated(rows);
      masked();
    },
  );
  for (final code in [
    'Invalid',
    'Unsupported',
    'UnsupportedProcess',
    'Unavailable',
    'Fault',
    'StorageWait',
    'Stale',
    'Foreign',
    'InvalidTransition',
    'CapacityWait',
    secret,
  ]) {
    test(
      'typed channel error $code preserves its code and masks all message/details',
      () async {
        native.beforeCall = (_, _) => throw PlatformException(
          code: code,
          message: 'token-canary /data/user/0/secret',
          details: secret,
        );
        await expectLater(
          native.client.status(),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', code)),
        );
        final rows = wire();
        expect(rows.map((r) => r['stage']), ['call', 'error']);
        expect(rows.last['code'], code == secret ? 'other' : code);
        correlated(rows);
        masked();
      },
    );
  }
  test(
    'bootstrap local observation follows actual I/O and native verification is separate',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final pending = bootstrap(entered: entered, release: release);
      await entered.future;
      try {
        expect(records.where((r) => r['code'] == 'db_local_verified'), isEmpty);
        expect(records.where((r) => r['code'] == 'BootstrapReady'), isEmpty);
      } finally {
        release.complete();
      }
      await pending;
      expect(
        records.where((r) => r['event'] == 'bootstrap').map((r) => r['code']),
        [null, 'db_local_verified', 'Ready', 'BootstrapReady'],
      );
      correlated(wire());
      masked();
    },
  );
  for (final mode in ['enabled', 'disabled', 'throwing-sink']) {
    test(
      'actual normal SQL/End is invariant under diagnostics $mode',
      () async {
        await bootstrap();
        records.clear();
        RuntimeDiagnostics.enabled = mode != 'disabled';
        if (mode == 'throwing-sink') {
          RuntimeDiagnostics.sink = (_) => throw StateError('log full');
        }
        await M1fAuthBusinessUnits(
          client: native.client,
          newId: controlV2NewNonce,
        ).withUnit(AuthProductHostFixture.dbUuid, (execution) async {
          final fence = AuthCommitFence(
            store: store!,
            dbUuid: AuthProductHostFixture.dbUuid,
          );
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
            action: (tx, _) => tx.insert('probe', {'value': 'kept'}),
          );
        });
        expect(await store!.db.query('probe'), [
          {'value': 'kept'},
        ]);
        final rows =
            (await native.host.command({'op': 'snapshot'}))['rows'] as Map;
        expect(rows['participant'], 0);
        expect(rows['permit'], 0);
        if (mode == 'enabled') {
          final child = records
              .where((r) => r['event'] == 'unit' && r.containsKey('parent_ref'))
              .toList();
          expect(child.map((r) => r['stage']), [
            'entered',
            'bodyStart',
            'bodyResult',
            'ended',
          ]);
          final handle = child.first['handle_ref'];
          final ownerEnd = records.indexWhere(
            (r) =>
                r['event'] == 'owner' &&
                r['stage'] == 'ended' &&
                r['handle_ref'] == handle,
          );
          expect(ownerEnd, greaterThanOrEqualTo(0));
          expect(records.indexOf(child.last), greaterThan(ownerEnd));
          correlated(wire());
          masked();
        } else {
          expect(records, isEmpty);
        }
      },
    );
  }
  test(
    'sharing policy skip is distinct from body execution and actual End',
    () async {
      AuthControlSharing.bind(
        service: Object(),
        mayQueryServer: () async => true,
        isSharingActive: () async => false,
      );
      await expectLater(
        M1fAuthBusinessUnits(
          client: native.client,
          newId: controlV2NewNonce,
        ).withUnit(
          AuthProductHostFixture.dbUuid,
          (_) async => fail('denied body'),
        ),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(records.map((r) => r['stage']), ['skipped']);
      expect(records.single['code'], 'gate_closed');
      expect(
        File('${native.host.directory.path}/android-control.db').existsSync(),
        isFalse,
      );
    },
  );
  for (final failInChild in [false, true]) {
    test(
      'executor records the first failure phase (child=$failInChild)',
      () async {
        await bootstrap();
        records.clear();
        final original = StateError(secret);
        final trace = StackTrace.fromString(
          '#0      run (package:safetyreport/community/test_frame.dart:61:4)',
        );
        final executor = ControlExecutor(
          control: native.client,
          newRequestId: controlV2NewNonce,
        );
        await expectLater(
          executor.withDriver<void>(
            dbUuid: AuthProductHostFixture.dbUuid,
            body: (_, children) async {
              if (!failInChild) Error.throwWithStackTrace(original, trace);
              final child = Future<void>.error(original, trace);
              child.ignore();
              children.add(child);
            },
          ),
          throwsA(same(original)),
        );
        final failure = records.singleWhere(
          (r) => r['event'] == 'failureLocation',
        );
        expect(failure['stage'], failInChild ? 'unitChildJoin' : 'unitBody');
        expect(failure['error_type'], 'StateError');
        expect(failure['file'], 'test_frame.dart');
        expect(failure['line'], 61);
        expect(
          records.where((r) => r['event'] == 'unit' && r['stage'] == 'ended'),
          hasLength(1),
        );
        masked();
      },
    );
  }

  test('driver finalizer failure retains its original exception and closes', () async {
    await bootstrap();
    final executor = ControlExecutor(
      control: native.client,
      newRequestId: controlV2NewNonce,
    );
    final consumer = controlV2NewNonce();
    late OperationRecord reservation;
    final request = native.client.request(
      method: 'enterOrCoalesceDriver',
      payload: {'dbUuid': AuthProductHostFixture.dbUuid},
      consumerOwner: consumer,
      consume: (intent, reply) {
        expect(reply.code, 'Reserved');
        reservation = broker.adoptReservation(
          reply.data['handle'] as String,
          AuthProductHostFixture.dbUuid,
          OpKind.driver,
          consumerOwner: consumer,
        )!;
        reservation.allocationIntent = intent;
        return ControlConsumption.reservationOwned;
      },
    );
    await native.client.execute(request);
    records.clear();
    final original = StateError(secret);
    await expectLater(
      executor.withReservedUnit<String>(
        handle: reservation.resourceId!,
        dbUuid: AuthProductHostFixture.dbUuid,
        scope: null,
        isDriver: true,
        reserved: reservation,
        body: (_, _) async => 'body settled',
        finalizeDriver: (_) async => throw original,
      ),
      throwsA(same(original)),
    );
    final failure = records.singleWhere((r) => r['event'] == 'failureLocation');
    expect(failure['stage'], 'unitFinalize');
    expect(failure['error_type'], 'StateError');
    expect(reservation.closed, isTrue);
    masked();
  });

  test('body result cannot log End while its original child is open', () async {
    await bootstrap();
    records.clear();
    final bodyResult = Completer<void>(), release = Completer<void>();
    RuntimeDiagnostics.sink = (line) {
      capture(line);
      final r = records.last;
      if (r['event'] == 'unit' &&
          r['stage'] == 'bodyResult' &&
          r.containsKey('parent_ref') &&
          !bodyResult.isCompleted) {
        bodyResult.complete();
      }
    };
    final executor = ControlExecutor(
      control: native.client,
      newRequestId: controlV2NewNonce,
    );
    final pending = executor.withDriver<String>(
      dbUuid: AuthProductHostFixture.dbUuid,
      body: (driver, _) async {
        final child = await executor.withUnit<String>(
          unit: 'U-C.local',
          dbUuid: AuthProductHostFixture.dbUuid,
          scope: null,
          parent: driver.handle,
          body: (_, children) async {
            children.add(release.future);
            return 'kept';
          },
        );
        return child.value!;
      },
    );
    await bodyResult.future.timeout(const Duration(seconds: 10));
    try {
      expect(records.where((r) => r['stage'] == 'ended'), isEmpty);
      expect(
        ((await native.host.command({'op': 'snapshot'}))['rows']
            as Map)['participant'],
        2,
      );
    } finally {
      release.complete();
    }
    expect((await pending).value, 'kept');
    expect(
      records.where(
        (r) =>
            r['event'] == 'unit' &&
            r['stage'] == 'ended' &&
            r.containsKey('parent_ref'),
      ),
      hasLength(1),
    );
    correlated(wire());
    masked();
  });
  test(
    'uncertain actual native End stays pending, original cleanup alone logs End',
    () async {
      await bootstrap();
      records.clear();
      var failEnd = true;
      final nonces = <String>{};
      native.beforeCall = (method, args) {
        if (method == 'stageRequest' &&
            (args['command'] as Map)['businessMethod'] == 'end') {
          nonces.add((args['ticket'] as Map)['intentNonce'] as String);
          if (failEnd) {
            throw PlatformException(
              code: 'StorageWait',
              message: secret,
              details: {
                'code': 'StorageWait',
                'accepted': false,
                'retryable': true,
              },
            );
          }
        }
      };
      final executor = ControlExecutor(
        control: native.client,
        newRequestId: controlV2NewNonce,
      );
      await expectLater(
        executor.withDriver<void>(
          dbUuid: AuthProductHostFixture.dbUuid,
          body: (driver, _) async {
            await executor.withUnit<void>(
              unit: 'U-C.local',
              dbUuid: AuthProductHostFixture.dbUuid,
              scope: null,
              parent: driver.handle,
              body: (_, children) async {},
            );
          },
        ),
        throwsA(isA<UnitCleanupPending>()),
      );
      expect(
        records.where(
          (r) => r['event'] == 'failureLocation' && r['stage'] == 'unitCleanup',
        ),
        isNotEmpty,
      );
      expect(broker.pendingCleanups, isNotEmpty);
      expect(records.where((r) => r['stage'] == 'ended'), isEmpty);
      expect(
        records.where(
          (r) => r['event'] == 'owner' && r['stage'] == 'cleanupPending',
        ),
        isNotEmpty,
      );
      failEnd = false;
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(
        nonces,
        hasLength(1),
        reason: 'only the original end intent resumes',
      );
      expect(
        records.where((r) => r['event'] == 'owner' && r['stage'] == 'ended'),
        hasLength(2),
      );
      expect(
        ((await native.host.command({'op': 'snapshot'}))['rows']
            as Map)['participant'],
        0,
      );
      correlated(wire());
      masked();
    },
  );
  Future<WorkerSession> worker({bool failFinish = false}) async {
    await native.host.command({
      'op': 'new_session',
      'kind': 'worker',
      'task': 'community-upload-wake-v3',
    });
    final ready = await native.host.command({'op': 'worker.ready'});
    broker.observeWorkerReady(ready);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(workerChannel, (call) async {
          if (failFinish && call.method == 'finish') {
            throw PlatformException(code: 'StorageWait', message: secret);
          }
          final reply = await native.host.command({
            'op': 'worker.${call.method}',
            if (call.arguments != null) 'args': call.arguments,
          });
          if (reply.containsKey('accepted')) {
            throw PlatformException(
              code: reply['code'] as String,
              details: reply,
            );
          }
          return reply;
        });
    return broker.bindWorkerSession(WorkerMode.legacy)!;
  }

  test(
    'production worker ready/finish each have one correlated pair and no control get',
    () async {
      final session = await worker();
      records.clear();
      expect(
        await sendWorkerFinish(
          workerChannel,
          session,
          const OwnedDispatchOutcome('not_eligible'),
        ),
        OwnedWorkerFinishState.sent,
      );
      final rows = wire(channel: 'community_work');
      expect(rows.map((r) => '${r['method']}.${r['stage']}'), [
        'ready.call',
        'ready.reply',
        'finish.call',
        'finish.reply',
      ]);
      correlated(rows);
      masked();
      expect(
        File('${native.host.directory.path}/android-control.db').existsSync(),
        isFalse,
      );
    },
  );
  test(
    'failed worker ready has one safe error and never yields a completion',
    () async {
      final calls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(workerChannel, (call) async {
            calls.add(call.method);
            throw PlatformException(code: 'Unavailable', message: secret);
          });
      await expectLater(
        readWorkerReady(workerChannel),
        throwsA(isA<PlatformException>()),
      );
      expect(calls, ['ready']);
      expect(broker.pendingWorkerFinish, isNull);
      correlated(wire(channel: 'community_work'));
      masked();
    },
  );
  test(
    'worker StorageWait preserves pending; no false finished acknowledgement',
    () async {
      final session = await worker(failFinish: true);
      records.clear();
      expect(
        await sendWorkerFinish(
          workerChannel,
          session,
          const OwnedDispatchOutcome('deferred'),
        ),
        OwnedWorkerFinishState.pending,
      );
      expect(session.finishSent, isFalse);
      expect(session.finishPhase, isNot(WorkerFinishPhase.finished));
      final rows = wire(method: 'finish', channel: 'community_work');
      expect(rows.where((r) => r['stage'] == 'error'), hasLength(3));
      correlated(rows);
      masked();
    },
  );
  test(
    'local observations cause no platform queue or diagnostics HTTP side effect',
    () {
      var platformCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('com.fentanest.mysafetyreport/attestation'),
            (_) async {
              platformCalls++;
              throw StateError('unexpected native work-log/queue');
            },
          );
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              const MethodChannel('com.fentanest.mysafetyreport/attestation'),
              null,
            ),
      );
      var httpClients = 0;
      HttpOverrides.runZoned(
        () {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel,
            RuntimeDiagStage.call,
            channel: RuntimeDiagChannel.campaignControlV2,
            method: 'stageRequest',
            call: 1,
          );
        },
        createHttpClient: (_) {
          httpClients++;
          throw StateError('unexpected runtime diagnostic HTTP');
        },
      );
      expect(httpClients, 0);
      expect(platformCalls, 0);
      expect(records, hasLength(1));
      masked();
    },
  );
}
