import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;
import '../v3/upload_test.dart' as fixture;
import 'common_status_test.dart' show allowedCtl, refJson, exJson, e1;
import 'support_summary_test.dart' show blocked;

Map<String, Object?> reFor(String id, String revision, String reuploadId) => {
  'reupload_id': reuploadId,
  'report_ref': refJson(v3SourceKey(id)),
  'content_revision': '5',
  'identity_version': 1,
  'reason': 'operator_award_to_b',
  'revision': revision,
  'created_at': '2026-11-03T10:00:00Z',
};
const r1 = '66666666-6666-4666-8666-666666666661';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  late V3SourceQueue queue;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('ownership-enforce-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('db_incarnation', 'db-fixture');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-fixture',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': 'owner-b',
      'login_instance': 'login-b',
    });
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => const auth.AuthSessionIdentity(
        owner: 'owner-b',
        loginInstance: 'login-b',
      ),
    ))!;
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS reports(ID TEXT PRIMARY KEY)',
    );
    for (final id in ['0001', '0002', '0003']) {
      await store.db.insert('reports', {'ID': id});
    }
    queue = V3SourceQueue(store.db, 'scope', current: (_) async => true);
    await queue.initialize();
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  V3StoredSource source() => V3StoredSource(
    db: store.db,
    current: () async => true,
    load: (id) async =>
        RawSnapshotLoad(RawSnapshotState.ready, fixture.input(id)),
  );
  OwnershipSnapshot snap(
    String rev,
    String control, {
    List<Map<String, Object?>> ex = const [],
    List<Map<String, Object?>> re = const [],
  }) => OwnershipSnapshot(
    rev,
    allowedCtl(control),
    [for (final e in ex) OwnershipExclusion.parse(e)],
    [for (final r in re) OwnershipReupload.parse(r)],
  );

  group('(1) exclusions are removed before sending', () {
    test(
      'drain acknowledges excluded rows locally, no input, no re-queue',
      () async {
        final drain = await collectV3OutboxInputs(
          source: source(),
          queue: queue,
          excludedSourceKeys: {v3SourceKey('0002')},
        );
        expect(drain.inputs.map((i) => i['source_report_id']), [
          '0001',
          '0003',
        ]);
        final rows = await store.db.query(
          'v3_source_queue',
          where: "source_id='0002'",
        );
        expect(rows.single['delivery'], 'delivered');
        expect(
          await queue.pending(),
          hasLength(2),
        ); // no fake ACK for 0001/0003 either
        final again = await collectV3OutboxInputs(
          source: source(),
          queue: queue,
          excludedSourceKeys: {v3SourceKey('0002')},
        );
        expect(again.inputs.map((i) => i['source_report_id']), [
          '0001',
          '0003',
        ]);
        expect(
          await store.db.query('v3_source_queue', where: "source_id='0002'"),
          hasLength(1),
        );
      },
    );

    test(
      'lane drops excluded inputs before any event, head or request',
      () async {
        final state = fixture.Memory(), api = fixture.Api();
        final lane = V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          state: state,
          api: api,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          ownershipRules: () async =>
              OwnershipLocalRules({v3SourceKey('ex')}, const {}),
        );
        final result = await lane.run(
          inputs: [fixture.input('ex'), fixture.input('ok')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        expect(result['acked'], 1);
        final ids = [
          for (final b in api.sent)
            for (final e in b['events'] as List) (e as Map)['source_report_id'],
        ];
        expect(ids, ['ok']);
        expect(state.rows.keys.where((k) => k.contains('ex')), isEmpty);
      },
    );
  });

  group('(2) reupload_required', () {
    final reuploadScope = ShareUploadScope(
      projectNamespace: 'test-ns',
      ownerId: 'owner-b',
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      consentGrantId: 'grant-1',
    );
    const reuploadContext = <String, Object?>{
      'connection_id': 'conn-1',
      'writer_epoch': 1,
    };

    Future<void> apply(
      String rev,
      String control, {
      List<Map<String, Object?>> re = const [],
    }) async {
      expect(await gate.acceptSnapshot(snap(rev, control, re: re)), isTrue);
    }

    test(
      'queued once per revision through the normal source path; removed when re-accepted',
      () async {
        await apply('1', '9', re: [reFor('0001', '1', r1)]);
        expect(
          await requeueOwnershipReuploads(
            gate: gate,
            queue: queue,
            db: store.db,
            scope: reuploadScope,
            fingerprint: 'fp-1',
            context: reuploadContext,
          ),
          1,
        );
        expect(
          await requeueOwnershipReuploads(
            gate: gate,
            queue: queue,
            db: store.db,
            scope: reuploadScope,
            fingerprint: 'fp-1',
            context: reuploadContext,
          ),
          0,
        );
        final row = (await store.db.query('v3_source_queue')).single;
        expect(row['source_state'], 'unavailable');
        expect(row['source_id'], '0001');
        // normal drain reloads the stored raw and sends it as an ordinary input
        final drain = await collectV3OutboxInputs(
          source: source(),
          queue: queue,
        );
        expect(
          drain.inputs.map((i) => i['source_report_id']),
          contains('0001'),
        );
        await queue.acknowledge(drain.deliveredIds);
        // same requirement revision: still listed, still no duplicate
        expect(
          await requeueOwnershipReuploads(
            gate: gate,
            queue: queue,
            db: store.db,
            scope: reuploadScope,
            fingerprint: 'fp-1',
            context: reuploadContext,
          ),
          0,
        );
        // a NEW requirement revision is owed again
        await apply('2', '10', re: [reFor('0001', '2', r1)]);
        expect(
          await requeueOwnershipReuploads(
            gate: gate,
            queue: queue,
            db: store.db,
            scope: reuploadScope,
            fingerprint: 'fp-1',
            context: reuploadContext,
          ),
          1,
        );
        // server re-accepted: list empty -> bookkeeping forgotten, nothing owed
        await apply('3', '11');
        expect(await gate.pendingReuploads(), isEmpty);
      },
    );

    test(
      'a report this device does not have is left for a later pass',
      () async {
        await apply('1', '9', re: [reFor('9999', '1', r1)]);
        expect(
          await requeueOwnershipReuploads(
            gate: gate,
            queue: queue,
            db: store.db,
            scope: reuploadScope,
            fingerprint: 'fp-1',
            context: reuploadContext,
          ),
          0,
        );
        expect(await gate.pendingReuploads(), hasLength(1));
      },
    );

    test(
      'revision floor: new event at >= required revision, then idempotent',
      () async {
        final state = fixture.Memory(), api = fixture.Api();
        Map<String, OwnershipOwedReupload> floors = {};
        V3Upload lane() => V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          state: state,
          api: api,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          ownershipRules: () async => OwnershipLocalRules(const {}, floors),
        );
        Future<void> send() => lane().run(
          inputs: [fixture.input('r')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        await send();
        floors = {
          v3SourceKey('r'): OwnershipOwedReupload(BigInt.from(5), 'x:1'),
        };
        await send();
        await send(); // same revision again: reuse, no third event
        final revs = [
          for (final b in api.sent)
            for (final e in b['events'] as List) (e as Map)['source_revision'],
        ];
        expect(revs, [1, 5]);
      },
    );
    test(
      'an equal-content event already sent is NOT replayed: fresh event once per requirement revision',
      () async {
        final state = fixture.Memory(), api = fixture.Api();
        Map<String, OwnershipOwedReupload> owed = {};
        V3Upload lane() => V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          state: state,
          api: api,
          session: () async => fixture.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          ownershipRules: () async => OwnershipLocalRules(const {}, owed),
        );
        Future<void> send() => lane().run(
          inputs: [fixture.input('r')],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: 'a' * 64,
        );
        await send(); // earlier event (rejected on the server in real life), rev 1
        owed = {v3SourceKey('r'): OwnershipOwedReupload(BigInt.one, 'req:1')};
        await send(); // requirement revision 1 -> fresh event, rev >= 1
        await send(); // same requirement revision -> no new event
        owed = {v3SourceKey('r'): OwnershipOwedReupload(BigInt.one, 'req:2')};
        await send(); // new requirement revision -> fresh event again
        final events = [
          for (final b in api.sent) ...(b['events'] as List).cast<Map>(),
        ];
        expect(events.map((e) => e['event_id']).toSet(), hasLength(3));
        expect(events.every((e) => (e['source_revision'] as int) >= 1), isTrue);
      },
    );
  });

  group('(3) release needs the complete snapshot', () {
    Map<String, Object?> body(String rev) => {
      'account_upload': allowedCtl(rev),
    };
    setUp(() async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
    });

    test(
      'unknown / failing / incomplete / older snapshot keeps the block',
      () async {
        Future<OwnershipSnapshot?> none() async => null;
        Future<OwnershipSnapshot?> boom() async => throw StateError('net');
        Future<OwnershipSnapshot?> older() async => snap('1', '3');
        for (final f in [none, boom, older]) {
          expect(await gate.acceptStatus(body('9'), f), isFalse);
          expect((await gate.read())!.blocked, isTrue);
          expect(await gate.readSnapshot(), isNull);
        }
      },
    );

    test(
      'complete snapshot releases and stores the lists atomically',
      () async {
        expect(
          await gate.acceptStatus(
            body('9'),
            () async => snap('1', '9', ex: [exJson(e1)]),
          ),
          isTrue,
        );
        expect((await gate.read())!.blocked, isFalse);
        expect((await gate.readSnapshot())!.exclusions, hasLength(1));
      },
    );

    test('a blocked status still goes through the normal accept', () async {
      expect(
        await gate.acceptStatus({
          'account_upload': blocked(),
        }, () async => throw StateError('never')),
        isFalse, // same revision: no change, and no snapshot fetch was needed
      );
      expect((await gate.read())!.blocked, isTrue);
    });
  });
}
