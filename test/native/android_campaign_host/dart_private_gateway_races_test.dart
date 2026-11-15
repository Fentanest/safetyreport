// Case20's subject is the actual private Dart gateway/local SQL. This fixture
// uses real native admission rather than the contract-permitted admission stub.
// It does not implement case40 or claim the whole Dart-only assignment passed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('case20 original start/suppress gateway and SQLite effect races', () async {
    sqfliteFfiInit();
    final directory = await Directory.systemTemp.createTemp(
      'private-gateway-races-',
    );
    final store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    final native = await AuthProductHostFixture.createUnbound();
    final broker = OwnershipBroker();
    final db = AuthProductHostFixture.dbUuid;
    final held = Completer<String>(), resume = Completer<void>();
    final commands = <String, Map>{};
    var holdEnterAck = true;
    var nativeCalls = 0;
    final client = CampaignControlClient(
      (method, args) async {
        nativeCalls++;
        if (method == 'stageRequest') {
          commands[(args['ticket'] as Map)['intentNonce'] as String] =
              args['command'] as Map;
        }
        final result = await native.host.invoke(method, args);
        final nonce =
            ((args['handle'] ?? args['ticket']) as Map?)?['intentNonce'];
        final command = commands[nonce];
        if (holdEnterAck &&
            method == 'ackRequest' &&
            command?['businessMethod'] == 'enterUnit') {
          final handle = (command!['payload'] as Map)['handle'] as String;
          if (broker.active(handle)?.kind == OpKind.unit) {
            held.complete(handle);
            await resume.future;
          }
        }
        return result;
      },
      broker: broker,
      newRequestId: controlV2NewNonce,
    );
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
    try {
      await store.setMeta('db_incarnation', db);
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': db,
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'A',
        'login_instance': 'A-1',
      });
      await store.db.execute('CREATE TABLE gateway_probe(kind TEXT)');
      await store.db.execute(
        'CREATE TABLE obsolete_write_audit(table_name TEXT)',
      );
      final obsolete = await store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE '%campaign%' OR name LIKE '%challenge%' OR name LIKE '%outcome%')",
      );
      for (var i = 0; i < obsolete.length; i++) {
        final name = (obsolete[i]['name'] as String).replaceAll('"', '""');
        for (final op in ['INSERT', 'UPDATE', 'DELETE']) {
          await store.db.execute(
            'CREATE TRIGGER "obsolete_audit_${i}_$op" AFTER $op ON "$name" BEGIN INSERT INTO obsolete_write_audit(table_name) VALUES (\'$i\'); END',
          );
        }
      }
      final boot = await AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: client,
        newId: controlV2NewNonce,
        bootstrapDb: () async => (await store.meta('db_incarnation'))!,
      ).run(endCapabilityOnFailure: true);
      expect(boot.status, ControlBootstrapStatus.ran);
      final executor = ControlExecutor(
        control: client,
        broker: broker,
        newRequestId: controlV2NewNonce,
      );
      var suppressedBodies = 0,
          startedBodies = 0,
          duplicateBodies = 0,
          unknownNotRun = 0;
      // Native enter/consume/ACK happened, but the original source CAS has not
      // called the factory. Cancellation wins while the ACK delivery is held.
      final suppressed = executor.withDriver<void>(
        dbUuid: db,
        body: (driver, _) async {
          final child = await executor.withUnit<void>(
            unit: 'U-C.local',
            dbUuid: db,
            scope: null,
            parent: driver.handle,
            body: (_, _) async {
              suppressedBodies++;
              await store.db.insert('gateway_probe', {
                'kind': 'suppressed',
              }); // local effect witness only
            },
          );
          expect(child.didRun, isFalse);
        },
      );
      final handle = await held.future.timeout(const Duration(seconds: 30));
      final original = broker.active(handle)!;
      expect(broker.sealUnusedReservation(original), isNotNull);
      holdEnterAck = false;
      resume.complete();
      await suppressed;
      expect(broker.pendingCleanups, isEmpty);

      // Start wins. Real authenticated SQL happens once; later cancel/duplicate
      // cannot suppress or run the original factory again.
      final entered = Completer<OperationRecord>(), release = Completer<void>();
      final started =
          M1fAuthBusinessUnits(
            client: client,
            broker: broker,
            newId: controlV2NewNonce,
          ).withUnit(db, (execution) async {
            startedBodies++;
            final fence = AuthCommitFence(store: store, dbUuid: db);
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
              action: (tx, _) =>
                  tx.insert('gateway_probe', {'kind': 'started'}),
            );
            entered.complete(broker.active(execution.identity.handle)!);
            await release.future;
          });
      final running = await entered.future.timeout(const Duration(seconds: 30));
      try {
        expect(broker.sealUnusedReservation(running), isNull);
        if (broker.neverStartedProof(running) != null) unknownNotRun++;
        final before = nativeCalls;
        final duplicate = await executor.withReservedUnit<void>(
          handle: running.resourceId!,
          dbUuid: db,
          scope: null,
          reserved: running,
          body: (_, _) async {
            duplicateBodies++;
          },
        );
        expect(duplicate.didRun, isFalse);
        expect(
          nativeCalls,
          before,
          reason: 'a second source observer makes no native entry',
        );
        final observer = OwnershipBroker();
        final raw = observer.adoptClaim(running.resourceId!, db, OpKind.unit)!;
        expect(
          observer.classifyEnter(raw, const Res('ProtocolUnknown')),
          EnterKind.unknown,
        );
        if (observer.sealUnusedReservation(raw) != null ||
            observer.neverStartedProof(raw) != null) {
          unknownNotRun++;
        }
        observer.releaseObserver(raw);
      } finally {
        release.complete();
      }
      await started;
      final rows = await store.db.query('gateway_probe');
      expect(rows, [
        {'kind': 'started'},
      ]);
      final actual = {
        'suppressedBodyCount': suppressedBodies,
        'startedBodyCount': startedBodies,
        'doubleStartCount': duplicateBodies,
        'unknownTreatedNotRun': unknownNotRun,
        'pendingAfterNormalSkip': broker.pendingCleanups.length,
        'campaignOutcomeWrites': (await store.db.query(
          'obsolete_write_audit',
        )).length,
      };
      final asset =
          jsonDecode(
                File(
                  'contracts/campaign-control-v2/golden-transitions.json',
                ).readAsStringSync(),
              )
              as Map;
      final scenario = (asset['scenarios'] as List).cast<Map>().singleWhere(
        (s) => s['caseId'] == 20,
      );
      expect(actual, ((scenario['steps'] as List).single as Map)['expect']);
      final nativeRows =
          (await native.host.command({'op': 'snapshot'}))['rows'] as Map;
      expect(nativeRows['participant'], 0);
      expect(nativeRows['permit'], 0);
    } finally {
      if (!resume.isCompleted) resume.complete();
      AuthControlSharing.unbind();
      await native.dispose();
      await CommunityStore.closeForTest(store.path);
      await directory.delete(recursive: true);
    }
  });
}
