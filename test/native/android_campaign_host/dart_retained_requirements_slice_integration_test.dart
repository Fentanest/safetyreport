// slice_integration retained requirements ported onto typed v2 + actual host.
// T33 detach/stop join, revoke-then-write refusal, bound-mismatch refusal,
// and two-owner Coalesced. Trigger scheduler paths are retired products.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _uuid = '30000000-0000-4000-8000-000000000002';
const _otherUuid = '40000000-0000-4000-8000-000000000003';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late ControlExecutor executor;
  late Directory directory;
  CommunityStore? store;
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) => host.invoke(method, args);

  Future<Map<String, Object?>> snapshotRows() async =>
      ((await host.command({'op': 'snapshot'}))['rows'] as Map)
          .cast<String, Object?>();

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
      );
    }
    sqfliteFfiInit();
    host = await ControlV2NativeProcess.start(executable);
    directory = await Directory.systemTemp.createTemp('retained-int-');
    broker = OwnershipBroker();
    client = CampaignControlClient(
      invoke,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    executor = ControlExecutor(
      control: client,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
  });
  tearDown(() async {
    AuthControlSharing.unbind();
    if (store != null) {
      await CommunityStore.closeForTest(store!.path);
      store = null;
    }
    await host.close();
    await directory.delete(recursive: true);
  });
  Future<ControlBootstrapResult> bootstrap() => AuthControlBootstrap(
    firstBind: FixtureFirstBind(),
    client: client,
    broker: broker,
    newId: controlV2NewNonce,
    bootstrapDb: () async {
      store ??= await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
        path: '${directory.path}/community.db',
        factory: databaseFactoryFfi,
      );
      await store!.setMeta('db_incarnation', _uuid);
      return _uuid;
    },
  ).run(endCapabilityOnFailure: true);
  Future<ControlReply> raw(
    String method,
    Map<String, Object?> payload,
    String consumer,
    void Function(ControlV2Result)? onReply,
  ) => client.execute(
    client.request(
      method: method,
      payload: payload,
      consumerOwner: consumer,
      consume: (_, reply) {
        onReply?.call(reply);
        return ControlConsumption.observed;
      },
    ),
  );

  test(
    'T33 detached driver joins after revoke: drain observes Fenced, end closes after body',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final consumer = controlV2NewNonce();
      OperationRecord? owner;
      final alloc = client.request(
        method: 'enterOrCoalesceDriver',
        payload: {'dbUuid': _uuid},
        consumerOwner: consumer,
        consume: (request, reply) {
          if (reply.code != 'Reserved') {
            return ControlConsumption.observed;
          }
          owner = broker.adoptReservation(
            reply.data['handle'] as String,
            _uuid,
            OpKind.driver,
            consumerOwner: consumer,
          );
          owner!.allocationIntent = request;
          return ControlConsumption.reservationOwned;
        },
      );
      expect((await client.execute(alloc)).code, 'Reserved');
      final handle = owner!.resourceId!;
      final gate = Completer<void>();
      final bodyEntered = Completer<void>();
      var bodies = 0;
      final running = executor.withReservedUnit(
        handle: handle,
        dbUuid: _uuid,
        scope: null,
        isDriver: true,
        reserved: owner,
        body: (_, _) async {
          bodies++;
          bodyEntered.complete();
          await gate.future;
        },
      );
      // Wait for the body itself (signal, not a 200 × 10 ms polling budget that ran out under load with the op
      // still awaitEnter). If the unit ends without a body, the phase check below reports it.
      await Future.any<void>([bodyEntered.future, running.then((_) {})]);
      expect(
        broker.active(handle)?.phase,
        OpPhase.actualRunning,
        reason: 'the body must be reached before detach',
      );
      // External detach is only a revoke request: the running body is kept.
      expect(
        (await raw('revoke', {'handle': handle}, consumer, null)).code,
        'Fenced',
      );
      String? barrierId;
      var generation = 0;
      // One consumer owns the whole barrier lifecycle, like the product.
      final stopConsumer = controlV2NewNonce();
      final held = await raw('acquireStop', {
        'ownerId': 't33',
        'ttlMs': 5000,
      }, stopConsumer, (reply) {
        barrierId = reply.data['barrierId'] as String?;
        generation = reply.data['generation'] as int? ?? 0;
      });
      expect(held.code, 'Held');
      final drained = await raw('drain', {
        'barrierId': barrierId,
        'ownerId': 't33',
        'generation': generation,
      }, stopConsumer, null);
      expect(drained.code, 'DrainedFenced');
      gate.complete();
      final outcome = await running;
      expect(outcome.didRun, isTrue);
      expect(bodies, 1);
      expect((await snapshotRows())['participant'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect(
        (await raw('releaseStop', {
          'barrierId': barrierId,
          'ownerId': 't33',
          'generation': generation,
        }, stopConsumer, null)).code,
        'Released',
      );
    },
  );

  test(
    'revoked driver refuses the next write: permit Stopped, no SQL',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final consumer = controlV2NewNonce();
      String? handle;
      await raw('enterOrCoalesceDriver', {'dbUuid': _uuid}, consumer, (reply) {
        if (reply.code == 'Reserved') {
          handle = reply.data['handle'] as String;
        }
      });
      expect(
        (await raw('enterUnit', {'handle': handle!}, consumer, null)).code,
        'Running',
      );
      expect(
        (await raw('revoke', {'handle': handle!}, consumer, null)).code,
        'Fenced',
      );
      expect(
        (await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer, null)).code,
        'Stopped',
      );
      expect((await snapshotRows())['participant'], 1);
      expect((await snapshotRows())['permit'], 0);
      expect(
        (await raw('end', {'handle': handle!}, consumer, null)).code,
        'Ended',
      );
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'bound-mismatched write is refused before any SQL runs',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await store!.db.execute(AuthCommitFence.schema);
      await store!.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
      await store!.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': _uuid,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'A',
        'login_instance': 'A-1',
      });
      await expectLater(
        M1fAuthBusinessUnits(
          client: client,
          newId: controlV2NewNonce,
          broker: broker,
        ).withUnit(_otherUuid, (_) async {}),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(await store!.db.query('probe'), isEmpty);
      expect((await snapshotRows())['participant'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'receipts do not grow with shared entries: consumed and acked work leaves no rows',
    () async {      // d124's old-ledger receipt pile-up is structurally gone: the typed
      // transport retires intents on ack and the native host deletes the
      // receipt rows, with the contract rowLimit as the backstop.
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await store!.db.execute(AuthCommitFence.schema);
      await store!.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
      await store!.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': _uuid,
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
      for (var i = 0; i < 20; i++) {
        await units.withUnit(_uuid, (execution) async {
          final fence = AuthCommitFence(store: store!, dbUuid: _uuid);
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
              await tx.insert('probe', {'k': 'k-$i'});
            },
          );
        });
      }
      expect(await store!.db.query('probe'), hasLength(20));
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
      expect(rows['operation_receipt'], 0);
      expect(rows['request_head'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
    // Twenty sequential full-stack writes take ~40s on the real host; the
    // default 30s test timeout is too short for this volume by design.
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a second owner coalesces while the first driver runs',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final other = OwnershipBroker();
      final second = ControlExecutor(
        control: client,
        newRequestId: controlV2NewNonce,
        broker: other,
      );
      var first = 0;
      var again = 0;
      final outcome = await executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          first++;
          final coalesced = await second.withDriver(
            dbUuid: _uuid,
            body: (_, _) async {
              again++;
            },
          );
          expect(coalesced.didRun, isFalse);
          expect(coalesced.grant, 'Coalesced');
        },
      );
      expect(outcome.didRun, isTrue);
      expect(first, 1);
      expect(again, 0);
      expect(other.pendingCleanups, isEmpty);
      expect((await snapshotRows())['participant'], 0);
    },
  );
}
