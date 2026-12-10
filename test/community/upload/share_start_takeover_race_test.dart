// 공유 옮기기 직후의 시작 경합: 회수(recovery)와 공유 시작이 같은 작업 행을
// 두고 만나도, 이미 있는 작업에 합류하는 시작은 두 번째 개인 입장을 요구하지 않는다.
// 같은 엔진의 다른 동기화가 끝나면 확인 기록으로 작업을 스스로 다시 시작한다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/auth/sharing_job_writes.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_recovery.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

const _owner = '33333333-3333-4333-8333-333333333333';
const _dataset = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _connection = '55555555-5555-4555-8555-555555555555';
const _grant = '66666666-6666-4666-8666-666666666666';
const _incarnation = '77777777-7777-4777-8777-777777777777';
const _login = 'fixture-login';

Future<void> _waitUntil(
  FutureOr<bool> Function() ready, {
  required String reason,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final watch = Stopwatch()..start();
  while (true) {
    if (await ready()) return;
    if (watch.elapsed > timeout) fail('timed out waiting for $reason');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _RecoveryGate implements CommunityGate {
  _RecoveryGate(this.scope, {this.onRecover});

  final ShareUploadScope scope;
  final Future<void> Function()? onRecover;
  int recoverCalls = 0;

  @override
  bool get isWriter => true;

  @override
  bool get writerSuperseded => false;

  @override
  String? get writerConnectionBlockCode => null;

  @override
  bool get writerConnectionDelayed => false;

  @override
  Future<GateState> requireFresh({
    Duration maxAge = const Duration(seconds: 60),
  }) async =>
      const GateState(state: 'ok', canEnter: true);

  @override
  Future<ShareUploadScope?> recoverFirstShare(
    CommunityStore store,
    FirstShareConfirmation pending,
  ) async {
    recoverCalls++;
    await onRecover?.call();
    final current = await FirstShareConfirmation.read(store);
    if (current == null || current.id != pending.id) return null;
    return scope;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected_gate_call:${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late CommunityStore store;
  late ShareUploadScope scope;
  late ShareFullSyncJobs jobs;
  late SharingStatusService sharing;
  late _RecoveryGate gate;
  late List<Object> reportedFailures;

  PersistentShareUploadService buildUploads({
    required Future<ShareCollectionOutcome> Function(
      ShareCollectionAttempt attempt,
      Future<bool> Function() shouldContinue,
    )
    collect,
  }) => PersistentShareUploadService(
    jobs: jobs,
    sharing: sharing,
    currentScope: () async => scope,
    collect: collect,
    progress: (scope, job) =>
        readShareJobProgress(db: store.db, scope: scope, job: job),
    scheduleExistingWake: (_, _) async {},
    reportFailure: (error, _) => reportedFailures.add(error),
  );

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    SyncEngine.setRunningForTest(false);
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    CommunityWiring.resetForTest();
    dir = await Directory.systemTemp.createTemp('share-start-race-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'race-local');
    await store.setMeta('db_incarnation', _incarnation);
    await store.setContext({
      'dataset_key': _dataset,
      'contributor_fingerprint': normalContributor(_owner),
      'connection_id': _connection,
      'consent_grant_id': _grant,
      'writer_epoch': 7,
      'policy_version': 'test',
    });
    scope = ShareUploadScope(
      projectNamespace: 'race-namespace',
      ownerId: _owner,
      datasetKey: _dataset,
      localDatasetId: 'race-local',
      consentGrantId: _grant,
    );
    jobs = ShareFullSyncJobs(
      db: store.db,
      write: SharingJobWrites(store).job,
      verifyRecoveredStart: (scope, tx) =>
          FirstShareConfirmation.mayCreateJob(store, tx, scope),
    );
    sharing = SharingStatusService(
      serverCheck: () async => SharingServerDecision.allowed,
    );
    reportedFailures = [];
    gate = _RecoveryGate(scope);
  });

  tearDown(() async {
    SyncEngine.setRunningForTest(false);
    RawBackfillRuntime.stop();
    CommunityUploadController.instance.stop();
    CommunityWiring.resetForTest();
    AuthControlSharing.unbind();
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    try {
      await store.db.delete('leases', where: 'name=?', whereArgs: ['personal_sync']);
    } catch (_) {}
    try {
      await CommunityStore.closeForTest(store.path);
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<FirstShareConfirmation> rememberStart() => FirstShareConfirmation.remember(
    store,
    scope,
    login: _login,
    current: () => true,
    writer: (connection: _connection, epoch: 7),
  );

  test(
    'scenario 1: starter joins the D206 job recovery already opened while collect holds personal_sync',
    () async {
      await rememberStart();
      final collectEntered = Completer<void>();
      final collectRelease = Completer<void>();
      var collectCalls = 0;
      final uploads = buildUploads(
        collect: (_, _) async {
          collectCalls++;
          final outcome = await SyncOperationAdmission.runPersonal<ShareCollectionOutcome?>(
            () async {
              if (!collectEntered.isCompleted) collectEntered.complete();
              await collectRelease.future;
              return const ShareCollectionOutcome(complete: true);
            },
            null,
            openStore: () async => store,
          );
          if (outcome == null) {
            return const ShareCollectionOutcome(
              complete: false,
              waitReason: ShareUploadWaitReason.otherSyncRunning,
            );
          }
          return outcome;
        },
      );
      addTearDown(() async {
        if (!collectRelease.isCompleted) collectRelease.complete();
        await uploads.idle();
      });

      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );

      // Recovery opens the D206 job first; its real _run enters collect and holds personal_sync.
      await SharingRecovery.recoverFirstJob(
        gate: gate,
        store: store,
        uploads: uploads,
        current: () => true,
      );
      await collectEntered.future.timeout(const Duration(seconds: 5));
      expect(SyncOperationAdmission.hasOwner, isTrue);
      expect(await FirstShareConfirmation.read(store), isNull);

      // SharingSetupScreen's starter runs while collect owns personal_sync.
      final started = await SharingStarter.starter!(
        scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      expect(started, isNotNull);
      expect(started!.scope, scope);
      expect(SyncOperationAdmission.hasOwner, isTrue);
      expect(collectCalls, 1);

      collectRelease.complete();
      await uploads.idle();
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(reportedFailures, isEmpty);
      final job = await jobs.read(scope);
      expect(job, isNotNull);
      expect(job!['created_reason'], 'recoverConfirmedStart');
      expect(job['collection_complete'], isTrue);
    },
  );

  test(
    'scenario 2 (reverse race): recovery joins the job starter opened while _run collect holds personal_sync',
    () async {
      await rememberStart();
      final collectEntered = Completer<void>();
      final collectRelease = Completer<void>();
      var collectCalls = 0;
      final uploads = buildUploads(
        collect: (_, _) async {
          collectCalls++;
          final outcome = await SyncOperationAdmission.runPersonal<ShareCollectionOutcome?>(
            () async {
              if (!collectEntered.isCompleted) collectEntered.complete();
              await collectRelease.future;
              return const ShareCollectionOutcome(complete: true);
            },
            null,
            openStore: () async => store,
          );
          if (outcome == null) {
            return const ShareCollectionOutcome(
              complete: false,
              waitReason: ShareUploadWaitReason.otherSyncRunning,
            );
          }
          return outcome;
        },
      );
      addTearDown(() async {
        if (!collectRelease.isCompleted) collectRelease.complete();
        await uploads.idle();
      });

      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );

      // Starter creates the job first; its real _run enters collect and holds personal_sync.
      final started = await SharingStarter.starter!(
        scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      expect(started, isNotNull);
      await collectEntered.future.timeout(const Duration(seconds: 5));
      expect(SyncOperationAdmission.hasOwner, isTrue);
      expect(await FirstShareConfirmation.read(store), isNotNull);

      // recoverFirstJob enters while _run's collect owns personal_sync.
      await SharingRecovery.recoverFirstJob(
        gate: gate,
        store: store,
        uploads: uploads,
        current: () => true,
      );
      expect(await FirstShareConfirmation.read(store), isNull);
      expect(SyncOperationAdmission.hasOwner, isTrue);
      expect(collectCalls, 1);

      collectRelease.complete();
      await uploads.idle();
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(reportedFailures, isEmpty);
      final job = await jobs.read(scope);
      expect(job, isNotNull);
      expect(job!['created_reason'], 'consentGranted');
      expect(job['collection_complete'], isTrue);
    },
  );

  test(
    'scenario 4: leaving the screen still recovers the persisted start via wiring after same-engine sync ends',
    () async {
      await rememberStart();
      final collectEntered = Completer<void>();
      final collectRelease = Completer<void>();
      final uploads = buildUploads(
        collect: (_, _) async {
          final outcome = await SyncOperationAdmission.runPersonal<ShareCollectionOutcome?>(
            () async {
              if (!collectEntered.isCompleted) collectEntered.complete();
              await collectRelease.future;
              return const ShareCollectionOutcome(complete: true);
            },
            null,
            openStore: () async => store,
          );
          return outcome ??
              const ShareCollectionOutcome(
                complete: false,
                waitReason: ShareUploadWaitReason.otherSyncRunning,
              );
        },
      );
      addTearDown(() async {
        if (!collectRelease.isCompleted) collectRelease.complete();
        await uploads.idle();
      });

      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );
      final starter = SharingStarter.starter!;

      // Unrelated same-engine sync mimics SyncEngine.start: _running flips false
      // before runPersonal releases the personal_sync owner.
      final syncEntered = Completer<void>();
      final syncRelease = Completer<void>();
      late Future<void> holding;
      holding = SyncOperationAdmission.runPersonal<void>(() async {
        SyncEngine.setRunningForTest(true);
        syncEntered.complete();
        await syncRelease.future;
        SyncEngine.setRunningForTest(false);
      }, null, openStore: () async => store);
      addTearDown(() async {
        if (!syncRelease.isCompleted) syncRelease.complete();
        await holding;
      });
      await syncEntered.future;

      await expectLater(
        starter(scope, reason: ShareUploadStartReason.consentGranted),
        throwsA(
          isA<AuthFenceWait>().having(
            (error) => error.code,
            'code',
            'sharing_job_admission_busy',
          ),
        ),
      );
      expect(await jobs.read(scope), isNull);
      expect(await FirstShareConfirmation.read(store), isNotNull);

      // The screen is gone; only the one-shot wiring listener remains.
      syncRelease.complete();
      await holding;

      await collectEntered.future.timeout(const Duration(seconds: 5));
      collectRelease.complete();
      await uploads.idle();

      expect(await FirstShareConfirmation.read(store), isNull);
      final job = await jobs.read(scope);
      expect(job, isNotNull);
      expect(job!['created_reason'], 'recoverConfirmedStart');
      expect(job['collection_complete'], isTrue);
      expect(reportedFailures, isEmpty);
    },
  );

  test(
    'scenario 4b: wiring recovery re-arms if a second same-engine sync grabs personal_sync mid-recovery',
    () async {
      await rememberStart();
      final secondSyncRelease = Completer<void>();
      final recoveryHitBusy = Completer<void>();
      Future<void>? secondHolding;
      var injectedSecondSync = false;
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        if (!injectedSecondSync || recoveryHitBusy.isCompleted) return;
        final payload = jsonDecode(
          line.substring(RuntimeDiagnostics.tag.length + 1),
        ) as Map<String, dynamic>;
        if (payload['event'] == 'admissionTicket' &&
            payload['stage'] == 'refused' &&
            payload['reason'] == 'busyActiveOwner') {
          recoveryHitBusy.complete();
        }
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      final racingGate = _RecoveryGate(
        scope,
        onRecover: () async {
          if (injectedSecondSync) return;
          injectedSecondSync = true;
          final entered = Completer<void>();
          secondHolding = SyncOperationAdmission.runPersonal<void>(() async {
            entered.complete();
            await secondSyncRelease.future;
          }, null, openStore: () async => store);
          await entered.future;
        },
      );

      final uploads = buildUploads(
        collect: (_, _) async => const ShareCollectionOutcome(complete: true),
      );
      addTearDown(() async {
        if (!secondSyncRelease.isCompleted) secondSyncRelease.complete();
        await secondHolding;
        await uploads.idle();
      });

      CommunityWiring.wire(
        communityGate: racingGate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );

      final firstRelease = Completer<void>();
      final firstEntered = Completer<void>();
      final firstHolding = SyncOperationAdmission.runPersonal<void>(() async {
        firstEntered.complete();
        await firstRelease.future;
      }, null, openStore: () async => store);
      addTearDown(() async {
        if (!firstRelease.isCompleted) firstRelease.complete();
        await firstHolding;
      });
      await firstEntered.future;

      await expectLater(
        SharingStarter.starter!(
          scope,
          reason: ShareUploadStartReason.consentGranted,
        ),
        throwsA(
          isA<AuthFenceWait>().having(
            (error) => error.code,
            'code',
            'sharing_job_admission_busy',
          ),
        ),
      );

      // First sync ends; during recoverFirstJob, a second sync grabs personal_sync
      // and causes the first recovery attempt to hit sharing_job_admission_busy.
      firstRelease.complete();
      await firstHolding;
      await recoveryHitBusy.future.timeout(const Duration(seconds: 5));
      // Allow _runJobRecoveryWhenIdle's catch/finally to finish re-arming.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(await jobs.read(scope), isNull);
      expect(await FirstShareConfirmation.read(store), isNotNull);
      expect(racingGate.recoverCalls, 1);

      // Second sync ends; re-armed wiring listener recovers and creates the job.
      secondSyncRelease.complete();
      await secondHolding;
      await _waitUntil(
        () async =>
            await FirstShareConfirmation.read(store) == null &&
            await jobs.read(scope) != null,
        reason: 're-armed wiring recovery started the job after second sync ended',
      );
      await uploads.idle();
      final job = await jobs.read(scope);
      expect(job!['created_reason'], 'recoverConfirmedStart');
      expect(job['collection_complete'], isTrue);
      expect(racingGate.recoverCalls, 2);
      expect(reportedFailures, isEmpty);
    },
  );

  test(
    'rewiring clears prior job recovery listener so stale assembly never runs recovery',
    () async {
      await rememberStart();
      final uploads = buildUploads(
        collect: (_, _) async => const ShareCollectionOutcome(complete: true),
      );
      final staleGate = _RecoveryGate(scope);
      CommunityWiring.wire(
        communityGate: staleGate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );

      final release = Completer<void>();
      final entered = Completer<void>();
      final holding = SyncOperationAdmission.runPersonal<void>(() async {
        entered.complete();
        await release.future;
      }, null, openStore: () async => store);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await holding;
      });
      await entered.future;

      await expectLater(
        SharingStarter.starter!(
          scope,
          reason: ShareUploadStartReason.consentGranted,
        ),
        throwsA(isA<AuthFenceWait>()),
      );

      // A new assembly replaces the old one before the sync finishes.
      final freshGate = _RecoveryGate(scope);
      CommunityWiring.wire(
        communityGate: freshGate,
        store: store,
        assembledSharingStatus: SharingStatusService(
          serverCheck: () async => SharingServerDecision.allowed,
        ),
        shareUploadService: uploads,
      );

      release.complete();
      await holding;
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(staleGate.recoverCalls, 0);
      expect(freshGate.recoverCalls, 0);
      expect(await jobs.read(scope), isNull);
    },
  );

  test(
    'scenario 5: other-engine lease keeps durable confirmation; relaunch registerBackgroundJobs starts D206',
    () async {
      await rememberStart();
      final uploads = buildUploads(
        collect: (_, _) async => const ShareCollectionOutcome(complete: true),
      );
      addTearDown(() => uploads.idle());

      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: uploads,
      );

      // Simulate another isolate/engine holding the SQLite personal_sync lease
      // (SyncOperationAdmission.hasOwner is false in this isolate).
      final acquired = await store.acquireLease(
        'personal_sync',
        'other-engine-owner',
        const Duration(minutes: 5),
      );
      expect(acquired, isTrue);
      expect(SyncOperationAdmission.hasOwner, isFalse);

      await expectLater(
        SharingStarter.starter!(
          scope,
          reason: ShareUploadStartReason.consentGranted,
        ),
        throwsA(
          isA<AuthFenceWait>().having(
            (error) => error.code,
            'code',
            'sharing_job_admission_busy',
          ),
        ),
      );
      expect(await jobs.read(scope), isNull);
      expect(await FirstShareConfirmation.read(store), isNotNull);

      // Simulate app restart after the other engine released its lease.
      CommunityWiring.resetForTest();
      await store.releaseLease('personal_sync', 'other-engine-owner');

      final relaunchedGate = _RecoveryGate(scope);
      final relaunchedSharing = SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
      );
      final relaunchedUploads = PersistentShareUploadService(
        jobs: jobs,
        sharing: relaunchedSharing,
        currentScope: () async => scope,
        collect: (_, _) async => const ShareCollectionOutcome(complete: true),
        progress: (scope, job) =>
            readShareJobProgress(db: store.db, scope: scope, job: job),
        scheduleExistingWake: (_, _) async {},
        reportFailure: (error, _) => reportedFailures.add(error),
      );
      addTearDown(() => relaunchedUploads.idle());

      CommunityWiring.wire(
        communityGate: relaunchedGate,
        store: store,
        assembledSharingStatus: relaunchedSharing,
        shareUploadService: relaunchedUploads,
      );

      // App restart path: registerBackgroundJobs -> _recoverPendingSharing -> recoverFirstJob.
      await CommunityUploadHooks.registerBackgroundJobs!();
      await relaunchedUploads.idle();

      final job = await jobs.read(scope);
      expect(job, isNotNull);
      expect(job!['created_reason'], 'recoverConfirmedStart');
      expect(job['collection_complete'], isTrue);
      expect(await FirstShareConfirmation.read(store), isNull);
      expect(relaunchedGate.recoverCalls, 1);
      expect(reportedFailures, isEmpty);
    },
  );
}
