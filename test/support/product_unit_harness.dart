import 'sharing_fixture.dart';
// Actual product bridge/core/SQLite + the existing native control reference
// model. A whole entered unit owns capture, HTTP, SQL, Close and End lifetime.
import 'dart:async';
import 'package:sqflite/sqflite.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import '../community/campaign/control/control_harness.dart';
import '../community/campaign/control/fake_native.dart';
import 'authorized_sql_fixture.dart';

class ProductUnitHarness {
  final auth = AuthorizedSqlFixture();
  late CH native;
  late CampaignControlClient client;
  String? driverHandle, unitHandle;
  AuthTicket? ticket;
  CommunityStore get store => auth.base.store;
  final _actuals = <Future<void>>[];
  bool _borrowed = false;
  Future<void> open({
    required String owner,
    required Map<String, Object?> context,
  }) async {
    bindSelectedSharingFixture();
    OwnershipBroker.resetEngineForTest();
    await auth.open();
    native = await CH.create();
    client = CampaignControlClient(
      FakeNative(native).invoke,
      newRequestId: native.req,
    );
    await store.setMeta('db_incarnation', 'dbA');
    await store.db.update('auth_authority', {
      'db_incarnation': 'dbA',
      'owner_id': owner,
    });
    auth.base.session = core.ExternalAuthSession(
      ownerId: owner,
      loginInstance: 'A-1',
      usable: true,
    );
    await store.setContext(context);
    auth.scope.addAll({
      'fingerprint': context['contributor_fingerprint'],
      'dataset': context['dataset_key'],
      'connection': context['connection_id'],
      'grant': context['consent_grant_id'],
      'epoch': context['writer_epoch'],
    });
    auth.authority = ProductAuthFence(store, 'dbA');
  }

  /// Borrow the approved domain fixture's existing file connection; seed only
  /// canonical metadata, never a copied SQL auth validator or fake WC.
  Future<void> openBorrowed(
    Database db, {
    required String owner,
    required Map<String, Object?> context,
    required String local,
  }) async {
    _borrowed = true;
    OwnershipBroker.resetEngineForTest();
    native = await CH.create();
    client = CampaignControlClient(
      FakeNative(native).invoke,
      newRequestId: native.req,
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT)',
    );
    await db.execute(
      'CREATE TABLE IF NOT EXISTS context(id INTEGER PRIMARY KEY,state TEXT)',
    );
    final columns = (await db.rawQuery(
      'PRAGMA table_info(context)',
    )).map((r) => r['name']).toSet();
    for (final key in [...contextFields, 'verified_at', 'inactive_reason']) {
      if (!columns.contains(key)) {
        await db.execute(
          'ALTER TABLE context ADD COLUMN $key ${key == 'writer_epoch' ? 'INTEGER' : 'TEXT'}',
        );
      }
    }
    auth.base.store = CommunityStore.attached(db);
    await store.setMeta('local_dataset_id', local);
    await store.setMeta('db_incarnation', 'dbA');
    await db.execute(core.AuthCommitFence.schema);
    await db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'dbA',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': owner,
      'login_instance': 'A-1',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    auth.base.session = core.ExternalAuthSession(
      ownerId: owner,
      loginInstance: 'A-1',
      usable: true,
    );
    await store.setContext(context);
    auth.authority = ProductAuthFence(store, 'dbA');
    auth.reader = FixtureSessionReader(auth);
    auth.scope = {
      'fingerprint': context['contributor_fingerprint'],
      'dataset': context['dataset_key'],
      'local': local,
      'connection': context['connection_id'],
      'grant': context['consent_grant_id'],
      'epoch': context['writer_epoch'],
    };
  }

  void rebindBorrowed(Database db) {
    auth.base.store = CommunityStore.attached(db);
    auth.authority = ProductAuthFence(store, 'dbA');
  }

  Future<T> run<T>(
    String name,
    Future<T> Function(UnitAuthSession, UnitFence) body, {
    Future<Map<String, Object?>> Function()? scope,
  }) {
    final slot = Completer<T>();
    _actuals.add(
      slot.future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
    Future<T>.sync(
      () => _run(name, body, scope),
    ).then(slot.complete, onError: slot.completeError);
    return slot.future;
  }

  Future<T> _run<T>(
    String name,
    Future<T> Function(UnitAuthSession, UnitFence) body,
    Future<Map<String, Object?>> Function()? scope,
  ) async {
    final broker = OwnershipBroker.engine;
    final status = await client.status();
    final allocation = await client.enterOrCoalesceDriver('dbA');
    expect(allocation.code, 'Reserved');
    driverHandle = allocation.data['handle'] as String;
    final parent = broker.adoptReservation(
      driverHandle!,
      'dbA',
      OpKind.driver,
    )!;
    final executor = ControlExecutor(control: client, newRequestId: native.req);
    final result = await executor.withReservedUnit<T>(
      handle: driverHandle!,
      dbUuid: 'dbA',
      scope: null,
      isDriver: true,
      reserved: parent,
      body: (driver, _) async {
        final out = await executor.withUnit<T>(
          unit: name,
          dbUuid: 'dbA',
          scope: null,
          parent: driver.handle,
          body: (fence, children) async {
            unitHandle = fence.handle;
            final port = M1fAuthWritePort(
              client: client,
              broker: broker,
              parent: broker.active(fence.handle)!,
              identity: core.AuthExecutionIdentity(
                ledgerEpoch: client.ledgerEpoch!,
                processEpoch: client.processEpoch!,
                engineId: status.data['engineId'] as String,
                handle: fence.handle,
                dbUuid: 'dbA',
              ),
            );
            return core.AuthExecutionContext.run<T>(port, (execution) async {
              ticket = await auth.authority.captureTicket(
                auth.reader,
                execution: execution,
                scope: await (scope?.call() ?? Future.value(auth.scope)),
              );
              return UnitAuthSession.run<T>(
                authority: auth.authority,
                ticket: ticket!,
                execution: execution,
                children: children,
                body: (session) => body(session, fence),
              );
            });
          },
        );
        return out.value as T;
      },
    );
    return result.value as T;
  }

  SliceContext context(UnitAuthSession session) => SliceContext(
    dbUuid: 'dbA',
    sampleNowMs: native.wall,
    scope: null,
    executor: ControlExecutor(control: client, newRequestId: native.req),
    authSession: session,
  );
  Future<void> close() async {
    for (final actual in _actuals) {
      await actual;
    }
    if (!_borrowed) await auth.close();
    await native.dispose();
  }
}
