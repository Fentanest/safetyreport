import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/share_upload_defaults.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/upload/community_ingest_client.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../community/sharing_fixture.dart';

class _UploadCounter implements CommunityUploader {
  var calls = 0;

  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async {
    calls++;
    return const UploadRunResult(runId: 'fixture', result: 'sent');
  }

  @override
  Future<DateTime?> nextDueAt() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'HTTP 503 on manifest schedules a retry and keeps all uploads waiting',
    () async {
      var requests = 0;
      final transport = MockClient((request) async {
        expect(request.url.path, '/functions/v1/community-ingest/manifest');
        requests++;
        return http.Response('{}', 503);
      });
      addTearDown(transport.close);
      final client = CommunityIngestClient(
        supabaseUrl: 'http://127.0.0.1:57721',
        publishableKey: 'fixture',
        httpClient: transport,
      );
      final uploader = _UploadCounter();
      final controller = CommunityUploadController();
      addTearDown(controller.stop);
      final statuses = <ManifestStatus>[];
      controller.start(
        () async => uploader,
        sharing: AllowedSharing(),
        prepareSharing: () async {
          final result = await client.fetchManifestPage('fixture', 'fixture');
          statuses.add(result.status);
          return result;
        },
      );
      await controller.idle();
      expect(requests, 1);
      expect(statuses, [ManifestStatus.serverError]);
      expect(uploader.calls, 0);
      expect(controller.scheduledAt, isNotNull);
    },
  );

  test(
    'first collection with a completed manifest prepares both reports for v3 upload',
    () async {
      final root = await Directory.systemTemp.createTemp('v4-collection-');
      final oldPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root.path);
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(root.path);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.sharingSelected: true,
      });
      final path = '${root.path}/community.db';
      final store = await CommunityStore.open(
        path: path,
        scopeRoot: '$path.scope',
      );
      addTearDown(() async {
        PathProviderPlatform.instance = oldPaths;
        await LocalDbService.closeDb();
        await CommunityStore.closeForTest(path);
        await root.delete(recursive: true);
      });
      await measureCollectionAfterManifest(store, root);
    },
  );
}

// Called with a fresh SQLite fixture in the unit test and an actual V4
// restarted-and-activated community database in the native process actor.
Future<void> measureCollectionAfterManifest(
  CommunityStore store,
  Directory root,
) async {
  final originalOwner = LocalDbService.currentKakaoId;
  LocalDbService.currentKakaoId = () async => testKakaoId;
  addTearDown(() {
    LocalDbService.currentKakaoId = originalOwner;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
  });
  await stampOwner(await LocalDbService.db);
  const owner = '33333333-3333-4333-8333-333333333333';
  const namespace = 'v4-collection-fixture';
  final fixtureJson = Platform.environment['SR_V4_COLLECTION_FIXTURE'];
  final fixture = fixtureJson == null
      ? null
      : (jsonDecode(fixtureJson) as Map).cast<String, Object?>();
  final manifest = fixture == null
      ? null
      : ManifestPage.fromJson((fixture['page'] as Map).cast<String, Object?>());
  final dataset = manifest?.datasetKey ?? 'a' * 64;
  final writerEpoch = manifest?.writerEpoch ?? 8;
  const grant = '66666666-6666-4666-8666-666666666667';
  final context = {
    'dataset_key': dataset,
    'contributor_fingerprint': normalContributor(owner),
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': grant,
    'writer_epoch': writerEpoch,
    'policy_version': 'collection-fixture',
  };
  final local = await store.localDatasetId();
  await store.setContext(context);
  final incarnation = await store.meta('db_incarnation') ?? 'fixture-db';
  if (await store.meta('db_incarnation') == null) {
    await store.setMeta('db_incarnation', incarnation);
  }
  await store.setMeta(
    localCaptureOriginMetaKey,
    jsonEncode({
      'owner_id': owner,
      'dataset_key': dataset,
      'contributor_fingerprint': context['contributor_fingerprint'],
      'grant_id': grant,
      'local_dataset_id': local,
      'db_incarnation': incarnation,
      'connection_id': context['connection_id'],
      'writer_epoch': writerEpoch,
      'revocation_revision': 0,
    }),
  );

  final old = fixture?['old'] as String? ?? 'fixture-old';
  final fresh = fixture?['fresh'] as String? ?? 'fixture-new';
  final reports = {old: 'SPP-2611-00000001', fresh: 'SPP-2611-00000002'};
  final prefix = sourceReportKeyPrefix(old);
  expect(
    await refreshServerCompleted(
      store: store,
      datasetKey: dataset,
      writerEpoch: writerEpoch,
      fetchPage: (_, _) async =>
          manifest ??
          ManifestPage(
            keys: [prefix],
            manifestToken: 'fixture',
            total: 1,
            datasetKey: dataset,
            writerEpoch: writerEpoch,
          ),
    ),
    isTrue,
  );
  expect(await store.db.query('source_journal'), isEmpty);

  Map<String, Object?> listRow(String id) => {
    'C_NO': id,
    'STTEMNT_NO': reports[id],
    'C_NOW': 10,
    'C_TITLE': '합성 신고',
  };
  StandaloneApiService.listForTest = (_, _) async => {
    'totalCnt': reports.length,
    'result': reports.keys.map(listRow).toList(),
  };
  final collected = <String>[];
  StandaloneApiService.detailForTest = (id) async {
    collected.add(id);
    final response = {
      ...listRow(id),
      'C_DATE': '2026-11-01',
      'C_A_TITLE': '자동차·교통위반',
      'C_A_CONTENTS': '합성 내용',
      'answers': [
        {
          'C_MANAGER_TYPE_NM': '수용',
          'C_MANAGE_CONTENTS': '합성 답변',
          'C_MANAGE_ORG_NAME': '시험기관',
          'C_DATE': '2026-11-02',
        },
      ],
    };
    return (result: response, envelope: {'result': response});
  };
  SyncEngine.openCommunityStoreForTest = () async => store;
  SyncEngine.projectNamespaceForTest = namespace;
  SyncEngine.retryFileForTest = File('${root.path}/retry.json');
  SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
  final sharing = SharingStatusService(
    store: store,
    serverCheck: () async => SharingServerDecision.allowed,
  );
  final failures = <Object>[];
  final service = buildDefaultShareUploadService(
    store: store,
    sharing: sharing,
    projectNamespace: namespace,
    jobWrite: store.transaction,
    collectorWrite: store.transaction,
    scheduleExistingWake: (_, _) async {},
    reportFailure: (error, _) => failures.add(error),
    backgroundWorker: true,
  );
  final scope = (await service.currentScope())!;
  await service.startOrResume(
    scope,
    reason: ShareUploadStartReason.existingConsentAfterUpdate,
  );
  await service.idle();
  expect(failures, isEmpty);
  expect((await service.readProgress(scope))!.collectionComplete, isTrue);
  expect(collected, unorderedEquals([old, fresh]));
  expect(
    (await store.db.query('server_completed')).single['key_prefix'],
    prefix,
  );

  const lease = 'v4-collection-fixture';
  await store.acquireLease('upload', lease, const Duration(minutes: 5));
  final fence = v3QueueFence(
    store: store,
    local: local,
    context: context,
    leaseOwner: lease,
  );
  final state = SqlV3State(
    store.db,
    v3StateScope(owner: owner, local: local, dataset: dataset),
  );
  final source = V3StoredSource(
    db: await LocalDbService.db,
    current: () => fence(store.db),
  );
  final queue = V3SourceQueue(
    store.db,
    v3NormalQueueScope(
      namespace: namespace,
      owner: owner,
      local: local,
      context: context,
    ),
    current: fence,
    writeExecutor: store.transaction,
  );
  final bridge = NormalCaptureBridge(
    queue: queue,
    source: source,
    state: state,
    stateIn: state.inExecutor,
    scope: scope,
    context: context,
    sharing: sharing,
  );
  await bridge.initialize();
  await bridge.link();
  final drain = await collectV3OutboxInputs(
    source: source,
    queue: queue,
    discoverStored: false,
    refreshSource: (_) => bridge.link(pageBudget: 1).then((_) {}),
    inputFor: bridge.inputFor,
  );
  expect(
    drain.inputs.map((row) => row['source_report_id']),
    unorderedEquals([old, fresh]),
  );
  if (fixture != null) {
    // Only the disposable fixture's synthetic IDs leave the app actor.
    // ignore: avoid_print
    print(
      'V4_COLLECTOR:${jsonEncode(drain.inputs.map((row) => row['source_report_id']).toList())}',
    );
  }
}
