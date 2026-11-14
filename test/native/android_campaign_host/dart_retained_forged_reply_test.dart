// Forged non-Closed close replies through the real transport entry point.
//
// The real host never emits a non-Closed result for actualTxnEnd /
// abandonWrite / closeProtected (it Closes or throws), so this file drives
// those methods against the actual Kotlin host for every other RPC and only
// forges the executeRequest business reply bytes — and only here, because the
// purpose of these tests is exactly the defense against contract-violating
// replies. Forgery happens AFTER the real native commit, mirroring the
// delivery-loss tests: the native state is real, only the delivered code lies.
//
// What is asserted (per method × forged code): the forged reply never
// resolves as Closed — the transport/core rejects before any consume/ACK.
// actualTxnEnd forgeries surface as UnitCleanupPending (the unconfirmed
// intent wedges its lane, permit duty kept, SQL ran once, nothing ended);
// closeProtected/abandonWrite forgeries surface as
// ControlError(ProtocolUnknown). Nothing is marked done in any case.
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

const _uuid = '30000000-0000-4000-8000-000000000002';

final class _ForgingInvoke {
  _ForgingInvoke(this.host);
  final ControlV2NativeProcess host;
  final businessByNonce = <String, String>{};
  String? forgeBusiness;
  String forgeCode = 'Busy';
  int forges = 0;

  Future<Map<Object?, Object?>?> call(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final nonce = (args['ticket'] as Map)['intentNonce'] as String;
      businessByNonce[nonce] =
          (args['command'] as Map)['businessMethod'] as String;
    }
    // Resolve replies carry the same business reply envelope. Both paths
    // must be forged, or the retry would heal from the real stored reply
    // and the test would prove nothing about the gate.
    final handle = (args['ticket'] ?? args['handle']) as Map?;
    final business = businessByNonce[handle?['intentNonce']];
    final real = await host.invoke(method, args);
    final matched = forges > 0 &&
        (method == 'executeRequest' || method == 'resolveRequest') &&
        business == forgeBusiness;
    if (matched && real != null) {
      forges--;
      final forged = Map<Object?, Object?>.from(real);
      final inner = Map<String, Object?>.from(
        (forged['reply'] as Map).cast<String, Object?>(),
      );
      final result = Map<String, Object?>.from(
        (inner['result'] as Map).cast<String, Object?>(),
      );
      result['code'] = forgeCode;
      inner['result'] = result;
      forged['reply'] = inner;
      return forged;
    }
    return real;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late _ForgingInvoke invoke;
  late OwnershipBroker broker;
  late CampaignControlClient client;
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
    invoke = _ForgingInvoke(host);
    directory = await Directory.systemTemp.createTemp('retained-forged-');
    broker = OwnershipBroker();
    client = CampaignControlClient(
      invoke.call,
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

  Future<void> bootstrap() async {
    store = await CommunityStore.open(
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store!.setMeta('db_incarnation', _uuid);
    final result = await AuthControlBootstrap(
      client: client,
      broker: broker,
      newId: controlV2NewNonce,
      bootstrapDb: () async => _uuid,
    ).run(endCapabilityOnFailure: true);
    expect(result.status, ControlBootstrapStatus.ran);
  }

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

  Future<void> writeOnce() => M1fAuthBusinessUnits(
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

  Future<Map<String, Object?>> snapshotRows() async =>
      ((await host.command({'op': 'snapshot'}))['rows'] as Map)
          .cast<String, Object?>();

  group('forged actualTxnEnd replies are rejected, never treated as closed', () {
    for (final code in ['Busy', 'Ended', 'Granted']) {
      test('actualTxnEnd forged as $code throws and keeps the permit duty', () async {
        await bootstrap();
        await authority();
        invoke.forgeBusiness = 'actualTxnEnd';
        invoke.forgeCode = code;
        invoke.forges = 99;
        // The transport validation rejects before any consume/ACK, and the
        // unconfirmed intent wedges its lane: the write fails without
        // treating anything as closed.
        await expectLater(writeOnce(), throwsA(isA<UnitCleanupPending>()));
        expect(invoke.forges, lessThan(99));
        // The SQL already ran exactly once, but the close was never
        // confirmed as Closed: nothing ended, nothing was marked done.
        expect(await store!.db.query('probe'), hasLength(1));
        expect(
          invoke.businessByNonce.values.where((m) => m == 'actualTxnEnd'),
          hasLength(1),
        );
        expect(
          broker.pendingCleanups.any((op) => op.kind == OpKind.write),
          isTrue,
        );
        expect(client.transport.pendingCount, 1);
        final rows = await snapshotRows();
        expect(rows['participant'], 2);
      });
    }
  });

  group('forged closeProtected replies are rejected, never treated as closed', () {
    for (final code in ['Busy', 'Ended', 'Granted']) {
      test('closeProtected forged as $code throws and keeps the permit duty', () async {
        await bootstrap();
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
        invoke.forgeBusiness = 'closeProtected';
        invoke.forgeCode = code;
        invoke.forges = 99;
        // The transport validation rejects before any consume/ACK, and the
        // unconfirmed intent wedges its lane: the close is never treated
        // as done.
        await expectLater(
          protection.actualProtectedEnd(grant),
          throwsA(
            isA<ControlError>().having((e) => e.code, 'code', 'ProtocolUnknown'),
          ),
        );
        expect(invoke.forges, lessThan(99));
        expect(bodies, 1);
        expect(
          invoke.businessByNonce.values.where((m) => m == 'closeProtected'),
          hasLength(1),
        );
        expect(
          broker.pendingCleanups.any((op) => op.kind == OpKind.protected),
          isTrue,
        );
        expect(client.transport.pendingCount, 1);
      });
    }
  });

  group('forged abandonWrite replies are rejected at the transport entry', () {
    for (final code in ['Busy', 'Ended', 'Granted']) {
      test('abandonWrite forged as $code throws, nothing is marked closed', () async {
        await bootstrap();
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
        invoke.forgeBusiness = 'abandonWrite';
        invoke.forgeCode = code;
        invoke.forges = 99;
        await expectLater(
          raw('abandonWrite', {'permitId': begin.data['permitId']}),
          throwsA(
            isA<ControlError>().having((e) => e.code, 'code', 'ProtocolUnknown'),
          ),
        );
        expect(invoke.forges, lessThan(99));
        // The unconfirmed intent holds its lane; nothing was marked done.
        expect(client.transport.pendingCount, 1);
        expect(broker.pendingCleanups, isEmpty);
        final rows = await snapshotRows();
        expect(rows['participant'], 1);
      });
    }
  });
}
