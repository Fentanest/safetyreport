// db_incarnation retained requirements ported onto the retained contract.
// Real SQLite only (no host except the Recovering bootstrap creation test).
// DbResetObserved/DbMismatch notification has no consumer yet: NOT_READY.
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

Future<CommunityStore> _openStore(Directory dir) => CommunityStore.open(
  path: '${dir.path}/community.db',
  factory: databaseFactoryFfi,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(() async {
    sqfliteFfiInit();
    directory = await Directory.systemTemp.createTemp('retained-incarn-');
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test(
    'db_incarnation is created once and then read back unchanged',
    () async {
      final store = await _openStore(directory);
      final a = await AuthControlWiring.ensureDbIncarnation(store);
      final b = await AuthControlWiring.ensureDbIncarnation(store);
      expect(a, b);
      expect(a, isNotEmpty);
      expect(await AuthControlWiring.readDbIncarnation(store), a);
      await CommunityStore.closeForTest(store.path);
    },
  );

  test(
    'normal shared entry creates no incarnation when none exists',
    () async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      final host = await ControlV2NativeProcess.start(executable);
      try {
        final broker = OwnershipBroker();
        final client = CampaignControlClient(
          (method, args) => host.invoke(method, args),
          newRequestId: controlV2NewNonce,
          broker: broker,
        );
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        try {
          final store = await _openStore(directory);
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            isNull,
          );
          await expectLater(
            M1fAuthBusinessUnits(
              client: client,
              newId: controlV2NewNonce,
              broker: broker,
            ).withUnit(_uuid, (_) async {}),
            throwsA(isA<AuthFenceWait>()),
          );
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            isNull,
            reason: 'the normal path waits instead of creating',
          );
          expect(client.transport.pendingCount, 0);
          expect(broker.pendingCleanups, isEmpty);
          await CommunityStore.closeForTest(store.path);
        } finally {
          AuthControlSharing.unbind();
        }
      } finally {
        await host.close();
      }
    },
  );

  group('Recovering bootstrap creation', () {
    late ControlV2NativeProcess host;
    late OwnershipBroker broker;
    late CampaignControlClient client;
    CommunityStore? store;
    setUp(() async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      host = await ControlV2NativeProcess.start(executable);
      broker = OwnershipBroker();
      client = CampaignControlClient(
        (method, args) => host.invoke(method, args),
        newRequestId: controlV2NewNonce,
        broker: broker,
      );
    });
    tearDown(() async {
      if (store != null) {
        await CommunityStore.closeForTest(store!.path);
        store = null;
      }
      await host.close();
    });

    // BARRIER-FIX note: the optlink-2 barrier contract will stop creating a
    // UUID merely because no bound UUID exists (existing installs with a
    // missing UUID must create 0). That change is Dart's to implement; this
    // test asserts the current HEAD behavior per the original reference
    // values (created inside bootstrap, bound, no driver entry).
    test(
      'Recovering bootstrap creates the UUID, binds it, enters no driver',
      () async {
        var opens = 0;
        final result = await AuthControlBootstrap(
          client: client,
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            opens++;
            store ??= await _openStore(directory);
            return AuthControlWiring.ensureDbIncarnation(store!);
          },
        ).run(endCapabilityOnFailure: true);
        expect(result.status, ControlBootstrapStatus.ran);
        expect(opens, 1);
        final created = await AuthControlWiring.readDbIncarnation(store!);
        expect(created, isNotNull);
        final status = await client.status();
        expect(status.data['boundDbUuid'], created);
        final rows =
            ((await host.command({'op': 'snapshot'}))['rows'] as Map);
        expect(rows['participant'], 0);
        expect(broker.pendingCleanups, isEmpty);
        expect(client.transport.pendingCount, 0);
      },
    );
  });
}
