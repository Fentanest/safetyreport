import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import '../uploader_test.dart' as legacy;
import 'upload_test.dart' as wire;

class NormalSourceFixture {
  static const owner = '33333333-3333-4333-8333-333333333333';
  static const local = 'normal-local';
  late Directory dir;
  late Database personal;
  late CommunityStore store;
  late SqlV3State state;
  late V3SourceQueue queue;
  late NormalCaptureBridge bridge;
  late V3StoredSource source;
  late ShareUploadScope scope;
  late Map<String, Object?> context;
  late SharingStatusService sharing;
  wire.Api server = wire.Api()..receiptState = 'published';
  int sequence = 0;
  String sessionId = newUuidV4();
  DateTime now = DateTime.now().toUtc();

  /// Test hook: wrap the community store's factory (e.g. a statement counter).
  DatabaseFactory? communityFactory;
  String id(int index) => 'synthetic-${index.toString().padLeft(5, '0')}';
  Future<void> open() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    await LocalDbService.closeDb();
    dir = await Directory.systemTemp.createTemp('normal-source-');
    await databaseFactory.setDatabasesPath(dir.path);
    personal = await LocalDbService.db;
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: communityFactory ?? databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', local);
    context = {
      'dataset_key': 'a' * 64,
      'contributor_fingerprint': normalContributor(owner),
      'connection_id': '55555555-5555-4555-8555-555555555555',
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'writer_epoch': 7,
      'policy_version': 'test',
    };
    sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
    state = SqlV3State(
      store.db,
      v3StateScope(owner: owner, local: local, dataset: context['dataset_key']),
    );
    await state.initialize();
    await bind();
  }

  Future<void> bind() async {
    sessionId = newUuidV4();
    await store.setContext(context);
    await store.setMeta(
      'ingest_status',
      jsonEncode({
        'consent': {
          'state': 'active',
          'grant_id': context['consent_grant_id'],
          'policy_version': 'test',
        },
        'ingest': {
          'contracts': [2, 3],
          'raw_policy_version': 'test',
        },
      }),
    );
    await store.acquireLease(
      'upload',
      'synthetic-lease',
      const Duration(minutes: 10),
    );
    final frozen = Map<String, Object?>.unmodifiable(context);
    final current = v3QueueFence(
      store: store,
      local: local,
      context: frozen,
      leaseOwner: 'synthetic-lease',
    );
    scope = ShareUploadScope(
      projectNamespace: legacy.kNs,
      ownerId: owner,
      datasetKey: context['dataset_key'] as String,
      localDatasetId: local,
      consentGrantId: context['consent_grant_id'] as String,
    );
    source = V3StoredSource(db: personal, current: () => current(store.db));
    queue = V3SourceQueue(
      store.db,
      v3NormalQueueScope(
        namespace: scope.projectNamespace,
        owner: owner,
        local: local,
        context: context,
      ),
      current: current,
      writeExecutor: store.transaction,
    );
    bridge = NormalCaptureBridge(
      queue: queue,
      source: source,
      state: state,
      stateIn: state.inExecutor,
      scope: scope,
      context: frozen,
      sharing: sharing,
    );
    await bridge.initialize();
  }

  Future<void> close() async {
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  }

  Map<String, Object?> rawRow(
    String sourceId,
    String text, {
    Map<String, Object?>? result,
  }) {
    final prepared = prepareRawDetail({
      'result': {'C_NO': sourceId, 'synthetic': text, ...?result},
    });
    return {
      'ID': sourceId,
      'raw_zlib': compressRawDetail(prepared.canonical),
      'raw_sha256': prepared.sha256,
      'raw_size': prepared.canonical.length,
      'fetched_at': now.toIso8601String(),
      'source': 'crawl',
    };
  }

  Future<void> seed(int count) async {
    final batch = personal.batch();
    for (var index = 1; index <= count; index++) {
      final source = id(index);
      batch.insert('reports', {'ID': source});
      batch.insert('report_detail_raw', rawRow(source, 'old'));
    }
    await batch.commit(noResult: true);
  }

  Future<CaptureResult> observe(
    int index,
    String text, {
    bool saved = true,
    Map<String, Object?>? adapterInput,
    Map<String, Object?>? rawResult,
    String trigger = 'realtime',
    bool force = false,
    bool expectEvent = true,
  }) async {
    final sourceId = id(index);
    now = now.add(const Duration(seconds: 3));
    final raw = rawRow(sourceId, text, result: rawResult);
    final fields = (await personal.query(
      'reports',
      where: 'ID=?',
      whereArgs: [sourceId],
    )).single;
    final prepared = await rawSnapshotIfReady(
      store,
      RawDetailUpsert(
        zlib: raw['raw_zlib'] as Uint8List,
        sha256: raw['raw_sha256'] as String,
        size: raw['raw_size'] as int,
        fetchedAt: raw['fetched_at'] as String,
        source: raw['source'] as String,
      ),
      fields,
    );
    expect(prepared, isNotNull);
    final result = await capture(
      adapterInput ?? legacy.adapter('처리완료'),
      sourceReportId: sourceId,
      trigger: trigger,
      force: force,
      store: store,
      scope: await UploadScope.read(
        projectNamespace: scope.projectNamespace,
        store: store,
      ),
      rawDetailSnapshot: prepared,
      now: now,
    );
    await personal.transaction((tx) async {
      await tx.insert(
        'report_detail_raw',
        raw,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      if (result.eventId != null) {
        await tx.insert('sync_meta', {
          'key': personalCaptureCommitKey(sourceId),
          'value': jsonEncode({
            'local_dataset_id': scope.localDatasetId,
            'event_id': result.eventId,
          }),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    if (saved) await markPersonalSave(result.eventId, true, store: store);
    if (expectEvent) {
      expect(result.eventId, isNotNull);
      expect(
        (await store.db.query(
          'source_journal',
          columns: ['raw_event_json'],
          where: 'event_id=?',
          whereArgs: [result.eventId],
        )).single['raw_event_json'],
        isNotNull,
      );
    }
    return result;
  }

  Future<V3OutboxDrain> collect() async {
    await bridge.link(now: now);
    return collectV3OutboxInputs(
      source: source,
      queue: queue,
      discoverStored: false,
      refreshSource: (_) async {
        await bridge.link(now: now, pageBudget: 1);
      },
      inputFor: bridge.inputFor,
      now: () => now,
    );
  }

  Future<V3UploadResult> send(
    V3OutboxDrain drain, {
    Future<Map<String, Object?>?> Function(Map<String, Object?>)? journalEvidence,
  }) async {
    final result =
        await V3Upload(
          api: server,
          state: state,
          session: () async => IssuedUploadSession.fromJson({
            'protocol': 3,
            'purpose': 'upload',
            'session_id': sessionId,
            'key_id': '22222222-2222-4222-8222-222222222222',
            'account_id': owner,
            'policy_version': null,
            'issued_at': now.toIso8601String(),
            'renew_after': now
                .add(const Duration(minutes: 50))
                .toIso8601String(),
            'expires_at': now.add(const Duration(hours: 1)).toIso8601String(),
            'upload_scope': wire.issued(overrides: context).scope.fields,
          }),
          sequence: (_) async => ++sequence,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () => source.current(),
          now: () => now,
          runId: () async => '11111111-1111-4111-8111-111111111111',
          journalEvidence: journalEvidence ?? bridge.journalEvidence,
        ).run(
          inputs: drain.inputs,
          observations: drain.observations,
          version: '2.7.5',
          trigger: 'realtime',
          datasetKey: scope.datasetKey,
          accountId: owner,
          binding: {
            for (final key in [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ])
              key: context[key],
          },
        );
    await queue.acknowledgeSettlements(result.settlements, state: state);
    return result;
  }

  Future<void> drainAll() async {
    for (var pass = 0; pass < 20; pass++) {
      final drain = await collect();
      if (drain.inputs.isEmpty) return;
      await send(drain);
    }
    throw StateError('fixture did not drain');
  }
}
