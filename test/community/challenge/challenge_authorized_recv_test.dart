import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_worker.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import '../../support/authorized_sql_fixture.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';
import 'm1e_support.dart' as data;

class _Http implements ChallengeTransport {
  final started = Completer<void>(), release = Completer<void>();
  final ids = <String>[];
  @override
  Future<ReceivedOutcome> sendReceived(
    ChallengeJob job,
    String requestId,
  ) async {
    ids.add(requestId);
    if (!started.isCompleted) started.complete();
    await release.future;
    return const ReceivedAck(finalized: false, outcome: null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AuthorizedSqlFixture f;
  late CH native;
  late CampaignControlClient client;
  late ChallengeStore queue;
  late String scope;
  late _Http http;
  late ChallengeStorageGate gate;
  var now = data.t0;
  String? unitHandle;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    f = AuthorizedSqlFixture();
    await f.open();
    native = await CH.create();
    client = CampaignControlClient(
      FakeNative(native).invoke,
      newRequestId: native.req,
    );
    await f.base.store.setMeta('db_incarnation', 'dbA');
    await f.base.store.db.update('auth_authority', {
      'db_incarnation': 'dbA',
      'owner_id': data.account,
    });
    f.base.session = const core.ExternalAuthSession(
      ownerId: data.account,
      loginInstance: 'A-1',
      usable: true,
    );
    await f.base.store.setContext({
      ...data.liveContext(),
      'contributor_fingerprint': 'fp',
    });
    f.scope.addAll({
      'fingerprint': 'fp',
      'dataset': data.dataset,
      'connection': data.connection,
      'grant': data.grant,
      'epoch': 7,
    });
    f.authority = ProductAuthFence(f.base.store, 'dbA');
    scope = v3StateScope(
      owner: data.account,
      dataset: data.dataset,
      local: f.scope['local'] as String,
    );
    queue = ChallengeStore(f.base.store.db, scope);
    await ChallengeStore.initialize(queue.ex);
    await queue.enqueueFromAck(
      uploadRequestId: 'fixture',
      ack: {'challenge': data.challengeJson()},
      now: data.t0,
    );
    http = _Http();
    gate = ChallengeStorageGate();
    now = data.t0;
    unitHandle = null;
  });
  tearDown(() async {
    await f.close();
    await native.dispose();
  });

  Future<DueResult> run() async {
    final broker = OwnershipBroker.engine;
    await client.status();
    final status = await client.status();
    final allocated = await client.enterOrCoalesceDriver('dbA');
    final handle = allocated.data['handle'] as String;
    final driver = broker.adoptReservation(handle, 'dbA', OpKind.driver)!;
    final executor = ControlExecutor(control: client, newRequestId: native.req);
    final result = await executor.withReservedUnit<DueResult>(
      handle: handle,
      dbUuid: 'dbA',
      scope: null,
      isDriver: true,
      reserved: driver,
      body: (parent, _) async {
        final unit = await executor.withUnit<DueResult>(
          unit: 'U-C.recv',
          dbUuid: 'dbA',
          scope: null,
          parent: parent.handle,
          body: (fence, children) async {
            unitHandle = fence.handle;
            final port = M1fAuthWritePort(
              client: client,
              broker: broker,
              parent: broker.active(fence.handle)!,
              identity: core.AuthExecutionIdentity(
                ledgerEpoch: client.ledgerEpoch!,
                processEpoch: client.processEpoch!,
                engineId: status.data['engineId'] as String,
                handle: fence.handle,
                dbUuid: 'dbA',
              ),
            );
            return core.AuthExecutionContext.run(port, (execution) async {
              final ticket = await f.authority.captureTicket(
                f.reader,
                execution: execution,
                scope: f.scope,
              );
              return UnitAuthSession.run<DueResult>(
                authority: f.authority,
                ticket: ticket,
                execution: execution,
                children: children,
                body: (session) async {
                  final coordinator = ChallengeCoordinator(
                    db: f.base.store.db,
                    writeRunner: session.write,
                    scope: scope,
                    transport: http,
                    workerOwner: 'worker',
                    state: authorizedV3StateRoot(
                      database: f.base.store.db,
                      ticket: ticket,
                      write: session.write,
                      scope: scope,
                    ),
                    join: V3ChallengeJoin(
                      owner: data.account,
                      liveContext: (ex) => f.base.store.activeContext(ex),
                    ),
                    currentAccount: () async => data.account,
                    appVersion: '2.7.0',
                    clock: () => now,
                    gate: gate,
                  );
                  // Stop the bounded pass once its received row is handled. This
                  // observes state only; SQL mutation authority remains the runner.
                  return coordinator.runDue(
                    fence: () async =>
                        (await queue.get(data.challengeId))!.state ==
                        ChallengeQueueState.receivedPending,
                  );
                },
              );
            });
          },
        );
        return unit.value!;
      },
    );
    return result.value!;
  }

  test(
    'actual product writer closes before HTTP and admits one new transaction for its ACK',
    () async {
      final running = run();
      addTearDown(() async {
        if (!http.release.isCompleted) http.release.complete();
        await running.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      });
      await http.started.future;
      expect(await native.count('permit', where: "state='inUse'"), 0);
      final before = await native.count('permit');
      expect(before, 3);
      expect(await native.pstate(unitHandle!), 'running');
      http.release.complete();
      expect((await running).handled, 1);
      expect(
        (await queue.get(data.challengeId))!.state,
        ChallengeQueueState.responsePending,
      );
      expect(await native.count('permit'), before + 1);
      expect(await native.count('permit', where: "state!='closed'"), 0);
      expect(await native.count('participant', where: "state!='ended'"), 0);
      expect(http.ids, hasLength(1));
    },
  );

  test(
    'AP16 stop while HTTP pending denies every late ACK/retry/close SQL, then resumes exact request',
    () async {
      final running = run();
      addTearDown(() async {
        if (!http.release.isCompleted) http.release.complete();
        await running.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      });
      // Keep the original Future error observed while the controller waits HTTP.
      final failed = expectLater(
        running,
        throwsA(
          isA<core.AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'write_not_granted',
          ),
        ),
      );
      await http.started.future;
      final original = (await queue.get(data.challengeId))!;
      final beforeRow = await f.base.store.db.query('v3_challenge_queue');
      final stop = await client.acquireStop(ownerId: 'controller', ttlMs: 5000);
      expect(await native.pstate(unitHandle!), 'fenced');
      expect(await native.count('permit', where: "state='inUse'"), 0);
      expect(
        (await client.drain(
          barrierId: stop.data['barrierId'] as String,
          ownerId: 'controller',
          generation: stop.data['generation'] as int,
        )).code,
        'DrainedFenced',
      );
      http.release.complete();
      await failed;
      final after = (await queue.get(data.challengeId))!;
      expect(
        await f.base.store.db.query('v3_challenge_queue'),
        beforeRow,
        reason: 'no late ACK/retry/close field may change',
      );
      expect(after.state, ChallengeQueueState.receivedPending);
      expect(after.receivedRequestId, original.receivedRequestId);
      expect(after.owner, original.owner);
      expect(after.epoch, original.epoch);
      expect(after.receivedFailures, original.receivedFailures);
      expect(
        gate.activeNotBefore(now),
        isNull,
        reason: 'permission denial is not a storage failure',
      );
      expect(await native.count('participant', where: "state!='ended'"), 0);
      await client.releaseStop(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'controller',
        generation: stop.data['generation'] as int,
      );
      now = now.add(const Duration(minutes: 3));
      expect((await run()).handled, 1);
      expect(http.ids, [
        original.receivedRequestId,
        original.receivedRequestId,
      ]);
      expect(
        (await queue.get(data.challengeId))!.state,
        ChallengeQueueState.responsePending,
      );
    },
  );
}
