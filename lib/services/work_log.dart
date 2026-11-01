import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../community/community_store.dart' show newUuidV4;
import 'community_auth_service.dart';
import 'native_work_scheduler.dart';
import 'secure_storage_migration.dart';

const diagnosticsTaskName = 'community-diagnostics-v1';

enum WorkCategory {
  sync,
  rating,
  upload,
  campaign,
  challenge,
  attestation,
  schedule,
  bootstrap,
}

enum WorkStage {
  bootstrap('bootstrap'),
  schedule('schedule'),
  prepareRaw('prepare_raw'),
  upload('upload'),
  receipt('receipt'),
  attestation('attestation'),
  manifest('manifest'),
  reconcile('reconcile'),
  challenge('challenge');

  const WorkStage(this.code);
  final String code;
}

enum WorkResult {
  completed('completed'),
  interrupted('interrupted'),
  deferred('deferred'),
  notEligible('not_eligible'),
  failed('request_failed'),
  bootstrapFailed('bootstrap_failed');

  const WorkResult(this.code);
  final String code;
}

class WorkCounts {
  const WorkCounts({
    this.attempted = 0,
    this.succeeded = 0,
    this.failed = 0,
    this.waiting = 0,
  });
  final int attempted, succeeded, failed, waiting;
  Map<String, int> toJson() => {
    'attempted': attempted,
    'succeeded': succeeded,
    'failed': failed,
    'waiting': waiting,
  };
}

class WorkLog {
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  @visibleForTesting
  static bool? enabledForTest;
  static bool get enabled => enabledForTest ?? Platform.isAndroid;
  static Future<WorkLogRun> begin(
    WorkCategory category,
    WorkStage stage, {
    /// Explicit run id (D26: the v3 lane keyed run id, so the work_log row
    /// joins the envelope on run_id). Falls back to a fresh uuid when null.
    /// A keyed begin rejected by native (duplicate active key) is retried
    /// once with a fresh uuid and reported via [WorkLogRun.fellBack].
    String? runId,
  }) async {
    if (!enabled) return WorkLogRun._(null);
    try {
      final identity = await SecureStorageMigration.isDone()
          ? await CommunityAuthService.instance.workLogIdentity()
          : null;
      Future<void> invoke(String id) => channel.invokeMethod<Object?>(
            'workLogBegin',
            {
              'owner_user_id': identity?.owner,
              'login_epoch': identity?.loginEpoch ?? 'unbound',
              'run_id': id,
              'category': category.name,
              'stage': stage.code,
            },
          );
      if (runId != null) {
        try {
          await invoke(runId);
          return WorkLogRun._(runId);
        } catch (_) {
          // D26: native refused the keyed id (active key collision).
          // Retry once with an execution-unique id instead of losing the row.
          try {
            final fallback = newUuidV4();
            await invoke(fallback);
            return WorkLogRun._(fallback, fellBack: true);
          } catch (_) {
            await recordFailure();
            return WorkLogRun._(null);
          }
        }
      }
      final id = newUuidV4();
      await invoke(id);
      return WorkLogRun._(id);
    } catch (_) {
      await recordFailure();
      return WorkLogRun._(null);
    }
  }

  static Future<void> recordFailure() async {
    try {
      await (await SharedPreferences.getInstance()).setString(
        'work_log_writer_failure',
        jsonEncode({
          'code': 'work_log_unavailable',
          'at': DateTime.now().toUtc().toIso8601String(),
        }),
      );
    } catch (_) {}
  }

  static bool _watchingAuth = false;
  static Future<void> initialize() async {
    if (!enabled) return;
    if (!_watchingAuth) {
      _watchingAuth = true;
      CommunityAuthService.instance.state.addListener(wake);
    }
    try {
      await const NativeWorkScheduler().registerPeriodicTask(
        'community-diagnostics-periodic-v1',
        diagnosticsTaskName,
        frequency: const Duration(minutes: 15),
      );
    } catch (_) {}
    await wake();
  }

  static Future<void> wake() async {
    if (!enabled) return;
    try {
      await const NativeWorkScheduler().registerOneOffTask(
        diagnosticsTaskName,
        diagnosticsTaskName,
        initialDelay: const Duration(seconds: 15),
      );
    } catch (_) {}
  }

  static Future<T> track<T>(
    WorkCategory category,
    WorkStage stage,
    Future<T> Function() action, {
    WorkResult Function(T)? result,
    WorkCounts Function(T)? counts,
    String? runId,
    void Function(WorkLogRun)? onBegin,
  }) async {
    final run = await begin(category, stage, runId: runId);
    onBegin?.call(run);
    var outcome = WorkResult.failed;
    var tally = const WorkCounts(failed: 1);
    try {
      final value = await action();
      outcome = result?.call(value) ?? WorkResult.completed;
      tally =
          counts?.call(value) ?? const WorkCounts(attempted: 1, succeeded: 1);
      return value;
    } finally {
      await run.finish(outcome, tally);
    }
  }
}

class WorkLogRun {
  WorkLogRun._(this.id, {this.fellBack = false});
  final String? id;

  /// True when the requested keyed run id was refused and a fresh id was
  /// used instead (D26 fallback). Callers record this in their result code.
  final bool fellBack;
  bool _closed = false;
  Future<void> finish(
    WorkResult result, [
    WorkCounts counts = const WorkCounts(),
  ]) async {
    if (_closed) return;
    _closed = true;
    if (id != null) {
      try {
        await WorkLog.channel.invokeMethod<Object?>('workLogFinish', {
          'run_id': id,
          'result_code': result.code,
          'counts': counts.toJson(),
        });
      } catch (_) {
        await WorkLog.recordFailure();
      }
      await WorkLog.wake();
    }
  }
}
