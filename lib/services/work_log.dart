import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'community_auth_service.dart';
import 'native_work_scheduler.dart';
import 'secure_storage_migration.dart';

const diagnosticsTaskName = 'community-diagnostics-v1';
const diagnosticsInterval = Duration(minutes: 15);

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
  checkpoint('checkpoint'),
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

/// Pinned upload correlation. It is never the native execution/finish handle.
class WorkLogCorrelation {
  const WorkLogCorrelation({
    required this.runId,
    required this.owner,
    required this.loginEpoch,
  });
  final String runId, owner, loginEpoch;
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
    WorkLogCorrelation? correlation,
  }) async {
    if (!enabled) return WorkLogRun._();
    try {
      final identity = await SecureStorageMigration.isDone()
          ? await CommunityAuthService.instance.workLogIdentity()
          : null;
      if (correlation != null &&
          (identity?.owner != correlation.owner ||
              identity?.loginEpoch != correlation.loginEpoch ||
              !_uuid.hasMatch(correlation.runId))) {
        throw const FormatException('work_log_scope_mismatch');
      }
      final accepted = await channel
          .invokeMapMethod<String, Object?>('workLogBegin', {
            'local_api_version': 2,
            'owner_user_id': identity?.owner,
            'login_epoch': identity?.loginEpoch ?? 'unbound',
            'correlation_run_id': correlation?.runId,
            'category': category.name,
            'stage': stage.code,
          });
      final execution = accepted?['execution_id'];
      final wire = accepted?['wire_run_id'];
      final corr = accepted?['correlation_run_id'];
      final stream = accepted?['stream_epoch'];
      final seq = accepted?['start_seq'];
      if (execution is! String ||
          !_execution.hasMatch(execution) ||
          int.parse(execution.split(':').last) > 9007199254740991 ||
          wire is! String ||
          !_uuid.hasMatch(wire) ||
          corr != correlation?.runId ||
          (corr != null && corr != wire) ||
          stream is! String ||
          !_uuid.hasMatch(stream) ||
          seq is! int ||
          seq < 1 ||
          seq > 9007199254740991) {
        throw const FormatException('work_log_api_mismatch');
      }
      return WorkLogRun._(
        executionId: execution,
        wireRunId: wire,
        correlationRunId: corr as String?,
      );
    } catch (_) {
      await recordFailure();
      return WorkLogRun._();
    }
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );
  static final _execution = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[1-9][0-9]{0,15}$',
  );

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

  static const _deliveryZone = #diagnosticsDelivery;
  static Future<T> duringDelivery<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_deliveryZone: true});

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
        frequency: diagnosticsInterval,
      );
    } catch (_) {}
    await wake();
  }

  static Future<void> wake() async {
    if (!enabled || Zone.current[_deliveryZone] == true) return;
    try {
      await const NativeWorkScheduler().registerOneOffTask(
        diagnosticsTaskName,
        diagnosticsTaskName,
        initialDelay: diagnosticsInterval,
      );
    } catch (_) {}
  }

  static Future<T> track<T>(
    WorkCategory category,
    WorkStage stage,
    Future<T> Function() action, {
    WorkLogCorrelation? correlation,
    WorkResult Function(T)? result,
    WorkCounts Function(T)? counts,
  }) async {
    final run = await begin(category, stage, correlation: correlation);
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
  WorkLogRun._({this.executionId, this.wireRunId, this.correlationRunId});
  final String? executionId, wireRunId, correlationRunId;
  @Deprecated('Use executionId for the local handle')
  String? get id => executionId;
  bool _closed = false;
  Future<void> finish(
    WorkResult result, [
    WorkCounts counts = const WorkCounts(),
  ]) async {
    if (_closed) return;
    _closed = true;
    if (executionId != null) {
      try {
        await WorkLog.channel.invokeMethod<Object?>('workLogFinish', {
          'local_api_version': 2,
          'execution_id': executionId,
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
