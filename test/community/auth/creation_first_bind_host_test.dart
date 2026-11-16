// D253 on the actual native host: a new install's first bind goes through the ACTUAL OWNER reader and file port
// (FileCreationIdentityReader + FileCreationActivationPort) over a store created by CommunityStore.open (genesis
// D = meta.db_incarnation, record PUBLISHED). Requires SR_CONTROL_V2_HOST (real Kotlin JSON-lines host).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/auth_product_host_fixture.dart';

void main() {
  late Directory dir;
  late String path, scope;
  late CommunityStore store;
  late AuthProductHostFixture host;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    dir = await Directory.systemTemp.createTemp('first-bind-host-');
    path = '${dir.path}/community.db';
    scope = '${dir.path}/scope';
    store = await CommunityStore.open(path: path, scopeRoot: scope);
    host = await AuthProductHostFixture.createUnbound();
  });
  tearDown(() async {
    await host.dispose();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  ActivationFirstBind actual() => ActivationFirstBind(
    owner: FileCreationActivationPort(scopeRoot: scope),
    identity: FileCreationIdentityReader(logicalStore: path, scopeRoot: scope),
  );

  Future<ControlBootstrapResult> bootstrap() => AuthControlBootstrap(
    client: host.client,
    newId: controlV2NewNonce,
    firstBind: actual(),
    bootstrapDb: () => AuthControlWiring.ensureDbIncarnation(store),
  ).run(endCapabilityOnFailure: true);

  test('new install: native binds the genesis D; record and SQL receipt are ACTIVATED', () async {
    final d = (await FileCreationIdentityReader(logicalStore: path, scopeRoot: scope).readCurrent()
            as CreationIdentityPresent)
        .dbUuid;
    final result = await bootstrap();
    expect(result.status, ControlBootstrapStatus.ran, reason: result.reason);
    final status = await host.client.status();
    expect(status.code, 'Ready');
    expect(status.data['boundDbUuid'], d);
    final guard = await FileCreationActivationPort(scopeRoot: scope).acquire(
      logicalStore: path,
      controlBootstrap: 'after',
    );
    try {
      final seen = await guard.observe();
      expect(seen.phase, CreationRecordPhase.activated);
      expect(seen.sqlPhase, CreationSqlPhase.activated);
      expect(seen.dbUuid, d);
    } finally {
      await guard.release();
    }
  });

  test('a store whose D is not the record D is refused before any bind: native stays unbound', () async {
    await store.setMeta('db_incarnation', '99999999-9999-4999-8999-999999999999');
    final result = await bootstrap();
    expect(result.status, isNot(ControlBootstrapStatus.ran));
    expect(result.reason, 'creation_db_mismatch');
    expect((await host.client.status()).data['boundDbUuid'], isNull);
  });
}
