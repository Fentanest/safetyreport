import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart';
import '../v3/upload_test.dart' as f;
import 'common_status_test.dart' as c;
import 'support_summary_test.dart' show blocked;
import 'enforcement_test.dart' show reFor;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late OwnershipUploadGate gate;
  late auth.AuthSessionIdentity identity;
  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('own-review-probe-');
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
      'owner_id': '33333333-3333-4333-8333-333333333333',
      'login_instance': 'login-b',
    });
    identity = const auth.AuthSessionIdentity(
      owner: '33333333-3333-4333-8333-333333333333',
      loginInstance: 'login-b',
    );
    gate = (await OwnershipUploadGate.forStore(
      store,
      readIdentity: () async => identity,
    ))!;
    await store.db.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
    await store.db.insert('reports', {'ID': 'r'});
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  final reuploadScope = ShareUploadScope(
    projectNamespace: 'test-ns',
    ownerId: '33333333-3333-4333-8333-333333333333',
    datasetKey: 'a' * 64,
    localDatasetId: 'local-1',
    consentGrantId: 'grant-1',
  );
  const reuploadContext = <String, Object?>{
    'connection_id': 'conn-1',
    'writer_epoch': 1,
  };
  OwnershipSnapshot snapshot({
    String control = '9',
    bool excluded = true,
    String? requiredRevision,
  }) => OwnershipSnapshot(
    '1',
    c.allowedCtl(control),
    [if (excluded) OwnershipExclusion.parse(c.exJson(c.e1, v3SourceKey('r')))],
    [
      if (requiredRevision != null)
        OwnershipReupload.parse({
          ...reFor('r', '1', c.r1),
          'content_revision': requiredRevision,
        }),
    ],
  );
  V3Upload lane(
    V3State state,
    f.Api api, {
    Future<OwnershipLocalRules?> Function()? rules,
  }) => V3Upload(
    runId: () async => '11111111-1111-4111-8111-111111111111',
    state: state,
    api: api,
    session: () async => f.issued(),
    sequence: (_) async => 1,
    sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
    current: () async => true,
    ownershipRules: rules,
  );
  Future<V3OutboxDrain> drain(V3SourceQueue q) => collectV3OutboxInputs(
    source: V3StoredSource(
      db: store.db,
      current: () async => true,
      load: (id) async => RawSnapshotLoad(RawSnapshotState.ready, f.input(id)),
    ),
    queue: q,
  );

  test(
    'OWN-P2-A allowed (never blocked) account acquires its exclusions at the uploader/background/gate/card entrance; per-batch V3 status keeps its fixed sequence',
    () async {
      final snap = await OwnershipSnapshotCollector(
        ({
          required snapshotRevision,
          required afterExclusionId,
          required afterReuploadId,
        }) async => OwnershipStatusPage.parse(
          c.page(
            account: c.allowedCtl('9'),
            ex: [c.exJson(c.e1, v3SourceKey('r'))],
          ),
        ),
      ).collect();
      expect(await gate.excludedSourceKeys(), isEmpty);
      expect(
        await gate.acceptStatus({
          'account_upload': c.allowedCtl('9'),
        }, () async => snap),
        isTrue,
      );
      expect(await gate.excludedSourceKeys(), contains(v3SourceKey('r')));
      final routes = <String>[];
      final api = V3Http(
        origin: 'https://own.invalid',
        publicKey: 'public',
        client: MockClient((r) async {
          routes.add(r.url.path);
          return http.Response(
            jsonEncode({'account_upload': c.allowedCtl('9')}),
            200,
          );
        }),
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      )..ownershipGate = gate;
      await api.checkOwnership({});
      expect(routes, hasLength(1)); // allowed per-batch status adds no request
    },
  );

  test(
    'OWN-P2-D UI refresh fallback must keep a block when complete snapshot is unavailable',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      // Exact fallback branch used by OwnershipUploadCardHost._refresh (and
      // _summary's summary-null status branch); source verified separately.
      await gate.acceptStatus({
        'account_upload': c.allowedCtl('9'),
      }, () async => null);
      await gate.acceptStatus({
        'account_upload': c.allowedCtl('9'),
      }, () async => throw StateError('net'));
      expect((await gate.read())!.blocked, isTrue);
    },
  );

  test(
    'OWN-P2-C exclusion applies to durable pending batch, not just fresh inputs',
    () async {
      final state = f.Memory(), api = f.Api()..lose = true;
      var rules = const OwnershipLocalRules({}, {});
      await expectLater(
        lane(state, api, rules: () async => rules).run(
          inputs: [f.input('r')],
          version: '2.7.0',
          trigger: 'recovery',
          datasetKey: 'a' * 64,
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(api.sent, hasLength(1));
      expect(await state.entries('batch:'), isNotEmpty);
      rules = OwnershipLocalRules({v3SourceKey('r')}, const {});
      await lane(state, api, rules: () async => rules).run(
        inputs: [],
        version: '2.7.0',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
      );
      expect(
        api.sent,
        hasLength(1),
        reason: 'no resend of a now-excluded stored batch',
      );
    },
  );

  test(
    'OWN-P2-F revision floor survives ordinary queue observation selector',
    () async {
      final q = V3SourceQueue(store.db, 'scope', current: (_) async => true);
      await q.initialize();
      final d = await drain(q);
      expect(d.observations, hasLength(1));
      final state = SqlV3State(store.db, 'sql-floor');
      await state.initialize();
      final api = f.Api();
      await lane(
        state,
        api,
        rules: () async => OwnershipLocalRules(const {}, {
          v3SourceKey('r'): OwnershipOwedReupload(BigInt.from(5), 'req:1'),
        }),
      ).run(
        inputs: d.inputs,
        observations: d.observations,
        version: '2.7.0',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
      );
      final revisions = [
        for (final b in api.sent)
          for (final e in b['events'] as List) (e as Map)['source_revision'],
      ];
      expect(revisions, [5]);
    },
  );

  test(
    'OWN-P2-F owed reupload cannot settle solely from a historical success ACK',
    () async {
      final state = SqlV3State(store.db, 'sql-reupload');
      await state.initialize();
      final api = f.Api();
      await lane(state, api).run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(api.sent, hasLength(1));
      await gate.acceptSnapshot(
        snapshot(excluded: false, requiredRevision: '1'),
      );
      final q = V3SourceQueue(store.db, 'scope', current: (_) async => true);
      await q.initialize();
      expect(
        await requeueOwnershipReuploads(
          gate: gate,
          queue: q,
          db: store.db,
          scope: reuploadScope,
          fingerprint: 'fp-1',
          context: reuploadContext,
        ),
        1,
      );
      final d = await drain(q);
      final result = await lane(state, api, rules: gate.localRules).run(
        inputs: d.inputs,
        observations: d.observations,
        version: '2.7.0',
        trigger: 'recovery',
        datasetKey: 'a' * 64,
      );
      await q.acknowledgeSettlements(result.settlements, state: state);
      expect(
        api.sent,
        hasLength(2),
        reason:
            'server asked for missing raw; a prior ACK does not supply it again',
      );
    },
  );

  test(
    'OWN-P2-H control change on later snapshot page must not unlock from first allowed page',
    () async {
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      var calls = 0;
      final re = [
        for (var i = 1; i <= 101; i++)
          {
            ...c.reJson(
              '66666666-6666-4666-8666-${i.toString().padLeft(12, '0')}',
            ),
            'report_ref': c.refJson(v3SourceKey('control-report-$i')),
          },
      ];
      // Exactly the production limit=100 / server continuation rule. The
      // control changes independently of the two lists between the two pages.
      final pages = [
        c.page(
          account: c.allowedCtl('9'),
          ex: [c.exJson(c.e1)],
          re: re.take(100).toList(),
          nextEx: c.e1,
          nextRe: re[99]['reupload_id'] as String,
        ),
        c.page(account: {...blocked(), 'revision': '10'}, re: [re.last]),
      ];
      final snap = await OwnershipSnapshotCollector(
        ({
          required snapshotRevision,
          required afterExclusionId,
          required afterReuploadId,
        }) async => OwnershipStatusPage.parse(pages[calls++]),
      ).collect();
      expect(snap, isNotNull);
      await gate.acceptStatus({
        'account_upload': c.allowedCtl('9'),
      }, () async => snap);
      expect((await gate.read())!.blocked, isTrue);
    },
  );

  test(
    'OWN-P2-G product requeue must read reports from the personal DB, not community.db',
    () async {
      await gate.acceptSnapshot(
        snapshot(excluded: false, requiredRevision: '5'),
      );
      final personal = await databaseFactoryFfi.openDatabase(
        '${dir.path}/personal.db',
      );
      addTearDown(personal.close);
      await personal.execute('CREATE TABLE reports(ID TEXT PRIMARY KEY)');
      await personal.insert('reports', {'ID': 'r'});
      await store.db.execute('DROP TABLE reports');
      final q = V3SourceQueue(store.db, 'scope', current: (_) async => true);
      await q.initialize();
      // Exact DB argument passed in V3AppRuntime.upload; its V3StoredSource
      // correctly reads LocalDbService.db instead, so these DBs are separate.
      expect(
        await requeueOwnershipReuploads(
          gate: gate,
          queue: q,
          db: personal,
          scope: reuploadScope,
          fingerprint: 'fp-1',
          context: reuploadContext,
        ),
        1,
      );
      expect(
        (await store.db.query('v3_source_queue')).single['source_id'],
        'r',
      );
    },
  );

  test(
    'OWN-P2-B default ordinary lane must use the snapshot on its actual HTTP ownership gate',
    () async {
      await gate.acceptSnapshot(snapshot());
      expect(
        OwnershipUploadGate.forCurrentUnit(),
        isNull,
        reason: 'ordinary upload is not an M1f prepared unit',
      );
      final peer = f.Api();
      final routes = <String>[];
      final transport = V3Http(
        origin: 'https://own.invalid',
        publicKey: 'public',
        client: MockClient((req) async {
          routes.add(req.url.path);
          final route = req.url.path.split('/functions/v1/').last;
          Map<String, Object?> body = jsonDecode(
            utf8.decode(
              req.headers['content-encoding'] == 'gzip'
                  ? gzip.decode(req.bodyBytes)
                  : req.bodyBytes,
            ),
          );
          final value = route == 'community-account/status'
              ? {'account_upload': c.allowedCtl('9')}
              : route.endsWith('ownership-status')
              ? c.page(ex: [c.exJson(c.e1, v3SourceKey('r'))])
              : await peer.post(
                  route,
                  body,
                  compressed: route == 'community-ingest-v3',
                );
          return http.Response(jsonEncode(value), 200);
        }),
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      )..ownershipGate = gate;
      final normal = V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: f.Memory(),
        api: transport,
        session: () async => f.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await normal.run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(peer.sent, isEmpty);
    },
  );

  test(
    'OWN-P2-I one exhausted list must not restart while the other list has another page',
    () async {
      final ex = c.exJson(c.e1, v3SourceKey('one-excluded'));
      final re = [
        for (var i = 1; i <= 201; i++)
          {
            ...c.reJson(
              '66666666-6666-4666-8666-${i.toString().padLeft(12, '0')}',
            ),
            'report_ref': c.refJson(v3SourceKey('report-$i')),
          },
      ];
      final requests = <List<String?>>[], pages = <Map<String, Object?>>[];
      final snap = await OwnershipSnapshotCollector(({
        required snapshotRevision,
        required afterExclusionId,
        required afterReuploadId,
      }) async {
        requests.add([snapshotRevision, afterExclusionId, afterReuploadId]);
        final start = afterReuploadId == null
            ? 0
            : re.indexWhere((r) => r['reupload_id'] == afterReuploadId) + 1;
        final chunk = re.skip(start).take(100).toList();
        final more = start + chunk.length < re.length;
        // Exact cursor rule in server 91207879 SQL: while EITHER list has more,
        // return each list's last row id or its incoming cursor, even if that
        // list is exhausted. One cursor can stay put while the other advances.
        final p = c.page(
          ex: afterExclusionId == null ? [ex] : [],
          re: chunk,
          nextEx: more ? c.e1 : null,
          nextRe: more ? chunk.last['reupload_id'] as String : null,
        );
        pages.add(p);
        return OwnershipStatusPage.parse(p);
      }).collect();
      expect(
        snap,
        isNotNull,
        reason:
            '1 exclusion and 201 reuploads need three server-compatible keyset pages',
      );
    },
  );

  test(
    'delta positive control: direct ordinary input creates a fresh event once per owed token',
    () async {
      final state = f.Memory(), api = f.Api();
      var seq = 0;
      var rules = const OwnershipLocalRules({}, {});
      V3Upload direct() => V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: state,
        api: api,
        session: () async => f.issued(),
        sequence: (_) async => ++seq,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        ownershipRules: () async => rules,
      );
      Future<void> send() => direct().run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      await send();
      rules = OwnershipLocalRules(const {}, {
        v3SourceKey('r'): OwnershipOwedReupload(BigInt.one, 'req:1'),
      });
      await send();
      await send();
      expect(api.sent, hasLength(2));
      expect(
        (api.sent[0]['events'] as List).single['event_id'],
        isNot((api.sent[1]['events'] as List).single['event_id']),
      );
      expect(api.sent.map((r) => r['sequence']), [1, 2]);
    },
  );

  test(
    'OWN-P2-E rules refreshed by the unlocking status must apply before this same raw send',
    () async {
      await gate.acceptSnapshot(snapshot(control: '6', excluded: false));
      await gate.accept({
        'account_upload': blocked(),
      }, OwnershipControlSource.status);
      final peer = f.Api();
      final transport = V3Http(
        origin: 'https://own.invalid',
        publicKey: 'public',
        client: MockClient((req) async {
          final route = req.url.path.split('/functions/v1/').last;
          Map<String, Object?> body = jsonDecode(
            utf8.decode(
              req.headers['content-encoding'] == 'gzip'
                  ? gzip.decode(req.bodyBytes)
                  : req.bodyBytes,
            ),
          );
          final value = route == 'community-account/status'
              ? {'account_upload': c.allowedCtl('9')}
              : route.endsWith('ownership-status')
              ? c.page(
                  account: c.allowedCtl('9'),
                  ex: [c.exJson(c.e1, v3SourceKey('r'))],
                )
              : await peer.post(
                  route,
                  body,
                  compressed: route == 'community-ingest-v3',
                );
          return http.Response(jsonEncode(value), 200);
        }),
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      )..ownershipGate = gate;
      final normal = V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: f.Memory(),
        api: transport,
        session: () async => f.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
        ownershipRules: gate.localRules,
      );
      await normal.run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(
        peer.sent,
        isEmpty,
        reason: 'the complete new snapshot excludes r before this upload',
      );
    },
  );

  for (final change in ['owner', 'login', 'db']) {
    test(
      'positive guard: late $change snapshot is rejected with no meta change',
      () async {
        await gate.accept({
          'account_upload': blocked(),
        }, OwnershipControlSource.status);
        final before = await store.db.query('meta');
        final started = Completer<void>(), release = Completer<void>();
        final apply = gate.acceptStatus(
          {'account_upload': c.allowedCtl('9')},
          () async {
            started.complete();
            await release.future;
            return snapshot();
          },
        );
        await started.future;
        if (change == 'db') {
          await store.setMeta('db_incarnation', 'replacement');
        } else {
          identity = auth.AuthSessionIdentity(
            owner: change == 'owner'
                ? 'other'
                : '33333333-3333-4333-8333-333333333333',
            loginInstance: 'different',
          );
          await store.db.update('auth_authority', {
            'owner_id': identity.owner,
            'login_instance': identity.loginInstance,
            'auth_generation': 2,
          }, where: 'id=1');
        }
        release.complete();
        expect(await apply, isFalse);
        final rows = await store.db.query(
          'meta',
          where: 'key=?',
          whereArgs: [gate.key],
        );
        expect(
          rows.single['value'],
          before.singleWhere((r) => r['key'] == gate.key)['value'],
        );
      },
    );
  }

  test(
    'OWN-P2-A allowed account refreshes only when none/stale/revision moved',
    () async {
      var now = DateTime.utc(2026, 11, 4);
      gate = (await OwnershipUploadGate.forStore(
        store,
        readIdentity: () async => identity,
        clock: () => now,
      ))!;
      var fetches = 0;
      Future<OwnershipSnapshot?> fetch() async {
        fetches++;
        return snapshot(excluded: false);
      }

      Map<String, Object?> body(String r) => {
        'account_upload': c.allowedCtl(r),
      };
      await gate.acceptStatus(body('9'), fetch);
      expect(fetches, 1); // none applied yet
      await gate.acceptStatus(body('9'), fetch);
      expect(fetches, 1); // fresh, same control revision
      await gate.acceptStatus(body('10'), fetch);
      expect(fetches, 2); // control revision moved
      now = now.add(const Duration(minutes: 6));
      await gate.acceptStatus(body('10'), fetch);
      expect(fetches, 3); // stale
      // a failing refresh while allowed keeps the previous state, never blocks/unlocks anything
      now = now.add(const Duration(minutes: 6));
      await gate.acceptStatus(body('10'), () async => throw StateError('net'));
      expect((await gate.read())!.blocked, isFalse);
      expect(await gate.readSnapshot(), isNotNull);
    },
  );

  test(
    'OWN-P2-C the HTTP boundary also holds an excluded event of a stored body',
    () async {
      await gate.acceptSnapshot(snapshot());
      final routes = <String>[];
      final api = V3Http(
        origin: 'https://own.invalid',
        publicKey: 'public',
        client: MockClient((r) async {
          routes.add(r.url.path);
          return http.Response(
            jsonEncode({'account_upload': c.allowedCtl('9')}),
            200,
          );
        }),
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      )..ownershipGate = gate;
      await expectLater(
        api.post('community-ingest-v3', {
          'events': [
            {'source_report_id': 'r'},
          ],
        }, compressed: true),
        throwsA(
          isA<V3Failure>().having((e) => e.code, 'code', 'ownership_blocked'),
        ),
      );
      expect(routes.any((p) => p.endsWith('/community-ingest-v3')), isFalse);
    },
  );

  test('OWN-P2-D neither UI entrance releases without the snapshot path', () {
    final source = File(
      'lib/widgets/ownership_upload_card.dart',
    ).readAsStringSync();
    expect(
      RegExp(r'\.accept\([^)]*OwnershipControlSource\.status').hasMatch(source),
      isFalse,
    );
    expect(RegExp(r'\.acceptStatus\(').allMatches(source).length, 2);
  });

  test(
    'R2-P2-A cold unit (no foreground status before it) acquires the own snapshot before sending',
    () async {
      final peer = f.Api();
      final routes = <String>[];
      final transport = V3Http(
        origin: 'https://own.invalid',
        publicKey: 'public',
        client: MockClient((req) async {
          routes.add(req.url.path);
          final route = req.url.path.split('/functions/v1/').last;
          Map<String, Object?> body = jsonDecode(
            utf8.decode(
              req.headers['content-encoding'] == 'gzip'
                  ? gzip.decode(req.bodyBytes)
                  : req.bodyBytes,
            ),
          );
          final value = route == 'community-account/status'
              ? {'account_upload': c.allowedCtl('9')}
              : route.endsWith('ownership-status')
              ? c.page(
                  account: c.allowedCtl('9'),
                  ex: [c.exJson(c.e1, v3SourceKey('r'))],
                )
              : await peer.post(
                  route,
                  body,
                  compressed: route == 'community-ingest-v3',
                );
          return http.Response(jsonEncode(value), 200);
        }),
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      )..ownershipGate = gate;
      expect(await gate.readSnapshot(), isNull); // cold: nothing applied
      final cold = V3Upload(
        runId: () async => '11111111-1111-4111-8111-111111111111',
        state: f.Memory(),
        api: transport,
        session: () async => f.issued(),
        sequence: (_) async => 1,
        sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
        current: () async => true,
      );
      await cold.run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(routes.where((p) => p.endsWith('ownership-status')), hasLength(1));
      expect(peer.sent, isEmpty);
      // a second run inside the refresh window reads nothing more
      await cold.run(
        inputs: [f.input('r')],
        version: '2.7.0',
        trigger: 'manual',
        datasetKey: 'a' * 64,
      );
      expect(routes.where((p) => p.endsWith('ownership-status')), hasLength(1));
    },
  );

  group(
    'R2-P2-B the exclusion is checked again right before every send attempt',
    () {
      Future<(V3Http, List<String>, Completer<String>, Completer<void>)>
      slowTransport({
        required bool first401,
      }) async {
        final tokenGate = Completer<String>();
        final tokenRequested = Completer<void>();
        final seen = <String>[];
        var ingest = 0;
        final api = V3Http(
          origin: 'https://own.invalid',
          publicKey: 'public',
          client: MockClient((req) async {
            seen.add(req.url.path);
            if (req.url.path.endsWith('community-account/status')) {
              return http.Response(
                jsonEncode({'account_upload': c.allowedCtl('9')}),
                200,
              );
            }
            ingest++;
            return first401 && ingest == 1
                ? http.Response(
                    jsonEncode({
                      'error': {'code': 'auth_required'},
                    }),
                    401,
                  )
                : http.Response(jsonEncode({'ok': true}), 200);
          }),
          token: ({rejected}) async {
            if (!tokenRequested.isCompleted) tokenRequested.complete();
            return rejected == null && !first401
                ? await tokenGate.future
                : (rejected == null ? 'a' : await tokenGate.future);
          },
          current: () async => true,
        )..ownershipGate = gate;
        return (api, seen, tokenGate, tokenRequested);
      }

      final body = {
        'account_control_revision': '9', // D95: equals the applied control
        'events': [
          {'source_report_id': 'r'},
        ],
      };
      OwnershipSnapshot withExclusion() => OwnershipSnapshot(
        '2',
        c.allowedCtl('9'),
        [OwnershipExclusion.parse(c.exJson(c.e1, v3SourceKey('r')))],
        const [],
      );

      test('exclusion committed while the token is awaited', () async {
        await gate.acceptSnapshot(
          OwnershipSnapshot('1', c.allowedCtl('9'), const [], const []),
        );
        final (api, seen, token, tokenRequested) = await slowTransport(
          first401: false,
        );
        final send = api.post('community-ingest-v3', body, compressed: true);
        // The send has reached its token await: the exclusion now races the send window.
        await tokenRequested.future;
        expect(await gate.acceptSnapshot(withExclusion()), isTrue);
        token.complete('fresh');
        await expectLater(
          send,
          throwsA(
            isA<V3Failure>().having((e) => e.code, 'code', 'ownership_blocked'),
          ),
        );
        expect(seen.where((p) => p.endsWith('/community-ingest-v3')), isEmpty);
      });

      test(
        'exclusion committed while the 401 token refresh is awaited',
        () async {
          await gate.acceptSnapshot(
            OwnershipSnapshot('1', c.allowedCtl('9'), const [], const []),
          );
          final (api, seen, token, _) = await slowTransport(first401: true);
          final send = api.post('community-ingest-v3', body, compressed: true);
          while (!seen.any((p) => p.endsWith('/community-ingest-v3'))) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          expect(await gate.acceptSnapshot(withExclusion()), isTrue);
          token.complete('fresh');
          await expectLater(
            send,
            throwsA(
              isA<V3Failure>().having(
                (e) => e.code,
                'code',
                'ownership_blocked',
              ),
            ),
          );
          expect(
            seen.where((p) => p.endsWith('/community-ingest-v3')),
            hasLength(1),
          ); // only the pre-exclusion attempt
        },
      );
    },
  );
}
