// Explicit actual Kotlin/JDBC host. No skip or test-ledger fallback.
import 'dart:io';
import 'dart:async';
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
import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _uuid = '30000000-0000-4000-8000-000000000002';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late Directory directory;
  CommunityStore? store;
  var opens = 0;
  String? loseBusiness, loseMethod;
  var losses = 0;
  final businessByNonce = <String, String>{};
  void Function(String?, String)? afterReply;
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final nonce = (args['ticket'] as Map)['intentNonce'] as String;
      businessByNonce[nonce] =
          (args['command'] as Map)['businessMethod'] as String;
    }
    final handle = (args['handle'] ?? args['ticket']) as Map?;
    final business = businessByNonce[handle?['intentNonce']];
    final result = await host.invoke(method, args);
    afterReply?.call(business, method);
    if (losses > 0 && business == loseBusiness && method == loseMethod) {
      losses--;
      throw StateError('delivery_lost_after_actual_native');
    }
    return result;
  }

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
      );
    }
    sqfliteFfiInit();
    host = await ControlV2NativeProcess.start(executable);
    directory = await Directory.systemTemp.createTemp('retained-source-');
    broker = OwnershipBroker();
    client = CampaignControlClient(
      invoke,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    opens = 0;
    losses = 0;
    loseBusiness = null;
    loseMethod = null;
    businessByNonce.clear();
    afterReply = null;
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
    'retained public bootstrap/unit/write/actual end matches actual Kotlin consumer ownership',
    () async {
      final result = await bootstrap();
      expect(result.status, ControlBootstrapStatus.ran);
      expect(opens, 1);
      await authority();
      await write();
      expect(await store!.db.query('probe'), hasLength(1));
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      final snapshot = await host.command({'op': 'snapshot'});
      final rows = snapshot['rows'] as Map;
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
      expect(rows['barrier'], 0);
      expect(rows['request_head'], 0);
      expect(rows['operation_receipt'], 0);
    },
  );

  test(
    'retained public protection closes and releases the original consumer',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final protection = M1fAuthProtection(client: client, broker: broker);
      final grant = await protection.enterProtection(
        _uuid,
        AuthProtectionKind.communityPrepare,
        controlV2NewNonce(),
      );
      var bodies = 0;
      await protection.runActual(grant, () async {
        bodies++;
      });
      await protection.actualProtectedEnd(grant);
      await protection.releaseBarrier(grant);
      expect(bodies, 1);
      expect(broker.pendingCleanups, isEmpty);
      final rows = (await host.command({'op': 'snapshot'}))['rows'] as Map;
      expect(rows['permit'], 0);
      expect(rows['barrier'], 0);
      expect(rows['operation_receipt'], 0);
      expect(rows['request_head'], 0);
    },
  );
  for (final method in ['beginWrite', 'enterWrite', 'actualTxnEnd']) {
    test(
      'actual $method ACK delivery loss preserves original consumed permission and cleanup',
      () async {
        expect((await bootstrap()).status, ControlBootstrapStatus.ran);
        await authority();
        loseBusiness = method;
        loseMethod = 'ackRequest';
        losses = 1;
        await write();
        expect(await store!.db.query('probe'), hasLength(1));
        expect(losses, 0);
        expect(client.transport.pendingCount, 0);
        expect(broker.pendingCleanups, isEmpty);
        expect(businessByNonce.values.where((m) => m == method), hasLength(1));
      },
    );
  }
  test(
    'lost first enterWrite execute is replay-only; real SQL body zero',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      loseBusiness = 'enterWrite';
      loseMethod = 'executeRequest';
      losses = 1;
      await expectLater(write(), throwsA(isA<AuthFenceWait>()));
      expect(await store!.db.query('probe'), isEmpty);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      final rows = (await host.command({'op': 'snapshot'}))['rows'] as Map;
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
    },
  );
  test(
    'lost bootstrap execute never opens DB and resolves original capability cleanup',
    () async {
      loseBusiness = 'beginBootstrap';
      loseMethod = 'executeRequest';
      losses = 1;
      final first = await bootstrap();
      expect(first.status, ControlBootstrapStatus.unavailable);
      expect(opens, 0);
      expect(broker.pendingCleanups, isNotEmpty);
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      expect(opens, 1);
    },
  );
  test(
    'releaseStop ACK loss retains same original consumer/intent until confirmed',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final protection = M1fAuthProtection(client: client, broker: broker);
      final grant = await protection.enterProtection(
        _uuid,
        AuthProtectionKind.communityPrepare,
        controlV2NewNonce(),
      );
      await protection.runActual(grant, () async {});
      await protection.actualProtectedEnd(grant);
      loseBusiness = 'releaseStop';
      loseMethod = 'ackRequest';
      losses = 3;
      await expectLater(protection.releaseBarrier(grant), throwsStateError);
      expect(broker.pendingCleanups, isNotEmpty);
      expect(client.transport.pendingCount, 1);
      expect(
        businessByNonce.values.where((m) => m == 'releaseStop'),
        hasLength(1),
      );
      await broker.retryPendingCleanups();
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect(
        businessByNonce.values.where((m) => m == 'releaseStop'),
        hasLength(1),
      );
    },
  );
  test(
    'sealing while enterUnit ACK is in flight prevents original body start',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      final session = broker.bindWorkerSession(WorkerMode.legacy)!;
      afterReply = (business, method) {
        if (business == 'enterUnit' && method == 'ackRequest') {
          session.finishPhase = WorkerFinishPhase.finishPending;
        }
      };
      await expectLater(write(), throwsA(isA<AuthFenceWait>()));
      expect(await store!.db.query('probe'), isEmpty);
      expect(client.transport.pendingCount, 0);
      expect(broker.pendingCleanups, isEmpty);
      final rows = (await host.command({'op': 'snapshot'}))['rows'] as Map;
      expect(rows['participant'], 0);
      expect(rows['permit'], 0);
    },
  );
  test(
    'original manager source closes actual engine root; late ordinary status never reopens it',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      await write();
      final result = await broker.prepareOwnedCompletion(
        broker.nativeCompletionBinding,
      );
      expect(result.state, OwnedCompletionState.ready, reason: result.reason);
      expect(store!.db.isOpen, isFalse);
      final proof = result.proof!;
      final firstClose = client.transport.finishOwnedScope(proof);
      final joinedClose = client.transport.finishOwnedScope(proof);
      expect(identical(firstClose, joinedClose), isTrue);
      final ack = await firstClose;
      expect(identical(await joinedClose, ack), isTrue);
      expect(ack.completionId, proof.completionId);
      final snapshot = await host.command({'op': 'snapshot'});
      expect(snapshot['rootCount'], 0);
      final rows = snapshot['rows'] as Map;
      expect(rows['request_stream'], 0);
      expect(rows['request_producer'], 0);
      await expectLater(client.status(), throwsA(isA<ControlError>()));
      expect((await host.command({'op': 'snapshot'}))['rootCount'], 0);
    },
  );
  test(
    'owned lifecycle reply loss retries the same private proof and native cached close',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      await authority();
      await write();
      final result = await broker.prepareOwnedCompletion(
        broker.nativeCompletionBinding,
      );
      expect(result.state, OwnedCompletionState.ready, reason: result.reason);
      final proof = result.proof!;
      host.dropReply = 'finishOwnedScope';
      await expectLater(
        client.transport.finishOwnedScope(proof),
        throwsStateError,
      );
      expect((await host.command({'op': 'snapshot'}))['rootCount'], 0);
      final again = await broker.prepareOwnedCompletion(
        broker.nativeCompletionBinding,
      );
      expect(identical(again.proof, proof), isTrue);
      final ack = await client.transport.finishOwnedScope(proof);
      expect(ack.completionId, proof.completionId);
      final other = OwnershipBroker();
      var foreignCalls = 0;
      final foreign = other.controlTransport(
        invoke: (method, args) async {
          foreignCalls++;
          throw StateError('foreign_rpc');
        },
      );
      await expectLater(
        foreign.finishOwnedScope(proof),
        throwsA(isA<ControlV2Wait>()),
      );
      expect(foreignCalls, 0);
    },
  );
  test(
    'never-attached worker source proves unused without any v2 ledger call',
    () async {
      await host.command({
        'op': 'new_session',
        'kind': 'worker',
        'task': 'community-upload-wake-v3',
      });
      final ready = await host.command({'op': 'worker.ready'});
      broker.observeWorkerReady(ready);
      final worker = broker.bindWorkerSession(WorkerMode.legacy)!;
      final result = await broker.prepareOwnedCompletion(
        broker.nativeCompletionBinding,
        worker: worker,
      );
      expect(
        result.state,
        OwnedCompletionState.noControlScope,
        reason: result.reason,
      );
      expect(result.proof!.unused, isTrue);
      expect(opens, 0);
      final packet = result.proof!.workerFinishArgs('not_eligible');
      var reply = await host.command({'op': 'worker.finish', 'args': packet});
      if (reply['code'] == 'CompletionPending') {
        await host.command({'op': 'currentSession'});
        reply = await host.command({'op': 'worker.finish', 'args': packet});
      }
      expect(reply, {
        'sessionId': result.proof!.binding.sessionId,
        'completionId': result.proof!.completionId,
        'control': 'unused',
      });
      final snapshot = await host.command({'op': 'snapshot'});
      expect(snapshot['rows'], isNull);
      expect(
        host.directory.listSync().whereType<File>().where(
          (f) => f.path.endsWith('.db'),
        ),
        isEmpty,
      );
    },
  );
  test(
    'lost original status is resolved against its original engine and never inferred unused',
    () async {
      host.dropReply = 'status';
      await expectLater(client.status(), throwsStateError);
      expect(broker.nativeCompletionBinding, isNull);
      final result = await broker.prepareOwnedCompletion(null);
      expect(result.state, OwnedCompletionState.ready, reason: result.reason);
      expect(result.proof!.unused, isFalse);
      expect(opens, 0);
      await client.transport.finishOwnedScope(result.proof!);
      expect((await host.command({'op': 'snapshot'}))['rootCount'], 0);
    },
  );
  test(
    'owned completion joins original raw child before actual participant and root collection',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      final entered = Completer<void>(), raw = Completer<void>();
      final actual =
          M1fAuthBusinessUnits(
            client: client,
            newId: controlV2NewNonce,
            broker: broker,
          ).withUnit<void>(_uuid, (execution) async {
            await execution.runActual(() {
              entered.complete();
              return raw.future;
            });
          });
      await entered.future;
      var completed = false;
      final finish = broker
          .prepareOwnedCompletion(broker.nativeCompletionBinding)
          .then((value) {
            completed = true;
            return value;
          });
      final before = await host.command({'op': 'snapshot'});
      expect(completed, isFalse);
      expect(before['rootCount'], 1);
      expect((before['rows'] as Map)['participant'], 2);
      raw.complete();
      await actual;
      final ready = await finish;
      expect(ready.state, OwnedCompletionState.ready, reason: ready.reason);
      await client.transport.finishOwnedScope(ready.proof!);
      expect((await host.command({'op': 'snapshot'}))['rootCount'], 0);
    },
  );
}
