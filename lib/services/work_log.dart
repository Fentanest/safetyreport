import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'app_prefs_keys.dart';
import 'community_auth_service.dart';
import 'app_platform_capabilities.dart';
import 'native_work_scheduler.dart';
import 'secure_storage_migration.dart';
import '../community/sharing/sharing_assembly.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/gate/access_evidence.dart' show processingIdentityKey;

const diagnosticsTaskName = 'community-diagnostics-v1';
const diagnosticsInterval = Duration(minutes: 15);

enum DiagnosticsSchedulingState {
  unbound,
  inactive,
  active,
  unavailable,
  failed,
  disabled,
}

/// Local observation only, never a permission cache. The original cause remains
/// available to callers; logs contain only the fixed reason and error family.
final class DiagnosticsSchedulingStatus {
  const DiagnosticsSchedulingStatus(this.state, this.reason, [this.cause]);
  final DiagnosticsSchedulingState state;
  final String reason;
  final Object? cause;
}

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
  waitingAuth('waiting_auth'),
  waitingConsent('waiting_consent'),
  waitingConnection('waiting_connection'),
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
  }) => _begin(category, stage, correlation: correlation);

  static Future<WorkLogRun> _begin(
    WorkCategory category,
    WorkStage stage, {
    WorkLogCorrelation? correlation,
    bool personalProducer = false,
  }) async {
    if (!enabled) return WorkLogRun._();
    try {
      final ({String? owner, String loginEpoch}) scope;
      if (personalProducer) {
        final detected = await _personalProducerScope();
        if (detected == null) return WorkLogRun._();
        scope = detected;
      } else {
        final identity = await SecureStorageMigration.isDone()
            ? await CommunityAuthService.instance.workLogIdentity()
            : null;
        scope = (
          owner: identity?.owner,
          loginEpoch: identity?.loginEpoch ?? 'unbound',
        );
      }
      if (correlation != null &&
          (scope.owner != correlation.owner ||
              scope.loginEpoch != correlation.loginEpoch ||
              !_uuid.hasMatch(correlation.runId))) {
        throw const FormatException('work_log_scope_mismatch');
      }
      final accepted = await channel
          .invokeMapMethod<String, Object?>('workLogBegin', {
            'local_api_version': 2,
            'owner_user_id': scope.owner,
            'login_epoch': scope.loginEpoch,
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

  /// A null scope requires positive evidence that this installation is personal.
  static Future<({String? owner, String loginEpoch})?>
  _personalProducerScope() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final migrated = prefs.getBool(AppPrefsKeys.secureStorageV10Migrated);
    final initialized = prefs.getBool(AppPrefsKeys.secureStorageV11Initialized);
    if (migrated != true && initialized != true) {
      throw StateError('work_log_storage_not_initialized');
    }

    final auth = CommunityAuthService.instance;
    final view = await auth.kakaoUnlinkSessionView();
    final session = view.session;
    if (session != null) {
      // Keep the existing connected-at hash used by diagnostics. A missing or
      // changed identity after the strict read is a failed observation.
      final identity = await auth.workLogIdentity();
      if (identity == null || identity.owner != session.userId) {
        throw StateError('work_log_identity_unavailable');
      }
      return (owner: identity.owner, loginEpoch: identity.loginEpoch);
    }

    final writer = await auth.readBackgroundWriter();
    final selected = prefs.getBool(AppPrefsKeys.sharingSelected);
    final hadConsent = prefs.getBool(AppPrefsKeys.sharingHadValidConsent);
    if (view.loginBusy ||
        selected == true ||
        hadConsent == true ||
        prefs.get(processingIdentityKey) != null ||
        writer != null) {
      return (owner: null, loginEpoch: 'unbound');
    }
    return null;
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

  static const _schedulingZone = #sharingDiagnosticsScheduling;
  static bool _watchingAuth = false;
  static WeakReference<SharingStatusService>? _scheduledFor;
  static bool _periodicInstalled = false;
  static bool _hadReservations = false;
  // D204: the sharing status check (community-status-check-v3) is a sharing worker. It is reserved only after the
  // Dart sharing judgment says sharing is active, and a phone whose judgment is known-inactive keeps none — older
  // versions reserved it at every app start, so a known-inactive judgment cancels it once per process by name.
  static bool _statusCheckInstalled = false;
  static bool _statusCheckCleared = false;
  static Future<void> _scheduleTail = Future.value();
  static final diagnosticsScheduling = ValueNotifier(
    const DiagnosticsSchedulingStatus(
      DiagnosticsSchedulingState.unbound,
      'sharing_unbound',
    ),
  );

  /// Called by main as before: observe auth changes, but do not create shared
  /// work before the actual FLOW service has been assembled and bound.
  static Future<void> initialize() async {
    if (!_watchingAuth) {
      _watchingAuth = true;
      CommunityAuthService.instance.state.addListener(wake);
    }
    if (SharingScope.service == null) {
      _diagnosticsStatus(DiagnosticsSchedulingState.unbound, 'sharing_unbound');
    }
  }

  static Future<void> bindSharingDiagnostics(SharingStatusService service) {
    if (!identical(SharingScope.service, service)) {
      throw StateError('sharing_scope_not_installed');
    }
    return _queueDiagnosticsSchedule();
  }

  static Future<void> wake() async {
    if (Zone.current[_deliveryZone] == true ||
        Zone.current[_schedulingZone] == true) {
      return;
    }
    await _queueDiagnosticsSchedule();
  }

  static Future<void> _queueDiagnosticsSchedule() {
    final next = _scheduleTail.then(
      (_) =>
          runZoned(_scheduleDiagnostics, zoneValues: {_schedulingZone: true}),
    );
    // The scheduling routine reports its own failure. Retain an explicit state
    // even if a programming error escapes; never turn it into inactive.
    _scheduleTail = next.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) {
        _diagnosticsStatus(
          DiagnosticsSchedulingState.failed,
          'diagnostics_schedule_failed',
          e,
        );
      },
    );
    return next;
  }

  static Future<void> _scheduleDiagnostics() async {
    if (!enabled) {
      _diagnosticsStatus(
        DiagnosticsSchedulingState.disabled,
        'diagnostics_disabled',
      );
      return;
    }
    final service = SharingScope.service;
    if (service == null) {
      _diagnosticsStatus(DiagnosticsSchedulingState.unbound, 'sharing_unbound');
      return;
    }
    if (!identical(_scheduledFor?.target, service)) {
      _scheduledFor = WeakReference(service);
      _periodicInstalled = false;
    }
    try {
      final status = await service.check();
      if (!identical(SharingScope.service, service)) {
        _diagnosticsStatus(
          DiagnosticsSchedulingState.unbound,
          'sharing_scope_changed',
        );
        return;
      }
      if (!status.isSharingActive) {
        if (status.mayQueryServer &&
            status.server == SharingServerDecision.unknown) {
          _diagnosticsStatus(
            DiagnosticsSchedulingState.unavailable,
            'sharing_status_unknown',
          );
          return;
        }
        // Known withdrawal closes only diagnostic work. Native confirms its
        // tag cancellation; legacy untagged work is cancelled by exact name.
        if (_hadReservations || status.mayQueryServer) {
          for (final unique in [
            'community-diagnostics-periodic-v1',
            diagnosticsTaskName,
            'community-diagnostics-retry-v2',
            'community-diagnostics-retry-v1',
          ]) {
            await const NativeWorkScheduler().cancelByUniqueName(unique);
          }
          final cancelled = await channel.invokeMapMethod<String, Object?>(
            'cancelDiagnostics',
          );
          if (cancelled?['cancelRequested'] != true ||
              cancelled!['cancelRequested'] is! bool) {
            throw const FormatException('diagnostics_cancel_unconfirmed');
          }
          _hadReservations = false;
          _periodicInstalled = false;
        }
        // iOS never reserves native work (NativeWorkScheduler refuses it there), so there is nothing to cancel.
        if (!isIosApp && !_statusCheckCleared) {
          await const NativeWorkScheduler().cancelByUniqueName(
            communityStatusTaskName,
          );
          _statusCheckCleared = true;
          _statusCheckInstalled = false;
        }
        _diagnosticsStatus(
          DiagnosticsSchedulingState.inactive,
          'sharing_inactive',
        );
        return;
      }
      if (!_statusCheckInstalled) {
        await NativeWorkScheduler.ensureStatusCheck();
        _statusCheckInstalled = true;
        _statusCheckCleared = false;
        if (!identical(SharingScope.service, service)) {
          _diagnosticsStatus(
            DiagnosticsSchedulingState.unbound,
            'sharing_scope_changed',
          );
          return;
        }
      }
      if (!_periodicInstalled) {
        await const NativeWorkScheduler().registerPeriodicTask(
          'community-diagnostics-periodic-v1',
          diagnosticsTaskName,
          frequency: diagnosticsInterval,
        );
        _hadReservations = true;
        if (!identical(SharingScope.service, service)) {
          _diagnosticsStatus(
            DiagnosticsSchedulingState.unbound,
            'sharing_scope_changed',
          );
          return;
        }
        _periodicInstalled = true;
      }
      await const NativeWorkScheduler().registerOneOffTask(
        diagnosticsTaskName,
        diagnosticsTaskName,
        initialDelay: diagnosticsInterval,
      );
      _hadReservations = true;
      _diagnosticsStatus(
        DiagnosticsSchedulingState.active,
        'diagnostics_scheduled',
      );
    } catch (error) {
      _diagnosticsStatus(
        DiagnosticsSchedulingState.failed,
        'diagnostics_schedule_failed',
        error,
      );
      if (error is Error) rethrow;
    }
  }

  static void _diagnosticsStatus(
    DiagnosticsSchedulingState state,
    String reason, [
    Object? cause,
  ]) {
    diagnosticsScheduling.value = DiagnosticsSchedulingStatus(
      state,
      reason,
      cause,
    );
    if (state == DiagnosticsSchedulingState.failed ||
        state == DiagnosticsSchedulingState.unavailable ||
        state == DiagnosticsSchedulingState.unbound) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: reason,
        error: cause,
      );
    }
  }

  @visibleForTesting
  static void resetDiagnosticsForTest() {
    if (_watchingAuth) CommunityAuthService.instance.state.removeListener(wake);
    _watchingAuth = false;
    _scheduledFor = null;
    _periodicInstalled = _hadReservations = false;
    _statusCheckInstalled = _statusCheckCleared = false;
    _scheduleTail = Future.value();
    diagnosticsScheduling.value = const DiagnosticsSchedulingStatus(
      DiagnosticsSchedulingState.unbound,
      'sharing_unbound',
    );
  }

  static Future<T> track<T>(
    WorkCategory category,
    WorkStage stage,
    Future<T> Function() action, {
    WorkLogCorrelation? correlation,
    bool personalProducer = false,
    WorkResult Function(T)? result,
    WorkCounts Function(T)? counts,
  }) async {
    final run = await _begin(
      category,
      stage,
      correlation: correlation,
      personalProducer: personalProducer,
    );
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
