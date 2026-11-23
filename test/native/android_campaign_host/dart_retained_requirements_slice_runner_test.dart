// slice_runner retained requirements ported onto typed v2 + actual host.
// StopOrLostScope and concurrent-entry Coalesced. Planner/sampleNow/harvest
// demands are retired products and are not ported. No v1 rig.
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
    directory = await Directory.systemTemp.createTemp('retained-runner-');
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

  test(
    'concurrent second driver coalesces; body runs once; next entry is Reserved',
    () async {
      expect((await bootstrap()).status, ControlBootstrapStatus.ran);
      var outer = 0;
      var inner = 0;
      final first = await executor.withDriver(
        dbUuid: _uuid,
        body: (driver, _) async {
          outer++;
          final second = await executor.withDriver(
            dbUuid: _uuid,
            body: (_, _) async {
              inner++;
            },
          );
          expect(second.didRun, isFalse);
          expect(second.grant, 'Coalesced');
        },
      );
      expect(first.didRun, isTrue);
      expect(outer, 1);
      expect(inner, 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
      expect((await snapshotRows())['participant'], 0);
      // The coalesced entry merged into nothing: a later entry reserves anew.
      var third = 0;
      final next = await executor.withDriver(
        dbUuid: _uuid,
        body: (_, _) async {
          third++;
        },
      );
      expect(next.didRun, isTrue);
      expect(third, 1);
      expect((await snapshotRows())['participant'], 0);
    },
  );

  test(
    'stop-held business entry refuses before any SQL runs',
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
      final held = await client.execute(
        client.request(
          method: 'acquireStop',
          payload: {'ownerId': 'runner-stop', 'ttlMs': 5000},
          consumerOwner: controlV2NewNonce(),
          consume: (_, _) => ControlConsumption.observed,
        ),
      );
      expect(held.code, 'Held');
      await expectLater(
        M1fAuthBusinessUnits(
          client: client,
          newId: controlV2NewNonce,
          broker: broker,
        ).withUnit(_uuid, (_) async {}),
        throwsA(isA<AuthFenceWait>()),
      );
      expect(await store!.db.query('probe'), isEmpty);
      expect(opens, 1);
      expect((await snapshotRows())['participant'], 0);
      expect(broker.pendingCleanups, isEmpty);
      expect(client.transport.pendingCount, 0);
    },
  );
}
