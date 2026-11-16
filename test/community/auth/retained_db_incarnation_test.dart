// db_incarnation retained requirements ported onto the retained contract.
// Real SQLite only (no host except the Recovering bootstrap creation test).
// DbResetObserved/DbMismatch notification has no consumer yet: NOT_READY.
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

Future<CommunityStore> _openStore(Directory dir) => CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
  path: '${dir.path}/community.db',
  factory: databaseFactoryFfi,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    sqfliteFfiInit();
    // The product's creation reader opens the store file through the global factory (the plugin's on a phone).
    databaseFactory = databaseFactoryFfi;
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

  test(
    'replaced local UUID is refused as db_unverified without minting',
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
          final bound = resources.dbUuid;
          expect(bound, isNotEmpty);
          // Replace the local UUID while the host still binds the old one.
          // The installation boundary reveals the original db_unverified
          // (lane repair 1a3e3d04): the SQL mismatch observation and its
          // failed native notification are preserved as notificationFailure,
          // and the teardown keeps the original pending duty instead of
          // masking them (UnitCleanupPending chain).
          await store.setMeta('db_incarnation', 'other-local-uuid');
          OwnershipBroker.resetEngineForTest();
          registerM1fAuthProduct(openStore: () async => store);
          Object? thrown;
          try {
            await AuthCommitFenceBindings.productBootstrap!();
          } catch (e) {
            thrown = e;
          }
          expect(
            thrown,
            isA<AuthFenceWait>().having((e) => e.code, 'code', 'db_unverified'),
          );
          Object? cursor = thrown;
          AuthDbObservedMismatch? mismatch;
          for (var i = 0; i < 8 && cursor != null && mismatch == null; i++) {
            if (cursor is AuthDbObservedMismatch) {
              mismatch = cursor;
            } else if (cursor is AuthControlInstallationWait) {
              cursor = cursor.cause;
            } else if (cursor is UnitCleanupPending) {
              cursor = cursor.primaryCause ?? cursor.cause;
            } else {
              cursor = null;
            }
          }
          expect(
            mismatch,
            isNotNull,
            reason: 'thrown=$thrown',
          );
          // Non-null by the guards above; a failed cast fails the test.
          final resolved = mismatch as AuthDbObservedMismatch;
          expect(resolved.observation.expectedDbUuid, bound);
          expect(resolved.observation.observedDbUuid, 'other-local-uuid');
          expect(resolved.notificationFailure, isNotNull);
          // The original pending duty is kept, not dropped.
          expect(OwnershipBroker.engine.pendingCleanups, isNotEmpty);
          // Nothing is minted or adopted on the mismatch path.
          expect(
            await AuthControlWiring.readDbIncarnation(store),
            'other-local-uuid',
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
    'concurrent second bootstrap observes without finishing live original IO',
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
        final broker = OwnershipBroker();
        final client = CampaignControlClient(
          (method, args) => host.invoke(method, args),
          newRequestId: controlV2NewNonce,
          broker: broker,
        );
        final started = Completer<void>();
        final release = Completer<void>();
        var ioFinished = false;
        final first = AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: client,
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            started.complete();
            await release.future;
            ioFinished = true;
            return _uuid;
          },
        ).run();
        await started.future;
        // A concurrent observer bootstrap must not finish, end, or consume
        // the live original IO. It waits; the live run settles itself.
        final consumer = controlV2NewNonce();
        final observed = await client.execute(
          client.request(
            method: 'beginBootstrap',
            payload: {},
            consumerOwner: consumer,
            consume: (_, _) => ControlConsumption.observed,
          ),
        );
        expect(observed.code, 'Busy');
        expect(ioFinished, isFalse);
        release.complete();
        final done = await first;
        expect(done.status, ControlBootstrapStatus.ran);
        expect(ioFinished, isTrue);
        final rows = ((await host.command({'op': 'snapshot'}))['rows'] as Map)
            .cast<String, Object?>();
        expect(rows['participant'], 0);
      } finally {
        AuthControlSharing.unbind();
        await host.close();
      }
    },
  );

  test(
    'second bootstrap observes the held scope instead of minting another',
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
        final broker = OwnershipBroker();
        var begins = 0;
        Future<Map<Object?, Object?>?> invoke(
          String method,
          Map<String, Object?> args,
        ) async {
          if (method == 'stageRequest' &&
              (args['command'] as Map)['businessMethod'] == 'beginBootstrap') {
            begins++;
          }
          return host.invoke(method, args);
        }
        CampaignControlClient clientFor() => CampaignControlClient(
          invoke,
          newRequestId: controlV2NewNonce,
          broker: broker,
        );
        final started = Completer<void>();
        final release = Completer<void>();
        final first = AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: clientFor(),
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            started.complete();
            await release.future;
            return '30000000-0000-4000-8000-000000000002';
          },
        ).run();
        await started.future;
        // The scope is registered before the factory runs: a second
        // bootstrap on the same broker observes the held scope instead of
        // issuing another native begin.
        final second = await AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: clientFor(),
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async => '30000000-0000-4000-8000-000000000002',
        ).run();
        expect(second.status, ControlBootstrapStatus.waiting);
        expect(begins, 1);
        release.complete();
        final done = await first;
        expect(done.status, ControlBootstrapStatus.ran);
      } finally {
        AuthControlSharing.unbind();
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
