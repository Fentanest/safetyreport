import '../sharing_fixture.dart';
// HOTFIX-276 T1/T2/T10: real file databases and production stored-raw loader.
// No government/server/device access. Only HTTP/signing is deterministic.
import 'dart:convert';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_backlog.dart';
import 'package:safetyreport/community/v3/normal_due.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/recovery_frozen_snapshot.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import '../uploader_test.dart' as legacy;
import 'upload_test.dart' as wire;

class _SupersededApi extends wire.Api {
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    final result = await super.post(route, body, compressed: compressed);
    if (!route.endsWith('/receipts')) {
      (result['results'] as List).single
        ..['status'] = 'superseded'
        ..['attested'] = false
        ..['receipt_id'] = null
        ..['parse_status'] = 'not_applicable';
    }
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late Database personal;
  late V3SourceQueue queue;
  late SqlV3State state;
  late Map<String, Object?> ctx;
  const owner = '33333333-3333-4333-8333-333333333333';
  const local = 'fresh-local';
  final clock = DateTime.utc(2026, 10, 28);
  String id(int n) => n.toString().padLeft(4, '0');

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    await LocalDbService.closeDb();
    dir = await Directory.systemTemp.createTemp('fresh-capture-');
    await databaseFactory.setDatabasesPath(dir.path);
    personal = await LocalDbService.db;
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    ctx = {
      'contributor_fingerprint': normalContributor(owner),
      'dataset_key': 'a' * 64,
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
      'policy_version': 'test',
    };
    await store.setMeta('local_dataset_id', local);
    await store.setContext(ctx);
    await store.acquireLease(
      'upload',
      'test-lease',
      const Duration(minutes: 5),
    );
    await store.setMeta(
      'ingest_status',
      jsonEncode({
        'consent': {
          'state': 'active',
          'policy_version': 'test',
          'grant_id': ctx['consent_grant_id'],
        },
        'ingest': {
          'contracts': [2],
          'raw_policy_version': 'test',
        },
      }),
    );
    queue = V3SourceQueue(
      store.db,
      v3NormalQueueScope(
        namespace: legacy.kNs,
        owner: owner,
        local: local,
        context: ctx,
      ),
      writeExecutor: store.transaction,
      current: v3QueueFence(store: store, local: local, context: ctx),
    );
    await queue.initialize();
    state = SqlV3State(
      store.db,
      v3StateScope(owner: owner, dataset: ctx['dataset_key'], local: local),
    );
    await state.initialize();
  });
  tearDown(() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<void> raw(int n, {String text = 'old'}) async {
    final prepared = prepareRawDetail({
      'result': {'C_NO': id(n), 'text': text},
    });
    await personal.insert('report_detail_raw', {
      'ID': id(n),
      'raw_zlib': compressRawDetail(prepared.canonical),
      'raw_sha256': prepared.sha256,
      'raw_size': prepared.canonical.length,
      'fetched_at': clock.toIso8601String(),
      'source': 'crawl',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> seed(int count) async {
    final batch = personal.batch();
    for (var n = 1; n <= count; n++) {
      batch.insert('reports', {'ID': id(n)});
      final prepared = prepareRawDetail({
        'result': {'C_NO': id(n), 'text': 'old'},
      });
      batch.insert('report_detail_raw', {
        'ID': id(n),
        'raw_zlib': compressRawDetail(prepared.canonical),
        'raw_sha256': prepared.sha256,
        'raw_size': prepared.canonical.length,
        'fetched_at': clock.toIso8601String(),
        'source': 'crawl',
      });
    }
    await batch.commit(noResult: true);
  }

  V3StoredSource source() =>
      V3StoredSource(db: personal, current: () async => true, now: () => clock);
  ShareUploadScope scope() => ShareUploadScope(
    projectNamespace: legacy.kNs,
    ownerId: owner,
    datasetKey: ctx['dataset_key'] as String,
    localDatasetId: local,
    consentGrantId: ctx['consent_grant_id'] as String,
  );
  NormalCaptureBridge bridge() => NormalCaptureBridge(
    queue: queue,
    source: source(),
    state: state,
    stateIn: state.inExecutor,
    scope: scope(),
    context: ctx,
    sharing: SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    ),
  );
  Future<V3OutboxDrain> collect({bool journalOnly = false}) async {
    final capture = bridge();
    await capture.initialize();
    await capture.link(now: clock);
    return collectV3OutboxInputs(
      source: source(),
      queue: queue,
      now: () => clock,
      discoverStored: !journalOnly,
      inputFor: journalOnly ? capture.inputFor : null,
    );
  }

  Future<void> fresh(
    int n, {
    String trigger = 'sync',
    Map<String, Object?>? adapterInput,
  }) async {
    await raw(n, text: 'new-$n');
    final saved = (await loadStoredRawSnapshot(id(n))).snapshot!;
    final cap = await capture(
      adapterInput ?? legacy.adapter('처리완료'),
      sourceReportId: id(n),
      trigger: trigger,
      store: store,
      scope: await UploadScope.read(projectNamespace: legacy.kNs, store: store),
      rawDetailSnapshot: saved,
      now: clock,
    );
    expect(cap.eventId, isNotNull);
    await markPersonalSave(cap.eventId, true, store: store);
  }

  Future<wire.Api> send(
    V3OutboxDrain drain, {
    wire.Api? server,
    bool journal = false,
  }) async {
    final api = server ?? wire.Api();
    final result =
        await V3Upload(
          state: state,
          api: api,
          runId: () async => "11111111-1111-4111-8111-111111111111",
          session: () async => wire.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => clock,
          journalEvidence: journal ? bridge().journalEvidence : null,
        ).run(
          inputs: drain.inputs,
          observations: drain.observations,
          accountId: owner,
          version: '2.7.5',
          trigger: 'realtime',
          datasetKey: ctx['dataset_key'] as String,
          binding: {
            for (final k in [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ])
              k: ctx[k],
          },
        );
    await queue.acknowledgeSettlements(result.settlements, state: state);
    return api;
  }

  for (final (aliasQueued, trigger) in [
    (false, 'sync'),
    (true, 'sync'),
    (true, fineEstimateResendTrigger),
  ]) {
    test(
      'superseded journal stays unconfirmed and rebind avoids duplicate queue work (aliasQueued=$aliasQueued, trigger=$trigger)',
      () async {
        await seed(1);
        if (trigger == fineEstimateResendTrigger) {
          final input = {
            ...legacy.adapter('처리완료'),
            'penalty_amount': '과태료',
            'entry_value': '',
            'report_name': '',
          };
          await fresh(1, adapterInput: input);
          await fresh(
            1,
            trigger: trigger,
            adapterInput: {
              ...input,
              'entry_value': '불법주정차신고-장애인 전용구역 불법주차',
              'report_name': '장애인구역 불법주차',
            },
          );
        } else {
          await fresh(1);
        }
        final api = await send(
          await collect(journalOnly: true),
          server: _SupersededApi(),
          journal: true,
        );
        expect(api.sent, hasLength(1));
        expect(api.receiptCalls, 0);
        final event = (api.sent.single['events'] as List).single as Map;
        final original = event['event_id'];
        expect(await state.entries('completion_ref:'), isEmpty);
        expect(await queue.pending(), isEmpty);

        final backlog = await readNormalUploadBacklog(
          db: store.db,
          namespace: legacy.kNs,
          local: local,
          context: ctx,
          owner: owner,
        );
        expect(backlog.owed, 1);
        expect(backlog.unconfirmed, 1);
        expect(backlog.completed, 0);
        expect(backlog.published, 0);
        ctx = {...ctx, 'writer_epoch': 8};
        await store.setContext(ctx);
        queue = V3SourceQueue(
          store.db,
          v3NormalQueueScope(
            namespace: legacy.kNs,
            owner: owner,
            local: local,
            context: ctx,
          ),
          writeExecutor: store.transaction,
          current: v3QueueFence(store: store, local: local, context: ctx),
        );
        String? resolved;
        if (aliasQueued) {
          // Model the cut where the new binding queued a journal alias before
          // the original ACK was available. It has not selected a new event.
          final ack = (await state.read('ack:$original'))!;
          final tracking = (await state.read('tracking:$original'))!;
          await state.remove('ack:$original');
          await state.remove('tracking:$original');
          final pending = await collect(journalOnly: true);
          resolved = pending.observations.single.itemId;
          await state.write('ack:$original', ack);
          await state.write('tracking:$original', tracking);
        }
        final afterRebind = await collect(journalOnly: true);
        expect(afterRebind.inputs, isEmpty);
        expect(await queue.pending(), isEmpty);
        final capture = (await state.entries(
          bridge().linkPrefix,
        )).values.single;
        expect(capture['server_superseded_event_id'], original);
        expect(capture['resolved_queue_item_id'], resolved);
        if (trigger == fineEstimateResendTrigger) {
          expect(event['client_observation_sha256'], isA<String>());
          expect(
            capture['client_observation_sha256'],
            event['client_observation_sha256'],
          );
        }
        expect(
          await normalJournalNextDue(
            db: store.db,
            scope: scope(),
            context: ctx,
            now: clock,
          ),
          isNull,
        );
        expect(await state.entries('completion_ref:'), isEmpty);
        FlutterSecureStorage.setMockInitialValues({});
        final before = await state.entries('');
        final snapshot = await inspectRecoveryFrozenSnapshot(store.db);
        expect(
          snapshot.issues
              .map((issue) => issue.code)
              .where((code) => code.startsWith('server_superseded_')),
          isEmpty,
        );
        expect(await state.entries(''), before);
        await state.remove('ack:$original');
        final damaged = await inspectRecoveryFrozenSnapshot(store.db);
        expect(
          damaged.issues.map((issue) => issue.code),
          contains('server_superseded_capture_invalid'),
        );
      },
    );
  }

  test(
    'T1: 41st changed raw is reached without resetting an unfinished pass',
    () async {
      await seed(41);
      for (var page = 0; page < 3; page++) {
        await queue.captureNext(source());
        await queue.acknowledge(
          (await queue.pending()).map((r) => r['item_id'] as String),
        );
      }
      await raw(41, text: 'changed-at-tail');
      await store.db.update('v3_source_cursor', {
        'after_id': id(20),
        'complete': 0,
      });
      final cursors = <String>[];
      final seen = <String>{};
      for (var run = 0; run < 10; run++) {
        final drain = await collect();
        cursors.add(
          (await store.db.query('v3_source_cursor')).single['after_id']
              as String,
        );
        seen.addAll(drain.inputs.map((i) => i['source_report_id'] as String));
        await queue.acknowledge(drain.deliveredIds);
      }
      // v2.7.5 fixed point: ten runs all end at 0020, never reaching 0041.
      // The repeatable reset transition, rather than ten samples alone, explains starvation.
      // ignore: avoid_print
      print('T1 cursor trace=$cursors source41=${seen.contains(id(41))}');
      expect(seen, contains(id(41)));
    },
  );

  for (final after in ['', '1600', '3240']) {
    test('T2: four saved changes precede history (cursor=$after)', () async {
      await seed(3240);
      await queue.captureNext(source()); // twenty historical pending rows
      await store.db.update('v3_source_cursor', {
        'after_id': after,
        'complete': after == '3240' ? 1 : 0,
      });
      for (var n = 3237; n <= 3240; n++) {
        await fresh(n);
      }
      final drain = await collect();
      final expected = [for (var n = 3240; n >= 3237; n--) id(n)];
      expect(drain.inputs.take(4).map((i) => i['source_report_id']), expected);
      final api = await send(drain);
      expect(
        api.sent
            .take(4)
            .map(
              (b) => ((b['events'] as List).single as Map)['source_report_id'],
            ),
        expected,
      );
      for (final b in api.sent.take(4)) {
        final e = (b['events'] as List).single as Map;
        final raw =
            (await loadStoredRawSnapshot(
                  e['source_report_id'] as String,
                )).snapshot!['raw']
                as Map;
        expect((e['raw'] as Map)['sha256'], raw['sha256']);
      }
    });
  }

  test(
    'T10: an empty last run cannot erase four durable saved obligations',
    () async {
      CommunityUploader.stagingBranchForTest = true;
      addTearDown(() => CommunityUploader.stagingBranchForTest = null);
      await seed(4);
      for (var n = 1; n <= 4; n++) {
        await fresh(n);
      }
      await store.setMeta(
        'v3_status:${ctx['contributor_fingerprint']}',
        jsonEncode({
          'context': ctx,
          'counts': {
            'sent': 0,
            'acked': 0,
            'waiting': 0,
            'published': 0,
            'blocked': 0,
          },
        }),
      );
      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: legacy.FakeGate(),
        tokens: legacy.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'test',
        clientVersion: '2.7.5',
        openStore: () async => store,
      );
      final status = await uploader.uploadStatus();
      expect(status.pending, 4);
    },
  );
}
