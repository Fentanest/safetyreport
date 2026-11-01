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
    /// Explicit run id (e.g. the v3 lane keyed run id). Defaults to a fresh
    /// uuid, preserving the old behavior for callers that pass nothing.
    String? runId,
  }) async {
    if (!enabled) return WorkLogRun._(null);
    try {
      final identity = await SecureStorageMigration.isDone()
          ? await CommunityAuthService.instance.workLogIdentity()
          : null;
      final id = runId ?? newUuidV4();
      await channel.invokeMethod<Object?>('workLogBegin', {
        'owner_user_id': identity?.owner,
        'login_epoch': identity?.loginEpoch ?? 'unbound',
        'run_id': id,
        'category': category.name,
        'stage': stage.code,
      });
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
  }) async {
    final run = await begin(category, stage, runId: runId);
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
  WorkLogRun._(this.id);
  final String? id;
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
