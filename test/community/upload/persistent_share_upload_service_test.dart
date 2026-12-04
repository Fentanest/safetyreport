import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/capture/community_capture.dart' show CaptureStoreUnavailable;
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/client.dart';
import '../v3/normal_source_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late PersistentShareUploadService service;
  late ShareFullCollector collect;
  int writes = 0, checks = 0, collections = 0;
  final due = <DateTime?>[], failures = <Object>[];
  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    writes = checks = collections = 0;
    due.clear();
    failures.clear();
    jobs = ShareFullSyncJobs(
      db: f.store.db,
      write: <T>(action) {
        writes++;
        return f.store.transaction(action);
      },
    );
    collect = (_, _) async => const ShareCollectionOutcome(
      complete: false,
      waitReason: ShareUploadWaitReason.otherSyncRunning,
    );
    service = PersistentShareUploadService(
      jobs: jobs,
      sharing: SharingStatusService(
        serverCheck: () async {
          checks++;
          return SharingServerDecision.allowed;
        },
      ),
      currentScope: () async => f.scope,
      collect: (attempt, shouldContinue) {
        collections++;
        return collect(attempt, shouldContinue);
      },
      progress: (scope, job) =>
          readShareJobProgress(db: f.store.db, scope: scope, job: job),
      scheduleExistingWake: (scope, at) async {
        due.add(at);
      },
      reportFailure: (error, stack) {
        failures.add(error);
      },
    );
  });
  tearDown(() => f.close());
  test(
    'unselected start produces no SQL job, HTTP check, collector or schedule',
    () async {
      SharedPreferences.setMockInitialValues({});
      await expectLater(
        service.startOrResume(
          f.scope,
          reason: ShareUploadStartReason.consentGranted,
        ),
        throwsA(isA<V3Failure>()),
      );
      expect([writes, checks, collections, due.length], [0, 0, 0, 0]);
      expect(await jobs.read(f.scope), isNull);
    },
  );
  test('selected but unassembled sharing service never succeeds', () async {
    final missing = PersistentShareUploadService(
      jobs: jobs,
      sharing: SharingStatusService(),
      currentScope: () async => f.scope,
      collect: (a, c) async {
        collections++;
        return const ShareCollectionOutcome(complete: true);
      },
      progress: (scope, job) =>
          readShareJobProgress(db: f.store.db, scope: scope, job: job),
      scheduleExistingWake: (scope, at) async {
        due.add(at);
      },
      reportFailure: (e, s) {
        failures.add(e);
      },
    );
    await expectLater(
      missing.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.consentGranted,
      ),
      throwsA(isA<V3Failure>()),
    );
    expect([writes, collections, due.length], [0, 0, 0]);
  });
  test(
    'persist-first return does not wait for collector and overlapping wake joins one attempt',
    () async {
      final began = Completer<void>(), release = Completer<void>();
      collect = (attempt, shouldContinue) async {
        began.complete();
        await release.future;
        return const ShareCollectionOutcome(complete: true);
      };
      final accepted = (await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.existingConsentAfterUpdate,
      ))!;
      expect(accepted.collectionComplete, isFalse);
      await began.future;
      service.wake(f.scope);
      service.wake(f.scope);
      expect(collections, 1);
      release.complete();
      await service.idle();
      final p = (await service.readProgress(f.scope))!;
      expect(p.collectionComplete, isTrue);
      expect(p.isComplete, isTrue);
      final initial = collections;
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.existingConsentAfterUpdate,
      );
      await service.idle();
      expect(collections, initial);
    },
  );
  test(
    'busy run persists its next wake and readProgress has no sharing/server side effects',
    () async {
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      await service.idle();
      final saved = (await jobs.read(f.scope))!;
      expect(saved['wait_reason'], 'otherSyncRunning');
      expect(saved['phase'], 'waiting');
      expect(due.last, await jobs.nextDue(f.scope));
      final before = [writes, checks, collections, due.length];
      await service.readProgress(f.scope);
      expect([writes, checks, collections, due.length], before);
      expect(failures, isEmpty);
    },
  );
  test(
    'pause uses only this attempt signal; late completion cannot unpause or overwrite',
    () async {
      final began = Completer<void>(), release = Completer<void>();
      late Future<bool> Function() continueRun;
      collect = (attempt, shouldContinue) async {
        continueRun = shouldContinue;
        began.complete();
        await release.future;
        expect(await shouldContinue(), isFalse);
        return const ShareCollectionOutcome(complete: true);
      };
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      await began.future;
      await f.store.acquireLease(
        'personal_sync',
        'unrelated',
        const Duration(minutes: 1),
      );
      final owner = await f.store.leaseRow('personal_sync');
      await service.pause(f.scope);
      expect(await continueRun(), isFalse);
      release.complete();
      await service.idle();
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.recoverPending,
      );
      expect(
        (await service.readProgress(f.scope))!.phase,
        ShareUploadPhase.paused,
      );
      expect(await f.store.leaseRow('personal_sync'), owner);
      expect(collections, 1);
      expect(failures, isEmpty);
    },
  );
  test(
    'collector storage failure remains waiting and observable, never complete or empty success',
    () async {
      collect = (a, c) async => throw CaptureStoreUnavailable('synthetic_storage_fault');
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      await service.idle();
      final p = (await service.readProgress(f.scope))!;
      expect(p.isComplete, isFalse);
      expect(p.phase, ShareUploadPhase.waiting);
      expect(p.waitReason, ShareUploadWaitReason.storageUnavailable);
      expect(failures, hasLength(1));
      expect(due.last, isNotNull);
    },
  );
  test(
    'collector continuation never waits for a fresh sharing server check',
    () async {
      collect = (a, continueLocally) async {
        final before = checks;
        expect(await continueLocally(), isTrue);
        expect(
          checks,
          before,
          reason: 'D212: fresh server belongs only outside the personal run',
        );
        return const ShareCollectionOutcome(
          complete: false,
          waitReason: ShareUploadWaitReason.otherSyncRunning,
        );
      };
      await service.startOrResume(
        f.scope,
        reason: ShareUploadStartReason.consentGranted,
      );
      await service.idle();
      expect(collections, 1);
      expect(failures, isEmpty);
    },
  );
}
