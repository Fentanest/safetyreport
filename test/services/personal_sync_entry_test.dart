import 'dart:async';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/v3/app_runtime.dart'
    show collectV3OutboxInputs, v3QueueFence;
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/normal_capture_bridge.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/file_storage.dart'
    show DatabaseStorageBusy;
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/community/upload/share_upload_defaults.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'dart:convert';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auto_sync_service.dart';
import 'package:safetyreport/services/standalone_pending_queue_store.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/work_log.dart';
import '../support/kakao_owner.dart';
import '../support/capture_judge.dart';
import '../community/v3/upload_test.dart' as wire_fixture;
import '../community/v3/resume_review_regression_test.dart' as signing;

class _HeldSession implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      const auth.AuthSessionIdentity(
        owner: '33333333-3333-4333-8333-333333333333',
        loginInstance: 'hold-login',
      );
}

class _StartDbFailure extends DatabaseException {
  _StartDbFailure(this.resultCode) : super('SECRET account/path/SQL');
  final int resultCode;
  @override
  int? getResultCode() => resultCode;
  @override
  Object? get result => null;
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _ProbeUploader implements CommunityUploader {
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) async =>
      const UploadRunResult(runId: 'test', result: 'sent');
  @override
  Future<DateTime?> nextDueAt() async => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  late PathProviderPlatform paths;
  int details = 0, manifests = 0, sharedWakes = 0;
  final ids = ['personal-1', 'personal-2', 'personal-3'];
  String number(String id) => 'SPP-2611-${id.split('-').last.padLeft(8, '0')}';
  Map<String, dynamic> detail(String id) => {
    'C_NO': id,
    'STTEMNT_NO': number(id),
    'C_TITLE': '합성 신고',
    'C_NOW': 10,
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
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await LocalDbService.closeDb();
    dir = await Directory.systemTemp.createTemp('personal-entry-');
    await databaseFactory.setDatabasesPath(dir.path);
    paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
    });
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setContext({
      'dataset_key': 'a' * 64,
      'contributor_fingerprint': 'synthetic-fingerprint',
      'connection_id': 'connection-before',
      'consent_grant_id': 'grant-before',
      'writer_epoch': 7,
    });
    await store.setMeta('access_explicit_denial_v1', 'consent_revoked');
    await store.setMeta('access_denial_revision_v1', '1');
    await stampOwner(await LocalDbService.db);
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'synthetic-namespace';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    details = manifests = sharedWakes = 0;
    SyncEngine.ensureManifestFresh = () async {
      manifests++;
      throw StateError('shared server is unavailable');
    };
    CommunityUploadHooks.wakeUpload = (_) {
      sharedWakes++;
    };
    StandaloneApiService.listForTest = (_, _) async => {
      'totalCnt': ids.length,
      'result': [
        for (final id in ids)
          {
            'C_NO': id,
            'STTEMNT_NO': number(id),
            'C_NOW': 10,
            'C_TITLE': '합성 신고',
          },
      ],
    };
    StandaloneApiService.detailForTest = (id) async {
      details++;
      if (details == 1) {
        await store.setContext({
          'dataset_key': 'a' * 64,
          'contributor_fingerprint': 'new-shared-fingerprint',
          'connection_id': 'connection-after',
          'consent_grant_id': 'grant-after',
          'writer_epoch': 8,
        });
        await store.setMeta('access_explicit_denial_v1', 'suspended');
        await store.setMeta('access_denial_revision_v1', '2');
      }
      final response = detail(id);
      return (result: response, envelope: {'result': response});
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (_) async => null,
        );
  });
  tearDown(() async {
    DbOptimize.resetForTest();
    SyncOperationAdmission.ownershipSessionsForTest = null;
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    SyncEngine.ensureManifestFresh = null;
    CommunityUploadHooks.wakeUpload = null;
    PathProviderPlatform.instance = paths;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<void> assertPrivate() async {
    expect(details, 3);
    expect(manifests, 0);
    expect(sharedWakes, 0);
    final db = await LocalDbService.db;
    expect(await db.query('reports'), hasLength(3));
    expect(await db.query('report_detail_raw'), hasLength(3));
    expect(await store.db.query('source_journal'), isEmpty);
    expect(await store.db.query('outbox'), isEmpty);
    final tables = await store.db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE name='v3_source_queue'",
    );
    if (tables.isNotEmpty) {
      expect(await store.db.query('v3_source_queue'), isEmpty);
    }
    expect(
      await db.rawQuery(
        "SELECT key FROM sync_meta WHERE key GLOB 'community_capture_commit_v1:*'",
      ),
      isEmpty,
    );
  }

  for (final scenario in [
    (
      error: CaptureStoreUnavailable('local_capture_scope_unavailable'),
      code: 'preparation_unverified',
      kind: 'state',
      message: '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: StateError('SECRET account/path/SQL'),
      code: 'unavailable',
      kind: 'state',
      message: '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: const AuthFenceWait('auth_session_mismatch'),
      code: 'auth_session_mismatch',
      kind: 'other',
      message: '개별 확인을 시작하지 못했어요. 잠시 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: _StartDbFailure(13),
      code: 'store_unavailable',
      kind: 'sqlite',
      message:
          '휴대폰 저장공간이 부족해 개별 확인을 시작하지 못했어요. 공간을 비운 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: _StartDbFailure(5),
      code: 'StorageWait',
      kind: 'sqlite',
      message:
          '다른 작업이 자료를 사용 중이라 개별 확인을 시작하지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: const DatabaseStorageBusy(),
      code: 'StorageWait',
      kind: 'sqlite_busy',
      message:
          '다른 작업이 자료를 사용 중이라 개별 확인을 시작하지 못했어요. 그 작업이 끝난 뒤 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
    (
      error: _StartDbFailure(10),
      code: 'store_unavailable',
      kind: 'sqlite',
      message:
          '휴대폰 저장소에서 읽거나 쓰는 중 오류가 났어요. 개별 확인을 시작하지 않았어요. 다시 시도해 주세요. 대기 중인 신고는 그대로 남아 있어요.',
    ),
  ]) {
    test(
      'actual drain start failure records ${scenario.code}/${scenario.kind} without private details: ${scenario.error.runtimeType}/${scenario.error is DatabaseException ? (scenario.error as DatabaseException).getResultCode() : ''}',
      () async {
        final diagnostics = <String>[];
        final events = <SyncEvent>[];
        RuntimeDiagnostics.sink = diagnostics.add;
        final subscription = SyncEngine.events.listen(events.add);
        addTearDown(() async {
          RuntimeDiagnostics.sink = null;
          await subscription.cancel();
        });
        SyncEngine.openCommunityStoreForTest = () async => throw scenario.error;
        await StandalonePendingQueueStore.append([number(ids.first)]);
        expect(
          await StandaloneAutoSyncService.drainIfPending(
            backgroundWorker: true,
            // The community store cannot open in this scenario: the backfill
            // side's explicit personal-only judgment for exactly that case.
            sharing: personalOnlyInTest,
          ),
          false,
        );
        await Future<void>.delayed(Duration.zero);
        final records = diagnostics
            .map(
              (line) =>
                  jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
                      as Map,
            )
            .where(
              (row) =>
                  row['event'] == 'backgroundCheck' && row['stage'] == 'error',
            );
        expect(records, hasLength(1));
        expect(records.single['code'], scenario.code);
        expect(records.single['error'], scenario.kind);
        expect(
          events
              .where((e) => e.type == SyncEventType.log)
              .map((e) => e.message),
          contains(scenario.message),
        );
        expect(diagnostics.join(), isNot(contains('SECRET')));
        expect(events.map((e) => e.message).join(), isNot(contains('SECRET')));
        expect(
          StandalonePendingQueueStore.read(
            await SharedPreferences.getInstance(),
          ),
          [number(ids.first)],
        );
        expect(details, 0);
        expect(await store.db.query('source_journal'), isEmpty);
      },
    );
  }

  test(
    'actual SyncEngine.start completes private rows despite shared denial and mid-run sharing churn',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      await (await SharedPreferences.getInstance()).setBool(
        AppPrefsKeys.secureStorageV11Initialized,
        true,
      );
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      WorkLog.enabledForTest = true;
      messenger.setMockMethodCallHandler(WorkLog.channel, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() {
        WorkLog.enabledForTest = null;
        messenger.setMockMethodCallHandler(WorkLog.channel, null);
      });
      final result = await SyncEngine.start(
        sharing: personalOnlyInTest,
        fullSync: true,
        preserveDataset: true,
        backgroundWorker: true,
      );
      expect(result.failed, isFalse);
      expect(result.done, 3);
      expect(result.errors, 0);
      expect(result.cancelled, isFalse);
      await assertPrivate();
      expect(calls, isEmpty);
      expect(
        (await SharedPreferences.getInstance()).get('work_log_writer_failure'),
        isNull,
      );
    },
  );
  test(
    'actual notification drain saves private rows despite shared denial and mid-run sharing churn',
    () async {
      for (final id in ids) {
        await LocalDbService.upsertReport(
          Report.fromJson({'ID': id, '신고번호': number(id)}),
          'other',
          '',
        );
      }
      await StandalonePendingQueueStore.append([
        for (final id in ids) number(id),
      ]);
      expect(
        await StandaloneAutoSyncService.drainIfPending(sharing: personalOnlyInTest, backgroundWorker: true),
        isTrue,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(StandalonePendingQueueStore.read(prefs), isEmpty);
      await assertPrivate();
    },
  );
  Future<Map<String, Object?>> knownGrant() async {
    const owner = '33333333-3333-4333-8333-333333333333';
    final ctx = {
      'dataset_key': 'a' * 64,
      'contributor_fingerprint': normalContributor(owner),
      'connection_id': 'connection-before',
      'consent_grant_id': 'grant-before',
      'writer_epoch': 7,
    };
    await store.setContext(ctx);
    await store.setMeta('db_incarnation', 'draft-db');
    await store.db.delete(
      'meta',
      where: 'key=?',
      whereArgs: ['access_explicit_denial_v1'],
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('sharing_selected_v1', true);
    return {
      'owner_id': owner,
      'dataset_key': ctx['dataset_key'],
      'contributor_fingerprint': ctx['contributor_fingerprint'],
      'grant_id': ctx['consent_grant_id'],
      'local_dataset_id': await store.localDatasetId(),
      'db_incarnation': 'draft-db',
      'connection_id': ctx['connection_id'],
      'writer_epoch': 7,
      'revocation_revision': 0,
    };
  }

  test(
    'actual collection pins no-grant before the first response; mid-response consent only affects later requests',
    () async {
      final row = await knownGrant();
      var server = 0;
      final sharing = SharingStatusService(
        store: store,
        serverCheck: () async {
          server++;
          return SharingServerDecision.allowed;
        },
      );
      StandaloneApiService.detailForTest = (id) async {
        details++;
        if (details == 1) {
          await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        }
        final response = detail(id);
        return (result: response, envelope: {'result': response});
      };
      final result = await SyncEngine.start(
        fullSync: true,
        preserveDataset: true,
        backgroundWorker: true,
        sharing: sharing,
      );
      expect(result.failed, isFalse);
      expect(result.done, 3);
      expect(server, 0);
      final rows = await store.db.query(
        'source_journal',
        orderBy: 'source_report_id',
      );
      expect(rows.map((r) => r['source_report_id']), ids.skip(1));
      expect(rows.every((r) => r['personal_save_state'] == 'saved'), isTrue);
      expect(await store.db.query('outbox'), isEmpty);
    },
  );
  for (final held in ['server', 'manifest']) {
    test(
      'actual collection finishes three private saves while detached $held preparation is latched',
      () async {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        final latch = Completer<void>(), entered = Completer<void>();
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async {
            if (held == 'server') {
              if (!entered.isCompleted) entered.complete();
              await latch.future;
            }
            return SharingServerDecision.allowed;
          },
        );
        final controller = CommunityUploadController();
        addTearDown(controller.stop);
        controller.start(
          () async => _ProbeUploader(),
          sharing: sharing,
          buildParticipating: (_) async => _ProbeUploader(),
          prepareSharing: () async {
            if (held == 'manifest') {
              if (!entered.isCompleted) entered.complete();
              await latch.future;
            }
            return const ManifestResult(ManifestStatus.ok);
          },
        );
        CommunityUploadHooks.wakeParticipatingUpload =
            controller.wakeWithParticipation;
        addTearDown(() => CommunityUploadHooks.wakeParticipatingUpload = null);
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        await entered.future;
        final result = await SyncEngine.start(
          fullSync: true,
          preserveDataset: true,
          backgroundWorker: true,
          sharing: sharing,
        );
        expect(result.failed, isFalse);
        expect(result.done, 3);
        expect(details, 3);
        expect(latch.isCompleted, isFalse);
        expect(
          await (await LocalDbService.db).query('report_detail_raw'),
          hasLength(3),
        );
        expect(
          (await store.db.query(
            'source_journal',
          )).every((r) => r['personal_save_state'] == 'saved'),
          isTrue,
        );
        expect(await store.db.query('outbox'), isEmpty);
        controller.stop();
        latch.complete();
        await controller.idle();
      },
    );
  }
  test(
    'actual default grant factory collects once with original checkpoint and resumes without refetch',
    () async {
      final row = await knownGrant();
      await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
      final sharing = SharingStatusService(
        store: store,
        serverCheck: () async => SharingServerDecision.allowed,
      );
      StandaloneApiService.detailForTest = (id) async {
        details++;
        final response = detail(id);
        return (result: response, envelope: {'result': response});
      };
      final failures = <Object>[];
      final due = <DateTime?>[];
      final service = buildDefaultShareUploadService(
        store: store,
        sharing: sharing,
        projectNamespace: 'synthetic-namespace',
        jobWrite: store.transaction,
        collectorWrite: store.transaction,
        scheduleExistingWake: (scope, at) async {
          due.add(at);
        },
        reportFailure: (error, stack) {
          failures.add(error);
        },
        backgroundWorker: true,
      );
      final scope = (await service.currentScope())!;
      await service.startOrResume(
        scope,
        reason: ShareUploadStartReason.existingConsentAfterUpdate,
      );
      await service.idle();
      expect(failures, isEmpty);
      expect(details, 3);
      final progress = (await service.readProgress(scope))!;
      expect(progress.collectionComplete, isTrue);
      expect(progress.checkedReports, 3);
      expect(progress.pendingReports, 3);
      expect(progress.completedReports, 0);
      expect(progress.unconfirmedReports, 0);
      final cp = await store.db.rawQuery(
        'SELECT key,value FROM meta WHERE key GLOB ?',
        ['${shareFullSyncKey(scope)}:collected:*'],
      );
      expect(cp, hasLength(3));
      expect(
        cp.every((r) => jsonDecode(r['value'] as String)['raw_ready'] == true),
        isTrue,
      );
      await service.startOrResume(
        scope,
        reason: ShareUploadStartReason.existingConsentAfterUpdate,
      );
      await service.recoverDueCurrent();
      await service.idle();
      expect(details, 3);
      expect(await service.nextDueCurrent(), isNull);
      expect(
        await (await LocalDbService.db).query('report_detail_raw'),
        hasLength(3),
      );
    },
  );
  for (final previous in ['offline', 'denied']) {
    test(
      'reconsent full job sends $previous private observations exactly once across pause and resume',
      () async {
        final prior = await knownGrant();
        await store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode({'revocation_revision': 1}),
        );
        final oldSharing = SharingStatusService(
          store: store,
          serverCheck: () async => previous == 'denied'
              ? SharingServerDecision.denied
              : SharingServerDecision.unknown,
        );
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        final personalOnly = await SyncEngine.start(
          fullSync: true,
          preserveDataset: true,
          backgroundWorker: true,
          sharing: oldSharing,
        );
        expect(personalOnly.failed, false);
        expect(details, 3);
        expect(
          await (await LocalDbService.db).query('report_detail_raw'),
          hasLength(3),
        );
        expect(await store.db.query('source_journal'), isEmpty);
        expect(await store.db.query('outbox'), isEmpty);

        const grant = '66666666-6666-4666-8666-666666666667';
        final ctx = {
          'dataset_key': prior['dataset_key'],
          'contributor_fingerprint': prior['contributor_fingerprint'],
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'consent_grant_id': grant,
          'writer_epoch': 8,
          'policy_version': 'test',
        };
        await store.setContext(ctx);
        await store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode({
            ...prior,
            'grant_id': grant,
            'connection_id': ctx['connection_id'],
            'writer_epoch': 8,
            'revocation_revision': 2,
          }),
        );
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async => SharingServerDecision.allowed,
        );
        details = 0;
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = {...detail(id), 'C_TITLE': 'fresh-reconsent'};
          return (result: response, envelope: {'result': response});
        };
        final failures = <Object>[];
        final due = <DateTime?>[];
        late PersistentShareUploadService service;
        late ShareUploadScope scope;
        var interrupted = false;
        service = buildDefaultShareUploadService(
          store: store,
          sharing: sharing,
          projectNamespace: 'synthetic-namespace',
          jobWrite: store.transaction,
          collectorWrite: <T>(action) async {
            final value = await store.transaction(action);
            final checked = await store.db.rawQuery(
              'SELECT key FROM meta WHERE key GLOB ?',
              ['${shareFullSyncKey(scope)}:collected:*'],
            );
            if (!interrupted && checked.isNotEmpty) {
              interrupted = true;
              await service.pause(scope);
            }
            return value;
          },
          scheduleExistingWake: (_, at) async {
            due.add(at);
          },
          reportFailure: (error, _) {
            failures.add(error);
          },
          backgroundWorker: true,
        );
        scope = (await service.currentScope())!;
        await service.startOrResume(
          scope,
          reason: ShareUploadStartReason.consentGranted,
        );
        await service.idle();
        expect(interrupted, true);
        expect(details, 1);
        expect(failures, isEmpty);
        expect((await service.readProgress(scope))!.collectionComplete, false);
        expect(await store.db.query('source_journal'), hasLength(1));

        await store.acquireLease(
          'upload',
          'reconsent-test',
          const Duration(minutes: 10),
        );
        final local = scope.localDatasetId;
        final fence = v3QueueFence(
          store: store,
          local: local,
          context: ctx,
          leaseOwner: 'reconsent-test',
        );
        final state = SqlV3State(
          store.db,
          v3StateScope(
            owner: scope.ownerId,
            local: local,
            dataset: scope.datasetKey,
          ),
        );
        final source = V3StoredSource(
          db: await LocalDbService.db,
          current: () => fence(store.db),
        );
        final queue = V3SourceQueue(
          store.db,
          v3NormalQueueScope(
            namespace: scope.projectNamespace,
            owner: scope.ownerId,
            local: local,
            context: ctx,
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
          context: ctx,
          sharing: sharing,
        );
        await bridge.initialize();
        final server = wire_fixture.Api()..receiptState = 'published';
        var actual = 0, sequence = 0;
        final client = MockClient((request) async {
          actual++;
          final body =
              (jsonDecode(
                        utf8.decode(
                          request.headers['Content-Encoding'] == 'gzip'
                              ? gzip.decode(request.bodyBytes)
                              : request.bodyBytes,
                        ),
                      )
                      as Map)
                  .cast<String, Object?>();
          final receipt = request.url.path.endsWith('/receipts');
          final value = await server.post(
            receipt ? 'community-ingest-v3/receipts' : 'community-ingest-v3',
            body,
            compressed: !receipt,
          );
          return http.Response(jsonEncode(value), 200);
        });
        addTearDown(client.close);
        final api = V3Http(
          origin: 'https://reconsent.invalid',
          publicKey: 'synthetic',
          client: client,
          token: ({rejected}) async => 'synthetic',
          current: () => fence(store.db),
        );
        Future<void> pump() async {
          await bridge.link();
          final drain = await collectV3OutboxInputs(
            source: source,
            queue: queue,
            discoverStored: false,
            refreshSource: (_) => bridge.link(pageBudget: 1).then((_) {}),
            inputFor: bridge.inputFor,
          );
          final result =
              await V3Upload(
                api: api,
                state: state,
                session: () async => wire_fixture.issued(overrides: ctx),
                sequence: (_) async => ++sequence,
                sign: (_) async => signing.der(),
                current: () => fence(store.db),
                runId: () async => 'new-grant-job',
                journalEvidence: bridge.journalEvidence,
              ).run(
                inputs: drain.inputs,
                observations: drain.observations,
                version: '2.7.6',
                trigger: 'realtime',
                datasetKey: scope.datasetKey,
                accountId: scope.ownerId,
                binding: {
                  for (final key in [
                    'connection_id',
                    'consent_grant_id',
                    'writer_epoch',
                  ])
                    key: ctx[key],
                },
              );
          await queue.acknowledgeSettlements(result.settlements, state: state);
        }

        await pump();
        expect(server.sent, hasLength(1));
        await service.startOrResume(
          scope,
          reason: ShareUploadStartReason.resume,
        );
        await service.idle();
        expect(failures, isEmpty);
        expect(
          details,
          3,
          reason:
              'same grant checkpoint resumes after the first committed government observation',
        );
        await pump();
        await pump();
        expect(server.sent, hasLength(3));
        final sentIds = server.sent
            .map(
              (body) =>
                  ((body['events'] as List).single as Map)['source_report_id'],
            )
            .toList();
        expect(sentIds.toSet(), ids.toSet());
        for (final id in ids) {
          expect(sentIds.where((sent) => sent == id), hasLength(1));
        }
        for (final body in server.sent) {
          expect(body['consent_grant_id'], grant);
          expect(
            (((body['events'] as List).single as Map)['raw'] as Map)['body'],
            contains('fresh-reconsent'),
          );
        }
        final progress = (await service.readProgress(scope))!;
        expect(progress.collectionComplete, true);
        expect(progress.checkedReports, 3);
        expect(progress.completedReports, 3);
        expect(progress.pendingReports, 0);
        final before = actual;
        await service.startOrResume(
          scope,
          reason: ShareUploadStartReason.resume,
        );
        await service.idle();
        await pump();
        expect(actual, before);
        expect(details, 3);
      },
    );
  }
  for (final automatic in [false, true]) {
    test(
      'D220 actual ${automatic ? "notification drain" : "SyncEngine.start"} completes private rows under confirmed ownership hold',
      () async {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        await store.db.execute(AuthCommitFence.schema);
        await store.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': 'draft-db',
          'auth_generation': 1,
          'phase': 'stable',
          'owner_id': row['owner_id'],
          'login_instance': 'hold-login',
        });
        SyncOperationAdmission.ownershipSessionsForTest = _HeldSession();
        await store.setMeta(
          ownershipUploadKey('draft-db', row['owner_id'] as String),
          jsonEncode({
            'state': 'blocked',
            'reason': 'ownership_conflict',
            'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
            'revision': '7',
            'blocked_at': '2026-11-03T08:00:00Z',
          }),
        );
        var checks = 0;
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async {
            checks++;
            return SharingServerDecision.denied;
          },
        );
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        if (automatic) {
          for (final id in ids) {
            await LocalDbService.upsertReport(
              Report.fromJson({'ID': id, '신고번호': number(id)}),
              'other',
              '',
            );
          }
          await StandalonePendingQueueStore.append([
            for (final id in ids) number(id),
          ]);
          expect(
            await StandaloneAutoSyncService.drainIfPending(
              backgroundWorker: true,
              sharing: sharing,
            ),
            isTrue,
          );
        } else {
          final result = await SyncEngine.start(
            fullSync: true,
            preserveDataset: true,
            backgroundWorker: true,
            sharing: sharing,
          );
          expect(result.failed, isFalse);
          expect(result.done, 3);
        }
        expect(checks, 0);
        await assertPrivate();
      },
    );
  }
  for (final state in [
    'unwired',
    'unselected',
    'hold',
    'revoked',
    'oldGrant',
    'sameGrant',
  ]) {
    test(
      'actual reparse personal commit and original grant scope ($state)',
      () async {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async => SharingServerDecision.allowed,
        );
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        expect(
          (await SyncEngine.start(
            fullSync: true,
            preserveDataset: true,
            backgroundWorker: true,
            sharing: sharing,
          )).done,
          3,
        );
        final before = (await store.db.query('source_journal')).length;
        if (state == 'unselected') {
          await (await SharedPreferences.getInstance()).setBool(
            'sharing_selected_v1',
            false,
          );
        }
        if (state == 'revoked') {
          await store.setMeta(
            localCaptureOriginMetaKey,
            jsonEncode({'revocation_revision': 1}),
          );
        }
        if (state == 'oldGrant') {
          row['grant_id'] = 'new-grant';
          await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
          final ctx = (await store.activeContext())!;
          await store.setContext({
            for (final k in [
              'dataset_key',
              'contributor_fingerprint',
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
              'policy_version',
            ])
              if (ctx[k] != null) k: ctx[k],
            'consent_grant_id': 'new-grant',
          });
        }
        if (state == 'hold') {
          await store.setMeta(
            ownershipUploadKey('draft-db', row['owner_id'] as String),
            jsonEncode({
              'state': 'blocked',
              'reason': 'ownership_conflict',
              'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
              'revision': '7',
              'blocked_at': '2026-11-03T08:00:00Z',
            }),
          );
        }
        final base = (await LocalDbService.readReparseBase(ids.first))!;
        final parsed = Report.fromJson({
          ...base,
          '처리내용': '재파싱 후 개인 내용',
          'ssnpc_cd': 'new-parser-code',
        });
        final tally = <String, int>{};
        await DbOptimize.saveReparsed(
          parsed,
          'new-parser-entry',
          'other',
          openStore: () async => store,
          projectNamespace: 'synthetic-namespace',
          sharing: state == 'unwired' ? personalOnlyInTest : sharing,
          tallyEvents: tally,
        );
        final saved = (await (await LocalDbService.db).query(
          'reports',
          where: 'ID=?',
          whereArgs: [ids.first],
        )).single;
        expect(saved['처리내용'], '재파싱 후 개인 내용');
        final after = (await store.db.query('source_journal')).length;
        expect(after - before, state == 'sameGrant' ? 1 : 0);
        expect(await store.db.query('outbox'), isEmpty);
        final queueTable = await store.db.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE name='v3_source_queue'",
        );
        if (queueTable.isNotEmpty) {
          expect(await store.db.query('v3_source_queue'), isEmpty);
        }
        expect(tally['events'] ?? 0, state == 'sameGrant' ? 1 : 0);
        if (state != 'sameGrant') {
          expect(DbOptimizeState.jobForStatus()!['log'], isNotEmpty);
        }
      },
    );
  }
  for (final selected in [false, true]) {
    test(
      'manual full rotation preserves original grant before detail; selected=$selected',
      () async {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        if (!selected) {
          await (await SharedPreferences.getInstance()).setBool(
            'sharing_selected_v1',
            false,
          );
        }
        final old = await store.localDatasetId();
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async => SharingServerDecision.allowed,
        );
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final origin = await sharing.readLocalCaptureOrigin();
          expect(origin.localDatasetId, await store.localDatasetId());
          expect(origin.consentGrantId, row['grant_id']);
          expect(origin.revocationRevision, 0);
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        final result = await SyncEngine.start(
          fullSync: true,
          backgroundWorker: true,
          sharing: sharing,
        );
        expect(result.failed, isFalse);
        expect(result.done, 3);
        expect(await store.localDatasetId(), selected ? isNot(old) : old);
        final rows = await store.db.query('source_journal');
        expect(rows, hasLength(selected ? 3 : 0));
        expect(rows.every((r) => r['local_dataset_id'] != old), isTrue);
        expect(await store.db.query('outbox'), isEmpty);
      },
    );
  }
  test(
    'D217 actual rebuild backup and private raw finish without shared gate or manifest',
    () async {
      StandaloneApiService.detailForTest = (id) async {
        details++;
        final response = detail(id);
        return (result: response, envelope: {'result': response});
      };
      var gates = 0;
      final rebuild = CommunityRebuild(
        store: store,
        sharing: SharingStatusService(store: store),
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => 'official-synthetic',
        personalCheck: () async => RebuildPersonalAccess.ready,
        gateFresh: () async {
          gates++;
          return false;
        },
        gateCheck: () async {
          gates++;
          return const ManifestResult(ManifestStatus.auth);
        },
        manifestCheck: () async {
          manifests++;
          return const ManifestResult(ManifestStatus.network);
        },
        personalDbPath: LocalDbService.getDbPath,
      );
      addTearDown(rebuild.dispose);
      final result = await rebuild.start(confirmedBy: 'test');
      expect(
        result,
        isTrue,
        reason: '${rebuild.state} ${rebuild.job?["last_error"]}',
      );
      expect(rebuild.result.personalComplete, isTrue);
      expect(rebuild.sharingProgress.phase, RebuildSharingPhase.notSelected);
      expect(gates, 0);
      expect(details, 3);
      expect(manifests, 0);
      expect(
        await (await LocalDbService.db).query('report_detail_raw'),
        hasLength(3),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('report_latest_staging'), isEmpty);
      expect(await store.meta('source_generation'), isNull);
      final backup = File(rebuild.job!['backup_ref'] as String);
      expect(await backup.exists(), isTrue);
      final first = await backup.readAsBytes();
      await rebuild.resume();
      expect(details, 3);
      expect(await backup.readAsBytes(), first);
    },
  );

  for (final mode in [
    'selected-only',
    'revoked',
    'held',
    'server-pending',
    'missing-proof',
    'checkpoint-crash',
  ]) {
    test('D217 actual private rebuild boundary $mode', () async {
      SharingStatusService? sharing;
      if (['revoked', 'held', 'server-pending'].contains(mode)) {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        if (mode == 'revoked') {
          await store.setMeta(
            localCaptureOriginMetaKey,
            jsonEncode({'revocation_revision': 1}),
          );
        }
        if (mode == 'held') {
          await store.setMeta(
            ownershipUploadKey('draft-db', row['owner_id'] as String),
            jsonEncode({
              'state': 'blocked',
              'reason': 'ownership_conflict',
              'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
              'revision': '7',
              'blocked_at': '2026-11-03T08:00:00Z',
            }),
          );
        }
      }
      if (mode == 'selected-only') {
        await (await SharedPreferences.getInstance()).setBool(
          'sharing_selected_v1',
          true,
        );
      }
      var checks = 0, gates = 0;
      final never = Completer<SharingServerDecision>();
      sharing = SharingStatusService(
        store: store,
        serverCheck: () {
          checks++;
          return never.future;
        },
      );
      StandaloneApiService.detailForTest = (id) async {
        details++;
        final response = detail(id);
        return (result: response, envelope: {'result': response});
      };
      if (mode == 'checkpoint-crash') {
        // 개인 DB 의 fetched 항목·증거를 남기는 쓰기가 한 건에서 중간에 끊긴다.
        await (await LocalDbService.db).execute(
          "CREATE TRIGGER fail_rebuild_cp BEFORE INSERT ON sync_meta WHEN NEW.key GLOB 'rebuild_v2:item:*:personal-2' AND json_extract(NEW.value,'\$.state')='fetched' BEGIN SELECT RAISE(ABORT,'fixture checkpoint crash'); END",
        );
      }
      final rebuild = CommunityRebuild(
        store: store,
        localDatasetId: store.localDatasetId,
        sourceNamespace: () async => 'official-synthetic',
        personalCheck: () async => RebuildPersonalAccess.ready,
        sharing: sharing,
        gateFresh: () {
          gates++;
          return Completer<bool>().future;
        },
        manifestCheck: () {
          manifests++;
          return Completer<ManifestResult>().future;
        },
        personalDbPath: LocalDbService.getDbPath,
      );
      addTearDown(rebuild.dispose);
      final success = await rebuild
          .start(confirmedBy: 'test')
          .timeout(const Duration(seconds: 10));
      final backup = File(rebuild.job!['backup_ref'] as String);
      final original = await backup.readAsBytes();
      expect(details, 3);
      expect(checks, 0);
      expect(gates, 0);
      expect(manifests, 0);
      expect(
        await (await LocalDbService.db).query('report_detail_raw'),
        hasLength(3),
      );
      if (mode == 'checkpoint-crash') {
        expect(success, isFalse);
        expect(rebuild.result.personalComplete, isFalse);
        final failedRetryable = await PersonalRebuildState.itemIdsInStates(
          await LocalDbService.db,
          rebuild.job!['run_id'] as String,
          {'failed_retryable'},
        );
        expect(failedRetryable, [ids[1]]);
        await (await LocalDbService.db).execute('DROP TRIGGER fail_rebuild_cp');
        await rebuild.resume();
        expect(rebuild.result.personalComplete, isTrue);
        expect(details, 4);
        expect(await backup.readAsBytes(), original);
      } else {
        expect(
          success,
          isTrue,
          reason: '${rebuild.state} ${rebuild.job?["last_error"]}',
        );
      }
      if (mode == 'missing-proof') {
        final run = rebuild.job!['run_id'] as String;
        await (await LocalDbService.db).transaction((tx) async {
          await PersonalRebuildState.updateItem(
            tx,
            run,
            ids.first,
            (item) => {...item, 'proof': null},
          );
          await PersonalRebuildState.updateJob(tx, run, {
            'state': RebuildStates.validating,
            'phase': 'validate',
          });
        });
        await rebuild.resume();
        expect(rebuild.result.personalComplete, isFalse);
        expect(details, 3);
        expect(
          rebuild.job!['last_error'],
          contains('rebuild_personal_commit_missing'),
        );
        expect(await backup.readAsBytes(), original);
      }
      if (mode == 'held') {
        expect(rebuild.sharingProgress.phase, RebuildSharingPhase.blocked);
        expect(rebuild.sharingProgress.reasonCode, 'ownership_blocked');
      }
      expect(
        await store.db.query('source_journal'),
        hasLength(mode == 'server-pending' ? 3 : 0),
      );
      expect(await store.db.query('outbox'), isEmpty);
      expect(await store.meta('source_generation'), isNull);
      if (mode == 'server-pending') {
        expect(rebuild.sharingProgress.phase, RebuildSharingPhase.pending);
        expect(
          await store.meta(
            'rebuild_shared_pending_v1:${rebuild.job!["run_id"]}',
          ),
          isNotNull,
        );
      }
    });
  }
  for (final automatic in [false, true]) {
    test(
      'deferred ${automatic ? "notification" : "manual"} retains injected sharing through real queue resume',
      () async {
        final row = await knownGrant();
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(row));
        final sharing = SharingStatusService(
          store: store,
          serverCheck: () async => SharingServerDecision.allowed,
        );
        StandaloneApiService.detailForTest = (id) async {
          details++;
          final response = detail(id);
          return (result: response, envelope: {'result': response});
        };
        DbOptimizeState.update(state: 'running', stage: 'running');
        if (automatic) {
          for (final id in ids) {
            await LocalDbService.upsertReport(
              Report.fromJson({'ID': id, '신고번호': number(id)}),
              'other',
              '',
            );
          }
          await StandalonePendingQueueStore.append([
            for (final id in ids) number(id),
          ]);
          expect(
            await StandaloneAutoSyncService.drainIfPending(
              backgroundWorker: true,
              sharing: sharing,
            ),
            isFalse,
          );
        } else {
          expect(
            (await SyncEngine.start(
              fullSync: true,
              preserveDataset: true,
              backgroundWorker: true,
              sharing: sharing,
            )).busy,
            isTrue,
          );
        }
        expect(details, 0);
        expect(await store.db.query('source_journal'), isEmpty);
        DbOptimizeState.update(state: 'idle', stage: '');
        await DbOptimize.runDeferredStarters();
        expect(details, 3);
        expect(
          await (await LocalDbService.db).query('report_detail_raw'),
          hasLength(3),
        );
        final rows = await store.db.query('source_journal');
        expect(rows, hasLength(3));
        expect(
          rows.every(
            (r) =>
                r['personal_save_state'] == 'saved' &&
                r['consent_grant_id'] == row['grant_id'],
          ),
          isTrue,
        );
        expect(await store.db.query('outbox'), isEmpty);
        if (automatic) {
          expect(
            StandalonePendingQueueStore.read(
              await SharedPreferences.getInstance(),
            ),
            isEmpty,
          );
        } else {
          expect(await DbOptimize.peekManualSync(), isNull);
        }
      },
    );
  }
}
