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

Future<CommunityStore> _openStore(Directory dir) => CommunityStore.open(
  path: '${dir.path}/community.db',
  factory: databaseFactoryFfi,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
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
    'normal shared write with locally missing incarnation is refused before SQL and creates nothing',
    () async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      final host = await ControlV2NativeProcess.start(executable);
      try {
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        AuthControlWiring.invoker = (method, args) =>
            host.invoke(method, args);
        try {
          final store = await _openStore(directory);
          // Bind through the real production bootstrap callback: the native
          // side holds a bound UUID while local storage is fresh.
          registerM1fAuthProduct(openStore: () async => store);
          final resources =
              await AuthCommitFenceBindings.productBootstrap!();
          final bound = resources.dbUuid;
          expect(bound, isNotEmpty);
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            bound,
          );
          // Local-only loss: the native bound UUID stays, the local row goes.
          await store.db.rawDelete(
            "DELETE FROM meta WHERE key='db_incarnation'",
          );
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            isNull,
          );
          await store.db.execute(AuthCommitFence.schema);
          await store.db.execute(
            'CREATE TABLE probe(k TEXT PRIMARY KEY)',
          );
          await store.db.insert('auth_authority', {
            'id': 1,
            'format_version': 1,
            'db_incarnation': bound,
            'auth_generation': 1,
            'phase': 'stable',
            'owner_id': 'A',
            'login_instance': 'A-1',
          });
          var actions = 0;
          await expectLater(
            resources.businessUnits.withUnit(bound, (execution) async {
              final fence = AuthCommitFence(store: store, dbUuid: bound);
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
                  actions++;
                  await tx.insert('probe', {'k': 'late'});
                },
              );
            }),
            // dcf1cb38: the missing local UUID is reported as a replaced-DB
            // observation (db_replaced) that also notifies the live control
            // scope — still refused before any SQL, still creates nothing.
            throwsA(
              isA<AuthFenceWait>().having(
                (e) => e.code,
                'code',
                'db_replaced',
              ),
            ),
          );
          expect(actions, 0);
          expect(await store.db.query('probe'), isEmpty);
          // Nothing recreated the missing local UUID.
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            isNull,
          );
          expect(
            ((await host.command({'op': 'snapshot'}))['rows']
                as Map)['participant'],
            0,
          );
          await CommunityStore.closeForTest(store.path);
        } finally {
          AuthControlWiring.invoker = null;
          AuthCommitFenceBindings.productBootstrap = null;
          AuthControlSharing.unbind();
        }
      } finally {
        await host.close();
      }
    },
  );

  test(
    'installation writes no authority or business rows: keys stay 0',
    () async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      final host = await ControlV2NativeProcess.start(executable);
      try {
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        AuthControlWiring.invoker = (method, args) =>
            host.invoke(method, args);
        try {
          final store = await _openStore(directory);
          registerM1fAuthProduct(openStore: () async => store);
          final resources =
              await AuthCommitFenceBindings.productBootstrap!();
          expect(resources.dbUuid, isNotEmpty);
          final tables =
              await store.db.rawQuery(
                "SELECT name FROM sqlite_master WHERE type='table'",
              );
          final names = {
            for (final row in tables) row['name'] as String,
          };
          expect(names.contains('auth_authority'), isFalse);
          expect(names.contains('probe'), isFalse);
          await CommunityStore.closeForTest(store.path);
        } finally {
          AuthControlWiring.invoker = null;
          AuthCommitFenceBindings.productBootstrap = null;
          AuthControlSharing.unbind();
        }
      } finally {
        await host.close();
      }
    },
  );

  group('Recovering bootstrap creation', () {    late ControlV2NativeProcess host;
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
      await host.command({'op': 'snapshot'});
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
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        AuthControlWiring.invoker = (method, args) async {
          // ignore: avoid_print
          print('GROUP invoke $method');
          final r = await host.invoke(method, args);
          // ignore: avoid_print
          print('GROUP reply $method ok');
          return r;
        };
        try {
          var opens = 0;
          registerM1fAuthProduct(
            openStore: () async {
              opens++;
              store ??= await _openStore(directory);
              return store;
            },
          );
          // ignore: avoid_print
          print('GROUP bootstrapping');
          // The real production bootstrap callback, not a test mimic.
          final resources =
              await AuthCommitFenceBindings.productBootstrap!();
          // ignore: avoid_print
          print('GROUP bootstrapped');
          expect(opens, 1);
          final created = await AuthControlWiring.readDbIncarnation(store!);
          expect(created, isNotNull);
          expect(resources.dbUuid, created);
          expect(
            ((await host.command({'op': 'snapshot'}))['rows']
                as Map)['participant'],
            0,
          );
          expect(broker.pendingCleanups, isEmpty);
          expect(client.transport.pendingCount, 0);
        } finally {
          AuthControlWiring.invoker = null;
          AuthCommitFenceBindings.productBootstrap = null;
          AuthControlSharing.unbind();
        }
      },
    );
  });
}
