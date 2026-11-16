// slice_r2 retained requirements ported onto typed v2 + actual Kotlin host.
// No v1 FakeNative / evaluation fixture / CampaignStore / old manifest.
// Delivery is lost only AFTER the actual native reply (loss wrapper below);
// native state is read from host snapshot. Product files untouched.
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late ControlExecutor executor;
  late Directory directory;
  CommunityStore? store;
  var opens = 0;
  String? loseMethod;
  final loseBusiness = <String>{};
  var losses = 0;
  final businessByNonce = <String, String>{};
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final nonce = (args['ticket'] as Map)['intentNonce'] as String;
      businessByNonce[nonce] =
          (args['command'] as Map)['businessMethod'] as String;
    }
    final handle = (args['ticket'] ?? args['handle']) as Map?;
    final business = businessByNonce[handle?['intentNonce']];
    final result = await host.invoke(method, args);
    if (losses > 0 &&
        method == loseMethod &&
        (loseBusiness.isEmpty || loseBusiness.contains(business))) {
      losses--;
      throw StateError('delivery_lost_after_actual_native');
    }
    return result;
  }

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
    directory = await Directory.systemTemp.createTemp('retained-r2-');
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
    opens = 0;
    losses = 0;
    loseBusiness.clear();
    loseMethod = null;
    businessByNonce.clear();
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
      opens++;
      store ??= await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
        path: '${directory.path}/community.db',
        factory: databaseFactoryFfi,
      );
      await store!.setMeta('db_incarnation', _uuid);
      return _uuid;
    },
  ).run(endCapabilityOnFailure: true);
  Future<void> authority() async {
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
  }

  Future<void> write() =>
      M1fAuthBusinessUnits(
        client: client,
        newId: controlV2NewNonce,
        broker: broker,
      ).withUnit(_uuid, (execution) async {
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
            await tx.insert('probe', {'k': newUuidV4()});
          },
        );
      });

  test(
    'B1 bootstrap alone opens DB once, enters no driver, binds db uuid',
    () async {
      final result = await bootstrap();
      expect(result.status, ControlBootstrapStatus.ran);
      expect(opens, 1);
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      final status = await client.status();
      expect(status.data['boundDbUuid'], _uuid);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'B3 Held stop refuses driver entry with body 0 and no extra DB open',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final held = await client.execute(
        client.request(
          method: 'acquireStop',
          payload: {'ownerId': 'b3-owner', 'ttlMs': 5000},
          consumerOwner: controlV2NewNonce(),
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      expect(held.code, 'Held');
      var bodies = 0;
      final outcome = await executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          bodies++;
        },
      );
      expect(outcome.didRun, isFalse);
      expect(outcome.grant, 'Stopped');
      expect(bodies, 0);
      expect(opens, 1);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'reserveUnit requires a live driver parent; wrong parent creates nothing',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await expectLater(
        () => executor.withUnit(
          unit: 'U-C.local',
          dbUuid: _uuid,
          scope: null,
          parent: '00000000-0000-4000-8000-000000000099',
          body: (_, _) async {},
        ),
        throwsA(
          isA<ControlError>().having((e) => e.code, 'code', 'Invalid'),
        ),
      );
      expect((await snapshotRows())['participant'], 0);
      var drivers = 0;
      var children = 0;
      final outcome = await executor.withDriver(
        dbUuid: _uuid,
        body: (driver, _) async {
          drivers++;
          final child = await executor.withUnit(
            unit: 'U-C.local',
            dbUuid: _uuid,
            scope: null,
            parent: driver.handle,
            body: (_, _) async {
              children++;
            },
          );
          expect(child.didRun, isTrue);
        },
      );
      expect(outcome.didRun, isTrue);
      expect(drivers, 1);
      expect(children, 1);
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
    },
  );

  test(
    'lost driver allocation ACK retries the same intent; body runs after recovery',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      loseBusiness.add('enterOrCoalesceDriver');
      loseMethod = 'ackRequest';
      losses = 1;
      var bodies = 0;
      await expectLater(
        executor.withDriver(
          dbUuid: _uuid,
          body: (_, _) async {
            bodies++;
          },
        ),
        throwsStateError,
      );
      expect(bodies, 0);
      expect(losses, 0);
      expect(broker.pendingCleanups, isNotEmpty);
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect(
        businessByNonce.values.where((m) => m == 'enterOrCoalesceDriver'),
        hasLength(1),
      );
      final retry = await executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          bodies++;
        },
      );
      expect(retry.didRun, isTrue);
      expect(bodies, 1);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'lost status observation fails entry with body 0 and no stuck intent',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      loseBusiness.clear();
      loseMethod = 'status';
      losses = 1;
      var bodies = 0;
      await expectLater(
        executor.withDriver(
          dbUuid: _uuid,
          body: (_, _) async {
            bodies++;
          },
        ),
        throwsStateError,
      );
      expect(bodies, 0);
      expect(losses, 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 0);
      final retry = await executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          bodies++;
        },
      );
      expect(retry.didRun, isTrue);
      expect(bodies, 1);
    },
  );

  test(
    'lost allocation execute keeps a single orphaned intent; no duplicate reservation',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      loseBusiness.add('enterOrCoalesceDriver');
      loseMethod = 'executeRequest';
      losses = 1;
      var bodies = 0;
      Future<UnitOutcome<void>> attempt() => executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          bodies++;
        },
      );
      await expectLater(attempt(), throwsStateError);
      expect(bodies, 0);
      expect(losses, 0);
      // The native side committed once; Dart holds the lane instead of
      // silently minting a second reservation.
      expect(client.transport.pendingCount, 1);
      expect((await snapshotRows())['participant'], 1);
      // The repair unblocks the lane: the retry replays the SAME original
      // intent (resolveRequest returns the native stored reply), consumes and
      // ACKs it, and only then mints the fresh intent — one native driver,
      // no duplicate body.
      final retry = await attempt();
      expect(retry.didRun, isFalse);
      expect(bodies, 0);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 1);
      // The original abandoned reservation's registered cleanup is still owed.
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'lost enterUnit ACK preserves the original permission; body runs once',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      loseBusiness.add('enterUnit');
      loseMethod = 'ackRequest';
      losses = 1;
      await write();
      expect(losses, 0);
      expect(await store!.db.query('probe'), hasLength(1));
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      // Driver enter + child enter: two intents, same-intent retry mints none.
      expect(
        businessByNonce.values.where((m) => m == 'enterUnit'),
        hasLength(2),
      );
    },
  );

  test(
    'open write permit makes end Busy; participant stays Running until permit closes',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      // One consumer owns every intent on this handle, like the executor does.
      final consumer = controlV2NewNonce();
      OperationRecord? owner;
      Future<ControlReply> raw(
        String method,
        Map<String, Object?> payload,
      ) => client.execute(
        client.request(
          method: method,
          payload: payload,
          consumerOwner: consumer,
          consume: (request, reply) {
            if (method == 'enterOrCoalesceDriver' &&
                reply.code == 'Reserved') {
              owner = broker.adoptReservation(
                reply.data['handle'] as String,
                _uuid,
                OpKind.driver,
                consumerOwner: consumer,
              );
              owner!.allocationIntent = request;
              return ControlConsumption.reservationOwned;
            }
            return ControlConsumption.observed;
          },
        ),
      );
      expect(
        (await raw('enterOrCoalesceDriver', {'dbUuid': _uuid})).code,
        'Reserved',
      );
      final handle = owner!.resourceId!;
      expect(
        (await raw('enterUnit', {'handle': handle})).code,
        'Running',
      );
      final begin = await raw('beginWrite', {
        'handle': handle,
        'dbUuid': _uuid,
      });
      expect(begin.code, 'Granted');
      final permitId = begin.data['permitId'] as String;
      expect(
        (await raw('enterWrite', {'permitId': permitId})).code,
        'InUse',
      );
      // Busy is not success: the participant is still Running.
      expect((await raw('end', {'handle': handle})).code, 'Busy');
      expect((await snapshotRows())['participant'], 1);
      expect(
        (await raw('actualTxnEnd', {'permitId': permitId})).code,
        'Closed',
      );
      // The executor's own close is the single terminal end (a second raw
      // end would race the native GC of the Ended row).
      expect(await executor.closeParticipant(owner!, 'yield'), isTrue);
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'closeProtected single failure retries the same intent; repeated failure keeps CleanupPending',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      Future<(M1fAuthProtection, AuthProtectedGrant)> protect() async {
        final protection = M1fAuthProtection(client: client, broker: broker);
        final grant = await protection.enterProtection(
          _uuid,
          AuthProtectionKind.communityPrepare,
          controlV2NewNonce(),
        );
        var ran = 0;
        await protection.runActual(grant, () async {
          ran++;
        });
        expect(ran, 1);
        return (protection, grant);
      }

      // One lost delivery is retried on the same intent and still closes.
      final (firstProtection, firstGrant) = await protect();
      loseBusiness.add('closeProtected');
      loseMethod = 'executeRequest';
      losses = 1;
      await firstProtection.actualProtectedEnd(firstGrant);
      expect(losses, 0);
      expect(
        businessByNonce.values.where((m) => m == 'closeProtected'),
        hasLength(1),
      );
      expect(broker.pendingCleanups, isEmpty);
      await firstProtection.releaseBarrier(firstGrant);
      expect((await snapshotRows())['permit'], 0);

      // Repeated delivery failure (past the same-intent retry budget) keeps
      // CleanupPending on the original op, then the same intent retries to
      // Closed and the barrier releases.
      businessByNonce.clear();
      final (protection, grant) = await protect();
      loseMethod = 'ackRequest';
      losses = 3;
      await expectLater(
        protection.actualProtectedEnd(grant),
        throwsStateError,
      );
      expect(losses, 0);
      expect(broker.pendingCleanups, isNotEmpty);
      expect(
        broker.pendingCleanups.any((op) => op.kind == OpKind.protected),
        isTrue,
      );
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect(
        businessByNonce.values.where((m) => m == 'closeProtected'),
        hasLength(1),
      );
      await protection.releaseBarrier(grant);
      final rows = await snapshotRows();
      expect(rows['permit'], 0);
      expect(rows['barrier'], 0);
      expect(rows['operation_receipt'], 0);
      expect(rows['request_head'], 0);
    },
  );

  test(
    'revoked driver is Fenced: enter is observed, body 0, reservation still ends',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      OperationRecord? owner;
      final consumer = controlV2NewNonce();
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
      expect(
        (await client.execute(
          client.request(
            method: 'enterUnit',
            payload: {'handle': handle},
            consumerOwner: consumer,
            consume: (_, _) => ControlConsumption.observed,
          ),
        )).code,
        'Running',
      );
      final revoked = await client.execute(
        client.request(
          method: 'revoke',
          payload: {'handle': handle},
          consumerOwner: consumer,
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      expect(revoked.code, 'Fenced');
      var bodies = 0;
      final outcome = await executor.withReservedUnit(
        handle: handle,
        dbUuid: _uuid,
        scope: null,
        isDriver: true,
        reserved: owner,
        body: (_, _) async {
          bodies++;
        },
      );
      expect(outcome.didRun, isFalse);
      expect(outcome.grant, 'Fenced');
      expect(bodies, 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'second enter on the same reservation is an Observer skip; original ends once',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      var outer = 0;
      var inner = 0;
      var innerGrants = <String>[];
      final outcome = await executor.withDriver(
        dbUuid: _uuid,
        body: (driver, _) async {
          outer++;
          final second = await executor.withReservedUnit(
            handle: driver.handle,
            dbUuid: _uuid,
            scope: null,
            isDriver: true,
            reserved: broker.active(driver.handle),
            body: (_, _) async {
              inner++;
            },
          );
          innerGrants.add(second.grant);
          expect(second.didRun, isFalse);
        },
      );
      expect(outcome.didRun, isTrue);
      expect(outer, 1);
      expect(inner, 0);
      expect(innerGrants, ['Observer']);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'foreign handle without reservation is an Observer skip; native untouched',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      OperationRecord? owner;
      final consumer = controlV2NewNonce();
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
      var bodies = 0;
      final outcome = await executor.withReservedUnit(
        handle: handle,
        dbUuid: _uuid,
        scope: null,
        isDriver: true,
        reserved: null,
        body: (_, _) async {
          bodies++;
        },
      );
      expect(outcome.didRun, isFalse);
      expect(outcome.grant, 'Observer');
      expect(bodies, 0);
      // Nobody else's execution was ended by the observation.
      expect((await snapshotRows())['participant'], 1);
      expect(client.transport.pendingCount, 0);
      expect(await executor.closeParticipant(owner!, 'yield'), isTrue);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'Busy end persists: UnitCleanupPending, participant Running, then retry ends',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      // Open a write permit inside the unit body and leave it open, so the
      // driver's own end stays Busy until the permit closes.
      final consumer = controlV2NewNonce();
      OperationRecord? driver;
      final alloc = client.request(
        method: 'enterOrCoalesceDriver',
        payload: {'dbUuid': _uuid},
        consumerOwner: consumer,
        consume: (request, reply) {
          if (reply.code != 'Reserved') {
            return ControlConsumption.observed;
          }
          driver = broker.adoptReservation(
            reply.data['handle'] as String,
            _uuid,
            OpKind.driver,
            consumerOwner: consumer,
          );
          driver!.allocationIntent = request;
          return ControlConsumption.reservationOwned;
        },
      );
      expect((await client.execute(alloc)).code, 'Reserved');
      Future<ControlReply> raw(
        String method,
        Map<String, Object?> payload,
      ) => client.execute(
        client.request(
          method: method,
          payload: payload,
          consumerOwner: consumer,
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      var bodies = 0;
      String? permitId;
      await expectLater(
        executor.withReservedUnit(
          handle: driver!.resourceId!,
          dbUuid: _uuid,
          scope: null,
          isDriver: true,
          reserved: driver,
          body: (_, _) async {
            bodies++;
            final begin = await client.execute(
              client.request(
                method: 'beginWrite',
                payload: {
                  'handle': driver!.resourceId!,
                  'dbUuid': _uuid,
                },
                consumerOwner: consumer,
                consume: (_, reply) {
                  if (reply.code == 'Granted') {
                    permitId = reply.data['permitId'] as String;
                  }
                  return ControlConsumption.observed;
                },
              ),
            );
            expect(begin.code, 'Granted');
            expect(permitId, isNotNull);
            expect(
              (await client.execute(
                client.request(
                  method: 'enterWrite',
                  payload: {'permitId': permitId},
                  consumerOwner: consumer,
                  consume: (_, _) => ControlConsumption.observed,
                ),
              )).code,
              'InUse',
            );
          },
        ),
        throwsA(isA<UnitCleanupPending>()),
      );
      expect(bodies, 1);
      // The participant was not ended: still present, cleanup still owed.
      expect((await snapshotRows())['participant'], 1);
      expect(broker.pendingCleanups, isNotEmpty);
      expect(
        broker.pendingCleanups.any((op) => op.kind == OpKind.driver),
        isTrue,
      );
      expect((await snapshotRows())['permit'], 1);
      await raw('actualTxnEnd', {'permitId': permitId});
      // Record the natively confirmed permit close the way the write port
      // does: dropping it from the driver's children invalidates the stale
      // Busy close intent, so the retry observes the native state fresh.
      final permitOp = broker.adoptReservation(
        permitId!,
        _uuid,
        OpKind.write,
        parent: broker.active(driver!.resourceId!),
        consumerOwner: consumer,
      );
      expect(permitOp, isNotNull);
      broker.markClosed(permitOp!);
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect((await snapshotRows())['participant'], 0);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'finishDriverWithoutPlan Busy retries to Ended after the permit closes',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final consumer = controlV2NewNonce();
      String? handle;
      Future<ControlReply> raw(
        String method,
        Map<String, Object?> payload,
      ) => client.execute(
        client.request(
          method: method,
          payload: payload,
          consumerOwner: consumer,
          consume: (request, reply) {
            if (method == 'enterOrCoalesceDriver' &&
                reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
            return ControlConsumption.observed;
          },
        ),
      );
      await raw('enterOrCoalesceDriver', {'dbUuid': _uuid});
      await raw('enterUnit', {'handle': handle!});
      final begin = await raw('beginWrite', {
        'handle': handle!,
        'dbUuid': _uuid,
      });
      expect(begin.code, 'Granted');
      expect(
        (await raw('enterWrite', {
          'permitId': begin.data['permitId'],
        })).code,
        'InUse',
      );
      final finish = await raw('finishDriverWithoutPlan', {
        'handle': handle!,
        'resourcesEnded': true,
        'outcome': 'yield',
      });
      expect(finish.code, 'Busy');
      expect((await snapshotRows())['participant'], 1);
      expect(
        (await raw('actualTxnEnd', {
          'permitId': begin.data['permitId'],
        })).code,
        'Closed',
      );
      expect(
        (await raw('finishDriverWithoutPlan', {
          'handle': handle!,
          'resourcesEnded': true,
          'outcome': 'yield',
        })).code,
        'Ended',
      );
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'repeated actualTxnEnd failure keeps the permit CleanupPending, not masked',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      loseMethod = 'ackRequest';
      loseBusiness.add('actualTxnEnd');
      losses = 3;
      // The outer unit sees the failure, but the permit's own duty stays
      // visible in the broker instead of being masked by the unit end.
      // The unit cannot end while its permit resolution is unconfirmed, so
      // the whole chain (permit, unit, driver) owes cleanup and nothing
      // ended silently. The SQL already committed before the failure.
      await expectLater(write(), throwsA(isA<UnitCleanupPending>()));
      expect(losses, 0);
      expect(await store!.db.query('probe'), hasLength(1));
      expect((await snapshotRows())['participant'], 2);
      expect(
        broker.pendingCleanups.any((op) => op.kind == OpKind.write),
        isTrue,
        reason: 'the permit itself owes cleanup, not only the outer unit',
      );
      expect(
        broker.pendingCleanups.any((op) => op.kind == OpKind.unit),
        isTrue,
      );
      // The unconfirmed intent itself still holds its lane: nothing was
      // dropped, nothing was duplicated.
      expect(client.transport.pendingCount, 1);
      loseMethod = null;
      loseBusiness.clear();
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
    },
  );

  test(
    'repeated enterWrite failure keeps CleanupPending; recovery runs the SQL',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      loseMethod = 'ackRequest';
      loseBusiness.add('enterWrite');
      losses = 3;
      await expectLater(write(), throwsA(isA<UnitCleanupPending>()));
      expect(losses, 0);
      // The body never ran: no SQL was written, and both the permit and the
      // units that depended on it still owe cleanup.
      expect(await store!.db.query('probe'), isEmpty);
      expect(
        broker.pendingCleanups.any((op) => op.kind == OpKind.write),
        isTrue,
      );
      expect(broker.pendingCleanups.length, greaterThanOrEqualTo(2));
      loseMethod = null;
      loseBusiness.clear();
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      // A fresh write works after recovery; nothing was half-applied.
      await write();
      expect(await store!.db.query('probe'), hasLength(1));
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'abandonWrite closes a never-entered permit without running SQL',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final consumer = controlV2NewNonce();
      Future<ControlReply> raw(
        String method,
        Map<String, Object?> payload,
      ) => client.execute(
        client.request(
          method: method,
          payload: payload,
          consumerOwner: consumer,
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      String? driverHandle;
      final alloc = await client.execute(
        client.request(
          method: 'enterOrCoalesceDriver',
          payload: {'dbUuid': _uuid},
          consumerOwner: consumer,
          consume: (_, reply) {
            if (reply.code == 'Reserved') {
              driverHandle = reply.data['handle'] as String;
            }
            return ControlConsumption.observed;
          },
        ),
      );
      expect(alloc.code, 'Reserved');
      expect(driverHandle, isNotNull);
      await raw('enterUnit', {'handle': driverHandle!});
      final begin = await raw('beginWrite', {
        'handle': driverHandle!,
        'dbUuid': _uuid,
      });
      expect(begin.code, 'Granted');
      expect(
        (await raw('abandonWrite', {
          'permitId': begin.data['permitId'],
        })).code,
        'Closed',
      );
      expect((await raw('end', {'handle': driverHandle!})).code, 'Ended');
      final rows = await snapshotRows();
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
    },
  );

  test(
    'releaseStop Busy is not released: barrier stays Held until the permit closes',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final protection = M1fAuthProtection(client: client, broker: broker);
      final consumer = controlV2NewNonce();
      final grant = await protection.enterProtection(
        _uuid,
        AuthProtectionKind.communityPrepare,
        consumer,
      );
      // An untracked second protection permit keeps the native barrier busy.
      // Same barrier owner/generation/consumer so the native side accepts it.
      // The tracked permit is closed first: only one protection permit can
      // be open at a time.
      var bodies = 0;
      await protection.runActual(grant, () async {
        bodies++;
      });
      await protection.actualProtectedEnd(grant);
      String? rawPermit;
      final begin = await client.execute(
        client.request(
          method: 'beginProtected',
          payload: {
            'barrierId': grant.barrierId,
            'ownerId': grant.ownerId,
            'generation': grant.barrierGeneration,
            'dbUuid': _uuid,
            'kind': 'community_prepare',
          },
          consumerOwner: consumer,
          consume: (_, reply) {
            if (reply.code == 'Granted') {
              rawPermit = reply.data['permitId'] as String;
            }
            return ControlConsumption.observed;
          },
        ),
      );
      expect(begin.code, 'Granted');
      expect(rawPermit, isNotNull);
      final enterRaw = await client.execute(
        client.request(
          method: 'enterProtected',
          payload: {'permitId': rawPermit!},
          consumerOwner: consumer,
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      expect(enterRaw.code, 'InUse');
      // The tracked permit is closed but the native barrier still sees the
      // raw open permit: a real Busy, not a Dart-side refusal.
      await expectLater(
        protection.releaseBarrier(grant),
        throwsA(
          isA<AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'barrier_release_pending',
          ),
        ),
      );
      expect((await snapshotRows())['barrier'], 1);
      // Same intent retried by _original: no fresh intent was minted.
      expect(
        businessByNonce.values.where((m) => m == 'releaseStop'),
        hasLength(1),
      );
      expect(broker.pendingCleanups, isEmpty);
      // Close the raw permit and record it the way the tracked close does, so
      // the barrier version invalidates the stale Busy intent.
      final barrierOp = broker.active(grant.barrierId);
      expect(barrierOp, isNotNull);
      final rawOp = broker.adoptReservation(
        rawPermit!,
        _uuid,
        OpKind.protected,
        parent: barrierOp,
        consumerOwner: consumer,
      );
      expect(rawOp, isNotNull);
      final closeRaw = await client.execute(
        client.request(
          method: 'closeProtected',
          payload: {'permitId': rawPermit!},
          consumerOwner: consumer,
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      expect(closeRaw.code, 'Closed');
      broker.markClosed(rawOp!);
      await protection.releaseBarrier(grant);
      expect(bodies, 1);
      final rows = await snapshotRows();
      expect(rows['barrier'], 0);
      expect(rows['permit'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'second enterWrite on the same permit is observed-only; a foreign permit is refused without native effect',
    () async {
      await bootstrap();
      await authority();
      await M1fAuthBusinessUnits(
        client: client,
        newId: controlV2NewNonce,
        broker: broker,
      ).withUnit(_uuid, (execution) async {
        final port = execution.port;
        final reserved = await port.beginWrite();
        expect(reserved.granted, isTrue);
        expect(reserved.replayed, isFalse);
        final first = await port.enterWrite(reserved.permitId);
        expect(first.grant, AuthNativeGrant.firstExecution);
        expect(first.replayed, isFalse);
        int enters() => businessByNonce.values
            .where((m) => m == 'enterWrite')
            .length;
        expect(enters(), 1);
        // The same permit entered again is Dart-side only: observed, replayed,
        // body runs zero times, and no second native intent is minted.
        final second = await port.enterWrite(reserved.permitId);
        expect(second.grant, AuthNativeGrant.observed);
        expect(second.replayed, isTrue);
        expect(enters(), 1);
        // A permit no owner holds is refused before any native call.
        await expectLater(
          port.enterWrite(controlV2NewNonce()),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'permit_not_owned',
            ),
          ),
        );
        expect(enters(), 1);
        // The original entry still owns the close: one actual end, permit gone.
        await port.runActual(reserved.permitId, () async => 7);
        await port.actualTxnEnd(reserved.permitId);
      });
      final rows = await snapshotRows();
      expect(rows['permit'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );

  test(
    'revoke keeps the earlier write: next write refused, prior rows stay',
    () async {
      await bootstrap();
      await authority();
      // The refusal half (raw beginWrite on the fenced driver -> Stopped,
      // tx 0) is pinned by the integration test 'revoked driver refuses the
      // next write'. Here: a committed write survives the revoke and the
      // teardown keeps the unit duty instead of masking it.
      Object? err;
      try {
        await M1fAuthBusinessUnits(
          client: client,
          newId: controlV2NewNonce,
          broker: broker,
        ).withUnit(_uuid, (execution) async {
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
              await tx.insert('probe', {'k': 'kept'});
            },
          );
          expect(await store!.db.query('probe'), hasLength(1));
          final unitOp = broker.active(execution.identity.handle)!;
          final consumer = unitOp.consumerOwner!;
          final driverHandle = unitOp.parent!.resourceId!;
          final revoked = await client.execute(
            client.request(
              method: 'revoke',
              payload: {'handle': driverHandle},
              consumerOwner: consumer,
              consume: (_, _) => ControlConsumption.observed,
            ),
          );
          expect(revoked.code, 'Fenced');
        });
      } catch (e) {
        err = e;
      }
      expect(err, isA<UnitCleanupPending>());
      final probe = await store!.db.query('probe');
      expect(probe, hasLength(1));
      expect(probe.single['k'], 'kept');
      expect(broker.pendingCleanups.any((op) => op.kind == OpKind.unit), isTrue);
    },
  );
}
