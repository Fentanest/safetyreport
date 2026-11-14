// Explicit actual Kotlin/JDBC host. No skip or test-ledger fallback.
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
import '../../support/control_v2_native_process.dart';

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
    client: client,
    broker: broker,
    newId: controlV2NewNonce,
    bootstrapDb: () async {
      opens++;
      store ??= await CommunityStore.open(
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
}
