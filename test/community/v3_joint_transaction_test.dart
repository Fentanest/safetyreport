import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// D223 mapping of the old M1b joint-store tests:
// - RETAINED: normal v3 state + source queue + correlation link + local marker
//   use the SAME original native write context/SQL transaction; all rollback.
// - RETIRED: campaign observeSignal/challenge enqueue are no longer products.
//   Their historical bytes remain opaque; retired entry points execute zero.
// Close/reopen and no partial commit are checked against actual SQLite.
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_writer.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/community_store.dart';
import 'auth/auth_fence_fixture.dart';
import 'v3/upload_test.dart' as wire;

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  int calls = 0;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    calls++;
    return AuthExecutionContext.run(port, body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late _Units units;
  late SharingStatusService sharing;
  final historical = jsonEncode({
    'protocol': 3,
    'request_id': 'old-original',
    'challenge': {
      'nonce': 'old-nonce',
      'targets': [
        {'source_report_key': 'b' * 64},
      ],
    },
    'results': [],
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    f = FenceFixture();
    await f.open();
    await f.store.setMeta('local_dataset_id', 'joint-local');
    await f.store.setContext({
      'dataset_key': 'joint-dataset',
      'consent_grant_id': 'joint-grant',
      'connection_id': 'joint-connection',
      'writer_epoch': 1,
      'contributor_fingerprint': normalContributor('A'),
    });
    await f.store.setMeta('opaque_historical_ack', historical);
    units = _Units(f.native);
    AuthCommitFenceBindings.businessUnits = units;
    sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
  });
  tearDown(() async {
    AuthCommitFenceBindings.businessUnits = null;
    await f.close();
  });
  Future<void> publish({String? fail, bool invalidate = false}) =>
      NormalV3Writer.run(
        store: f.store,
        sharing: sharing,
        owner: 'A',
        readSession: f.readSession,
        body: (writer) async {
          final queue = V3SourceQueue(
            f.store.db,
            'joint-normal-queue',
            current: writer.currentInTx,
            writeExecutor: writer.atomic,
          );
          await writer.atomic((tx) async {
            final context = AuthWriteContext.current;
            expect(context, isNotNull);
            expect(f.native.open, 1);
            final state = writer.stateIn(tx, 'joint-normal-state');
            expect(identical(state.db, tx), isTrue);
            expect(identical(state.authContext, context), isTrue);
            expect(state.authTicket, isNotNull);
            await state.initialize();
            await queue.initialize(executor: tx);
            await state.write('normal_probe', {'at': 1});
            if (fail == 'state') throw StateError('state cut');
            final queued = await queue.enqueueIn(
              tx,
              V3SourceItem(
                'synthetic-normal',
                'ready',
                wire.input('synthetic-normal'),
              ),
              priority: 1,
            );
            if (fail == 'queue') throw StateError('queue cut');
            await state.write('capture_link:original', {
              'queue_item_id': queued.itemId,
              'source_id': 'synthetic-normal',
            });
            if (fail == 'link') throw StateError('link cut');
            await f.store.setMeta('normal_joint_marker', 'kept', tx);
            if (fail == 'marker') throw StateError('marker cut');
            if (invalidate) await f.store.setMeta('work_generation', '1', tx);
          });
        },
      );
  test(
    'upload lease acquire renew and owner-scoped release join the original normal writer tx',
    () async {
      await NormalV3Writer.run(
        store: f.store,
        sharing: sharing,
        owner: 'A',
        readSession: f.readSession,
        body: (writer) async {
          await writer.atomic((tx) async {
            final context = AuthWriteContext.current;
            expect(context, isNotNull);
            await f.store.transaction((same) async {
              expect(identical(same, tx), true);
              expect(identical(AuthWriteContext.current, context), true);
              expect(
                await f.store.acquireLease(
                  'upload',
                  'owner',
                  const Duration(minutes: 1),
                  executor: tx,
                ),
                true,
              );
              expect(
                await f.store.renewLease(
                  'upload',
                  'owner',
                  const Duration(minutes: 2),
                  tx,
                ),
                true,
              );
              await f.store.releaseLease('upload', 'different', tx);
              expect((await f.store.leaseRow('upload', tx))!['owner'], 'owner');
              await f.store.releaseLease('upload', 'owner', tx);
              expect(await f.store.leaseRow('upload', tx), isNull);
            }, executor: tx);
          });
        },
      );
      expect(await f.store.leaseRow('upload'), isNull);
      expect(units.calls, 1);
      expect(f.native.begin, 1);
      expect(f.native.end, 1);
      expect(f.native.open, 0);
    },
  );

  test(
    'normal state/queue/link/marker share one original context and survive close/reopen',
    () async {
      await publish();
      expect(units.calls, 1);
      expect(f.native.begin, 1);
      expect(f.native.end, 1);
      expect(f.native.open, 0);
      // Preserve the factory before closing the old managed handle.
      final path = f.store.path;
      final factory = databaseFactoryFfi;
      await CommunityStore.closeForTest(path);
      f.store = await CommunityStore.open(
        scopeRoot: '$path.scope',
        path: path,
        factory: factory,
      );
      final state = SqlV3State.readOnly(f.store.db, 'joint-normal-state');
      expect(await state.read('normal_probe'), {'at': 1});
      final queued = (await f.store.db.query('v3_source_queue')).single;
      expect(
        (await state.read('capture_link:original'))!['queue_item_id'],
        queued['item_id'],
      );
      expect(await f.store.meta('normal_joint_marker'), 'kept');
      expect(await f.store.meta('opaque_historical_ack'), historical);
    },
  );
  for (final cut in ['state', 'queue', 'link', 'marker']) {
    test(
      'normal joint tx rolls back all records after $cut; opaque old ACK is preserved',
      () async {
        // Schemas are initialized separately to distinguish data rollback from DDL.
        await SqlV3State(f.store.db, 'joint-normal-state').initialize();
        final queue = V3SourceQueue(
          f.store.db,
          'joint-normal-queue',
          current: (_) async => true,
          writeExecutor: f.store.transaction,
        );
        await queue.initialize();
        await expectLater(publish(fail: cut), throwsA(isA<StateError>()));
        final state = SqlV3State.readOnly(f.store.db, 'joint-normal-state');
        expect(await state.read('normal_probe'), isNull);
        expect(await state.read('capture_link:original'), isNull);
        expect(await f.store.db.query('v3_source_queue'), isEmpty);
        expect(await f.store.meta('normal_joint_marker'), isNull);
        expect(await f.store.meta('opaque_historical_ack'), historical);
        expect(f.native.open, 0);
      },
    );
  }
  test(
    'original work-generation after-guard rejects and rolls back normal joint writes',
    () async {
      await SqlV3State(f.store.db, 'joint-normal-state').initialize();
      final queue = V3SourceQueue(
        f.store.db,
        'joint-normal-queue',
        current: (_) async => true,
        writeExecutor: f.store.transaction,
      );
      await queue.initialize();
      await expectLater(publish(invalidate: true), throwsA(anything));
      expect(
        await SqlV3State.readOnly(
          f.store.db,
          'joint-normal-state',
        ).read('normal_probe'),
        isNull,
      );
      expect(await f.store.db.query('v3_source_queue'), isEmpty);
      expect(await f.store.meta('normal_joint_marker'), isNull);
      expect(await f.store.meta('work_generation'), isNot('1'));
      expect(await f.store.meta('opaque_historical_ack'), historical);
      expect(f.native.open, 0);
    },
  );
  test(
    'retired product entry has no SQL/native/signature/HTTP and does not consume old challenge bytes',
    () async {
      var http = 0, signs = 0;
      final api = _NoApi(() => http++);
      final state = SqlV3State.readOnly(f.store.db, 'opaque-retired-scope');
      final worker = V3Upload(
        api: api,
        state: state,
        session: () async => throw StateError('retired session'),
        sequence: (_) async => throw StateError('retired sequence'),
        sign: (_) async {
          signs++;
          throw StateError('retired sign');
        },
        current: () async => true,
        runId: () async => 'unused',
      );
      final before = (await f.store.db.rawQuery(
        'SELECT total_changes() n',
      )).single['n'];
      await expectLater(
        worker.run(
          inputs: [wire.input()],
          version: '2.7.6',
          trigger: 'manual',
          datasetKey: 'a' * 64,
          purpose: 'campaign',
        ),
        throwsA(
          isA<V3Failure>().having(
            (e) => e.code,
            'retirement',
            'feature_retired',
          ),
        ),
      );
      expect([http, signs, units.calls], [0, 0, 0]);
      expect(
        (await f.store.db.rawQuery('SELECT total_changes() n')).single['n'],
        before,
      );
      expect(await f.store.meta('opaque_historical_ack'), historical);
    },
  );
}

class _NoApi implements V3Api {
  _NoApi(this.record);
  final void Function() record;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    record();
    throw StateError('retired HTTP');
  }
}
