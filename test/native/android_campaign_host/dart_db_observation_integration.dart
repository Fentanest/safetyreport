// optlink-3 case39 vertical: actual public Dart SQL + actual Kotlin runtime.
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
import '../../support/fixture_first_bind.dart';

const _database = '60000000-0000-4000-8000-000000000001';
const _different = '60000000-0000-4000-8000-000000000002';
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late CommunityStore store;
  late Directory directory;
  final methods = <String, String>{}, trace = <String>[];
  var lost = false, noticeDeliveryLoss = false;
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final business = (args['command'] as Map)['businessMethod'] as String;
      methods[(args['ticket'] as Map)['intentNonce'] as String] = business;
      if ([
        'dbResetObserved',
        'actualTxnEnd',
        'end',
        'finishDriverWithoutPlan',
      ].contains(business)) {
        trace.add(business);
      }
    }
    final handle = (args['handle'] ?? args['ticket']) as Map?;
    final business = methods[handle?['intentNonce']];
    if (method == 'executeRequest' && business == 'dbResetObserved') {
      expect(AuthCommitFence.sqlActive, isFalse);
      expect(
        await store.db.query('probe'),
        isEmpty,
        reason: 'rollback settled BEFORE original-scope native notification',
      );
    }
    final reply = await host.invoke(method, args);
    if (noticeDeliveryLoss &&
        !lost &&
        method == 'executeRequest' &&
        business == 'dbResetObserved') {
      lost = true;
      throw StateError('observation_reply_lost_after_real_native_commit');
    }
    return reply;
  }

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError('actual optlink-3 Kotlin host required');
    }
    sqfliteFfiInit();
    directory = await Directory.systemTemp.createTemp('db-observation-');
    host = await ControlV2NativeProcess.start(executable);
    broker = OwnershipBroker();
    client = CampaignControlClient(
      invoke,
      broker: broker,
      newRequestId: controlV2NewNonce,
    );
    methods.clear();
    trace.clear();
    lost = false;
    noticeDeliveryLoss = false;
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
    final boot = await AuthControlBootstrap(
      firstBind: FixtureFirstBind(),
      client: client,
      broker: broker,
      newId: controlV2NewNonce,
      bootstrapDb: () async {
        store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
          path: '${directory.path}/community.db',
          factory: databaseFactoryFfi,
        );
        await store.setMeta('db_incarnation', _database);
        return _database;
      },
    ).run();
    expect(boot.status, ControlBootstrapStatus.ran);
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': _database,
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'A',
      'login_instance': 'A-1',
    });
    await store.db.execute('CREATE TABLE probe(k TEXT PRIMARY KEY)');
  });
  tearDown(() async {
    AuthControlSharing.unbind();
    await CommunityStore.closeForTest(store.path);
    await host.close();
    await directory.delete(recursive: true);
  });
  Future<void> withUnit(Future<void> Function(AuthExecutionContext) body) =>
      M1fAuthBusinessUnits(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
      ).withUnit(_database, body);
  Future<void> closedRoot() async {
    final completed = await broker.prepareOwnedCompletion(
      broker.nativeCompletionBinding,
    );
    expect(
      completed.state,
      OwnedCompletionState.ready,
      reason: completed.reason,
    );
    await client.transport.finishOwnedScope(completed.proof!);
    final snapshot = await host.command({'op': 'snapshot'});
    expect(snapshot['rootCount'], 0);
    final rows = snapshot['rows'] as Map;
    for (final table in [
      'participant',
      'permit',
      'barrier',
      'request_head',
      'operation_receipt',
      'request_stream',
      'request_producer',
    ]) {
      expect(rows[table], 0, reason: table);
    }
  }

  for (final observed in <String?>[null, _different, _database]) {
    test(
      'actual SQL observation $observed creates exactly ${observed == _database ? 0 : 1} original intent before scope end',
      () async {
        final action = withUnit((execution) async {
          final fence = AuthCommitFence(store: store, dbUuid: _database);
          final ticket = await fence.captureTicket(
            execution: execution,
            readSession: () async => const ExternalAuthSession(
              ownerId: 'A',
              loginInstance: 'A-1',
              usable: true,
            ),
          );
          if (observed == null) {
            await store.db.delete(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            );
          } else {
            await store.setMeta('db_incarnation', observed);
          }
          await fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) async {
              await tx.insert('probe', {'k': 'new'});
            },
          );
        });
        if (observed == _database) {
          await action;
          expect(await store.db.query('probe'), hasLength(1));
        } else {
          await expectLater(action, throwsA(isA<AuthDbObservedMismatch>()));
        }
        expect(
          methods.values.where((method) => method == 'dbResetObserved'),
          hasLength(observed == _database ? 0 : 1),
        );
        if (observed != _database) {
          expect(
            trace.indexOf('dbResetObserved'),
            lessThan(trace.indexOf('actualTxnEnd')),
          );
          expect(
            trace.indexOf('dbResetObserved'),
            lessThan(trace.indexOf('end')),
          );
          final status = await client.status();
          expect(status.data['resetState'], 'InProgress');
          expect(status.data['boundDbUuid'], _database);
        }
        await closedRoot();
      },
    );
  }
  test(
    'original observation reply loss resolves one intent and does not lose persistent reset fence',
    () async {
      noticeDeliveryLoss = true;
      final action = withUnit((execution) async {
        final fence = AuthCommitFence(store: store, dbUuid: _database);
        final ticket = await fence.captureTicket(
          execution: execution,
          readSession: () async => const ExternalAuthSession(
            ownerId: 'A',
            loginInstance: 'A-1',
            usable: true,
          ),
        );
        await fence.withAuthWrite(
          ticket: ticket,
          action: (tx, _) async {
            await tx.insert('probe', {'k': 'rollback'});
            await tx.delete(
              'meta',
              where: 'key=?',
              whereArgs: ['db_incarnation'],
            );
          },
        );
      });
      await expectLater(action, throwsA(isA<AuthDbObservedMismatch>()));
      expect(lost, isTrue);
      expect(await store.meta('db_incarnation'), _database);
      expect(await store.db.query('probe'), isEmpty);
      expect(
        methods.values.where((method) => method == 'dbResetObserved'),
        hasLength(1),
      );
      expect((await client.status()).data['resetState'], 'InProgress');
      await closedRoot();
    },
  );
  test(
    'already Fenced original scope still records actual missing UUID before its End',
    () async {
      final action = withUnit((execution) async {
        final held = await host.command({
          'op': 'native_request',
          'args': {
            'businessMethod': 'acquireStop',
            'payload': {'ownerId': 'peer-owner', 'ttlMs': 60000},
          },
        });
        expect(held['disposition'], 'AcceptedMine');
        final result = (held['reply'] as Map)['result'] as Map;
        await store.db.delete(
          'meta',
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        );
        try {
          await AuthCommitFence(
            store: store,
            dbUuid: _database,
          ).verifyExecutionDb(execution);
        } finally {
          final released = await host.command({
            'op': 'native_request',
            'args': {
              'businessMethod': 'releaseStop',
              'payload': {
                'barrierId': result['barrierId'],
                'ownerId': 'peer-owner',
                'generation': result['generation'],
              },
            },
          });
          expect(
            ((released['reply'] as Map)['result'] as Map)['code'],
            'Released',
          );
        }
      });
      await expectLater(action, throwsA(isA<AuthDbObservedMismatch>()));
      expect(
        methods.values.where((method) => method == 'dbResetObserved'),
        hasLength(1),
      );
      expect((await client.status()).data['resetState'], 'InProgress');
      await closedRoot();
    },
  );
}
