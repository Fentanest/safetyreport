import 'dart:async';
import '../sharing/sharing_status.dart';
import '../v3/client.dart';
import 'share_full_sync_job.dart';
import 'share_upload_service.dart';

class ShareCollectionOutcome {
  const ShareCollectionOutcome({
    required this.complete,
    this.waitReason,
    this.retryAfter = ShareFullSyncJobs.retryDelay,
  });
  final bool complete;
  final ShareUploadWaitReason? waitReason;
  final Duration retryAfter;
}

/// Actual collection is supplied by the one SyncEngine factory, not another
/// crawler. It must check shouldContinue at each owned fetch/save boundary and
/// pass the real attempt to checkpoint writes in its original common tx.
typedef ShareFullCollector =
    Future<ShareCollectionOutcome> Function(
      ShareCollectionAttempt attempt,
      Future<bool> Function() shouldContinue,
    );
typedef ShareProgressReader =
    Future<ShareUploadProgress> Function(
      ShareUploadScope scope,
      Map<String, Object?> job,
    );

/// One instance per collecting isolate. Wiring supplies the assembled sharing
/// service and the existing uploader/controller's due/wake path. There is no
/// static service holder, fallback service, independent timer or scheduler.
class PersistentShareUploadService implements ShareUploadService {
  PersistentShareUploadService({
    required this.jobs,
    required this.sharing,
    required this.currentScope,
    required this.collect,
    required this.progress,
    required this.scheduleExistingWake,
    required this.reportFailure,
  });
  final ShareFullSyncJobs jobs;
  final SharingStatusService sharing;

  /// Local-only typed origin/scope; never token refresh or HTTP.
  final Future<ShareUploadScope?> Function() currentScope;
  final ShareFullCollector collect;
  final ShareProgressReader progress;
  final Future<void> Function(ShareUploadScope scope, DateTime? due)
  scheduleExistingWake;
  final void Function(Object error, StackTrace stack) reportFailure;
  final Map<String, Future<void>> _running = {};
  final Set<String> _paused = {};

  Future<bool> _allowed(ShareUploadScope scope) async =>
      await sharing.isSharingActive() && await currentScope() == scope;

  @override
  Future<ShareUploadProgress?> readProgress(ShareUploadScope scope) async {
    final job = await jobs.read(scope);
    return job == null ? null : progress(scope, job);
  }

  @override
  Future<ShareUploadProgress?> startOrResume(
    ShareUploadScope scope, {
    required ShareUploadStartReason reason,
  }) async {
    if (!await _allowed(scope)) {
      throw const V3Failure('sharing_not_allowed', retryable: false);
    }
    final job = await jobs.request(scope, reason);
    if (job == null) return null;
    if (reason == ShareUploadStartReason.resume) {
      _paused.remove(shareFullSyncKey(scope));
    }
    final snapshot = await progress(scope, job);
    if (job['paused'] != true && job['collection_complete'] != true) {
      wake(scope);
    }
    return snapshot;
  }

  @override
  Future<ShareUploadProgress?> pause(ShareUploadScope scope) async {
    // Memory signal belongs only to this job; no SyncEngine.stop/cancelAll.
    _paused.add(shareFullSyncKey(scope));
    await jobs.pause(scope);
    await scheduleExistingWake(scope, null);
    return readProgress(scope);
  }

  /// Called by existing admission-release/foreground/controller/periodic wake.
  /// Due is persisted before scheduling, so losing this callback loses no job.
  void wake(ShareUploadScope scope) {
    final key = shareFullSyncKey(scope);
    if (_running.containsKey(key)) return;
    late final Future<void> future;
    future = Future<void>(() => _run(scope))
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            reportFailure(error, stack);
          },
        )
        .whenComplete(() {
          _running.remove(key);
        });
    _running[key] = future;
  }

  Future<DateTime?> nextDueCurrent() async {
    final scope = await currentScope();
    return scope == null ? null : jobs.nextDue(scope);
  }

  Future<void> recoverDueCurrent() async {
    final scope = await currentScope();
    if (scope == null || _running.containsKey(shareFullSyncKey(scope))) return;
    final due = await jobs.nextDue(scope);
    if (due != null && !due.isAfter(jobs.now())) wake(scope);
  }

  bool pausedLocally(ShareUploadScope scope) =>
      _paused.contains(shareFullSyncKey(scope));

  Future<void> idle() async {
    await Future.wait(_running.values.toList());
  }

  Future<void> _run(ShareUploadScope scope) async {
    if (!await _allowed(scope)) return;
    final attempt = await jobs.claim(scope);
    if (attempt == null) {
      await scheduleExistingWake(scope, await jobs.nextDue(scope));
      return;
    }
    // This is invoked inside the private collector. D212 forbids awaiting a
    // fresh server check there. currentScope is the local origin/denial read;
    // the collector renews the job lease in its existing short local SQL step.
    Future<bool> shouldContinue() async =>
        !_paused.contains(attempt.key) &&
        await currentScope() == scope &&
        await jobs.isCurrent(attempt);
    try {
      final outcome = await collect(attempt, shouldContinue);
      // The collector's result cannot upgrade a paused/replaced attempt.
      if (!await shouldContinue() || !await _allowed(scope)) return;
      await jobs.finish(
        attempt,
        collectionComplete: outcome.complete,
        waitReason: outcome.waitReason?.name,
        retryAfter: outcome.retryAfter,
      );
    } on ShareJobStale {
      // A newer owner/pause is the actual persistent outcome, not completion.
    } catch (error, stack) {
      // Preserve the failed run/due. Storage errors remain observable to wiring;
      // they are not an empty/complete progress snapshot.
      try {
        await jobs.finish(
          attempt,
          collectionComplete: false,
          waitReason: ShareUploadWaitReason.storageUnavailable.name,
          retryAfter: const Duration(minutes: 1),
        );
      } on ShareJobStale {
        // Another attempt owns it now. Never overwrite that attempt.
      }
      reportFailure(error, stack);
    } finally {
      if (await _allowed(scope)) {
        await scheduleExistingWake(scope, await jobs.nextDue(scope));
      }
    }
  }
}
