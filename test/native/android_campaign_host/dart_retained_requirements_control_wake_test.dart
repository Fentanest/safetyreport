// Control-wake retained requirements ported onto the typed v2 + actual host.
// T43 bootstrap gating (entry refused before the bound UUID exists) and T31
// live process-lock ownership across two real OS processes. DB reset
// observation (T08/T09) has no common API yet and is NOT covered here.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_ports.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_ledger.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _uuid = '30000000-0000-4000-8000-000000000002';

Future<String> _helperOutput(
  String workdir,
  String lockPath,
  String mode, {
  Future<void> Function(Process)? hold,
}) async {
  final process = await Process.start(
    'dart',
    ['test/support/hold_process_lock.dart', lockPath, mode],
    workingDirectory: workdir,
  );
  final line = await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first;
  if (hold != null) {
    await hold(process);
  } else {
    await process.stdin.close();
    await process.exitCode;
  }
  return line;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('T43 bootstrap gate', () {
    late ControlV2NativeProcess host;
    late OwnershipBroker broker;
    late CampaignControlClient client;
    late ControlExecutor executor;
    late Directory directory;
    CommunityStore? store;
    setUp(() async {
      final executable = Platform.environment['SR_CONTROL_V2_HOST'];
      if (executable == null || !File(executable).existsSync()) {
        throw StateError(
          'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
        );
      }
      sqfliteFfiInit();
      host = await ControlV2NativeProcess.start(executable);
      directory = await Directory.systemTemp.createTemp('retained-wake-');
      broker = OwnershipBroker();
      client = CampaignControlClient(
        (method, args) => host.invoke(method, args),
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

    test(
      'ungated entry is refused before and during bootstrap; body 0',
      () async {
        // Before any bound UUID exists the business gate refuses first.
        await expectLater(
          M1fAuthBusinessUnits(
            client: client,
            newId: controlV2NewNonce,
            broker: broker,
          ).withUnit(_uuid, (_) async {}),
          throwsA(isA<AuthFenceWait>()),
        );
        expect(client.transport.pendingCount, 0);
        expect(broker.pendingCleanups, isEmpty);

        // During bootstrap the native side refuses entry just as strictly.
        final gate = Completer<String>();
        final dbStepEntered = Completer<void>();
        var opens = 0;
        var bodies = 0;
        final bootstrapping = AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: client,
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            opens++;
            if (!dbStepEntered.isCompleted) dbStepEntered.complete();
            store ??= await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
              path: '${directory.path}/community.db',
              factory: databaseFactoryFfi,
            );
            return gate.future;
          },
        ).run(endCapabilityOnFailure: true);
        // Wait for the bootstrap to reach its DB step (signal, not a 200 × 10 ms polling budget that ran out
        // under load with opens still 0). If the bootstrap ends first, its outcome is what the next line sees.
        await Future.any<void>([dbStepEntered.future, bootstrapping.then((_) {})]);
        expect(opens, 1);
        await expectLater(
          executor.withDriver(
            dbUuid: _uuid,
            body: (_, _) async {
              bodies++;
            },
          ),
          throwsA(isA<ControlError>()),
        );
        expect(bodies, 0);
        gate.complete(_uuid);
        final result = await bootstrapping;
        expect(result.status, ControlBootstrapStatus.ran);
        expect(opens, 1);
        expect((await host.command({'op': 'snapshot'}))['rows'], containsPair('participant', 0));
      },
    );
  });

  group('T31 live process lock', () {
    late Directory directory;
    setUp(() async {
      sqfliteFfiInit();
      directory = await Directory.systemTemp.createTemp('retained-lock-');
    });
    tearDown(() async {
      await directory.delete(recursive: true);
    });

    test(
      'an exclusive OS lock excludes a second live process while held',
      () async {
        final lockPath = '${directory.path}/life.lock';
        final workdir = Directory.current.path;
        expect(await FileProcessLifeLock(lockPath).tryAcquire(), isTrue);
        // A second real process cannot acquire while this one holds it.
        expect(
          await _helperOutput(workdir, lockPath, 'try'),
          'denied',
        );
      },
    );

    test(
      'ledger boot stays Cold while another live process holds the lock',
      () async {
        final lockPath = '${directory.path}/life.lock';
        final dbPath = '${directory.path}/ledger.db';
        final workdir = Directory.current.path;
        final holder = await Process.start(
          'dart',
          ['test/support/hold_process_lock.dart', lockPath, 'hold'],
          workingDirectory: workdir,
        );
        try {
          final first = await holder.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first;
          expect(first, 'held');
          final env = ControlEnv(
            monoMs: () => DateTime.now().millisecondsSinceEpoch,
            wallMs: () => DateTime.now().millisecondsSinceEpoch,
            newId: controlV2NewNonce,
          );
          final cold = await CampaignControlLedger.boot(
            path: dbPath,
            factory: databaseFactoryFfi,
            lock: FileProcessLifeLock(lockPath),
            env: env,
          );
          expect(cold.currentHealth, ControlHealth.cold);
          expect(File(dbPath).existsSync(), isFalse);
        } finally {
          await holder.stdin.close();
          await holder.exitCode;
        }
        final env = ControlEnv(
          monoMs: () => DateTime.now().millisecondsSinceEpoch,
          wallMs: () => DateTime.now().millisecondsSinceEpoch,
          newId: controlV2NewNonce,
        );
        final live = await CampaignControlLedger.boot(
          path: dbPath,
          factory: databaseFactoryFfi,
          lock: FileProcessLifeLock(lockPath),
          env: env,
        );
        expect(live.currentHealth, isNot(ControlHealth.cold));
        expect(File(dbPath).existsSync(), isTrue);
      },
    );
  });
}
