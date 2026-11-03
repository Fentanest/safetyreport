// U2 observation only. No authority, persistence, retry, timer or platform call.
import 'dart:convert';
import 'dart:io' show pid;
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:sqflite/sqflite.dart' show DatabaseException;

enum RuntimeDiagEvent {
  authTransition,
  authPreparation,
  authInstall,
  authRecovery,
  nativeState,
  bootstrap,
  unit,
  owner,
  channel,
}

enum RuntimeDiagStage {
  start,
  tBegin,
  effectStart,
  effectDone,
  sessionVerified,
  receiptCommitted,
  finishCommitted,
  observed,
  result,
  entered,
  bodyStart,
  bodyResult,
  skipped,
  ended,
  cleanupPending,
  call,
  reply,
  error,
}

enum RuntimeDiagChannel { campaignControl, communityWork }

/// A closed vocabulary and hashed references keep untrusted native responses,
/// exception messages, credentials and file paths out of release logcat.
/// `SR_U2 ` is the payload tag (Android stdout's system tag remains `flutter`).
/// Use `logcat ... | grep -F 'SR_U2 '`; no debug/release feature gate is applied.
class RuntimeDiagnostics {
  static const tag = 'SR_U2';
  static bool enabled = true;

  /// Optional synchronous observer for tests. Never awaited; failures are inert.
  static void Function(String line)? sink;
  static int _sequence = 0;
  static int _calls = 0;
  static final String _source = _ref(Isolate.current.hashCode.toString());

  static const _units = {'U-M2', 'U-N', 'U-R', 'U-C.recv', 'U-C.local', 'U-G'};
  static const _methods = {
    'status',
    'processIncarnation',
    'beginBootstrap',
    'bootstrapDbVerified',
    'enterOrCoalesceDriver',
    'reserveUnit',
    'enterUnit',
    'heartbeat',
    'revoke',
    'end',
    'beginWrite',
    'enterWrite',
    'abandonWrite',
    'actualTxnEnd',
    'acquireStop',
    'renewStop',
    'releaseStop',
    'drain',
    'beginProtected',
    'enterProtected',
    'closeProtected',
    'dbResetBegin',
    'dbResetComplete',
    'dbResetObserved',
    'requestEvaluation',
    'acquirePlanner',
    'releasePlanner',
    'publishPlan',
    'finishDriverWithPlan',
    'finishDriverWithoutPlan',
    'recordUnitOutcome',
    'unitRetry',
    'repairPendingDeliveries',
    'ready',
    'finish',
  };
  static const _codes = {
    'Ready',
    'Recovering',
    'Reserved',
    'Running',
    'Granted',
    'InUse',
    'Closed',
    'Ended',
    'Fenced',
    'Revoking',
    'Stopped',
    'Busy',
    'AlreadyEntered',
    'Coalesced',
    'Drained',
    'DrainedFenced',
    'Timeout',
    'NotHeld',
    'Lost',
    'RetryPlan',
    'Published',
    'Applied',
    'ScheduleWait',
    'Suspended',
    'RejectedObsolete',
    'AlreadyClaimed',
    'AlreadyFinished',
    'Held',
    'Released',
    'InProgress',
    'Invalid',
    'Unsupported',
    'UnsupportedProcess',
    'Unavailable',
    'Fault',
    'StorageWait',
    'Stale',
    'Foreign',
    'InvalidTransition',
    'CapacityWait',
    'ProtocolUnknown',
    'Observer',
    'EnterLost',
    'none',
    'unavailable',
    'pending',
    'completed',
    'alreadyCompleted',
    'cancelled',
    'unknown',
    'installed',
    'already_installed',
    'install_join',
    'transition_provider_unavailable',
    'store_unavailable',
    'db_replaced',
    'db_unverified',
    'auth_session_mismatch',
    'preparation_unverified',
    'auth_transition_pending',
    'transition_pending',
    'transition_admission_busy',
    'transition_protection_unavailable',
    'native_cleanup_pending',
    'bootstrap_unavailable',
    'bootstrap_observed',
    'bootstrap_no_grant',
    'bootstrap_failed',
    'BootstrapReady',
    'db_local_verified',
    'progress',
    'yieldProgress',
    'noProgress',
    'waitExternal',
    'blocked',
    'gate_closed',
    'backoff',
    'bound_unknown',
    'skipped',
    'stable',
    'transitioning',
    'logged_out',
    'reauth_required',
    'login',
    'logout',
    'reauth',
    'officialScope',
    'modeClear',
    'bootstrapLogout',
    'unit',
    'driver',
    'write',
    'protected',
    'bootstrap',
    'claimed',
    'legacy',
    'executed',
    'deferred',
    'failed',
    'yield',
    'stopped',
    'failure',
    'incomplete',
    'end_unconfirmed',
    'close_unconfirmed',
    'abandon_unconfirmed',
    'unused_end_unconfirmed',
    'unused_close_unconfirmed',
  };

  static String _ref(String value) =>
      'h:${sha256.convert(utf8.encode(value)).toString().substring(0, 16)}';

  static String _error(Object error) => switch (error) {
    DatabaseException() => 'sqlite',
    PlatformException() => 'platform',
    MissingPluginException() => 'missing_plugin',
    StateError() => 'state',
    ArgumentError() => 'argument',
    FormatException() => 'format',
    _ => 'other',
  };

  /// All dynamic strings are either exact allowlist members or SHA-256 refs.
  /// No map/payload or error.toString() can enter the emitted record.
  static void emit(
    RuntimeDiagEvent event,
    RuntimeDiagStage stage, {
    String? code,
    String? target,
    String? phase,
    String? unit,
    String? operation,
    String? db,
    String? handle,
    String? parent,
    String? request,
    String? ledger,
    String? process,
    String? engine,
    int? generation,
    int? call,
    RuntimeDiagChannel? channel,
    String? method,
    bool? grant,
    bool? replayed,
    int? participants,
    int? permits,
    int? barriers,
    Object? error,
  }) {
    if (!enabled) return;
    try {
      final record = <String, Object>{
        'v': 1,
        'pid': pid,
        'source': _source,
        'seq': ++_sequence,
        'event': event.name,
        'stage': stage == RuntimeDiagStage.tBegin ? 'T_begin' : stage.name,
      };
      void value(String key, String? text, Set<String> allowed) {
        if (text == null) return;
        record[key] = allowed.contains(text) ? text : 'other';
        if (!allowed.contains(text)) record['${key}_ref'] = _ref(text);
      }

      void ref(String key, String? text) {
        if (text != null) record['${key}_ref'] = _ref(text);
      }

      void count(String key, int? n) {
        if (n != null && n >= 0) record[key] = n;
      }

      value('code', code, _codes);
      value('target', target, _codes);
      value('phase', phase, _codes);
      value('unit', unit, _units);
      value('method', method, _methods);
      ref('op', operation);
      ref('db', db);
      ref('handle', handle);
      ref('parent', parent);
      ref('request', request);
      ref('ledger', ledger);
      ref('process', process);
      ref('engine', engine);
      count('generation', generation);
      count('call', call);
      count('participants', participants);
      count('permits', permits);
      count('barriers', barriers);
      if (channel != null) {
        record['channel'] = channel == RuntimeDiagChannel.campaignControl
            ? 'campaign_control_v1'
            : 'community_work';
      }
      if (grant != null) record['grant'] = grant;
      if (replayed != null) record['replayed'] = replayed;
      if (error != null) record['error'] = _error(error);
      final line = '$tag ${jsonEncode(record)}';
      final output = sink;
      if (output != null) {
        output(line);
      } else {
        // print is intentional: debugPrint/developer.log can be filtered or
        // throttled differently; stdout remains present in Android release.
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {
      // Observability never changes the caller's grant, return, exception or
      // original Future/Close obligation. In particular there is no retry here.
    }
  }

  static String? _text(Object? value) => value is String ? value : null;
  static int? _integer(Object? value) => value is int ? value : null;

  /// Only the listed reference fields are inspected; arbitrary native payloads
  /// and malformed/custom Map access cannot escape this observation boundary.
  static void control(
    RuntimeDiagStage stage,
    int call,
    String method,
    Map<String, Object?> args, {
    String? code,
    bool? grant,
    bool? replayed,
    Object? error,
  }) {
    if (!enabled) return;
    try {
      emit(
        RuntimeDiagEvent.channel,
        stage,
        channel: RuntimeDiagChannel.campaignControl,
        call: call,
        method: method,
        code: code,
        grant: grant,
        replayed: replayed,
        error: error,
        request: _text(args['requestId']),
        unit: _text(args['unit']),
        db: _text(args['dbUuid'] ?? args['newDbUuid']),
        handle: _text(args['handle'] ?? args['permitId']),
        parent: _text(args['parentHandle']),
        ledger: _text(args['ledgerEpoch']),
        process: _text(args['processEpoch']),
      );
    } catch (_) {}
  }

  static void workerReady(int call, Map<String, Object?>? input) {
    if (!enabled) return;
    try {
      final control = input?['campaignControl'];
      final handle = control is Map ? _text(control['handle']) : null;
      emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.reply,
        channel: RuntimeDiagChannel.communityWork,
        method: 'ready',
        call: call,
        code: input == null ? 'ProtocolUnknown' : 'Ready',
        handle: handle,
        target: input?['campaignBootstrap'] == true
            ? 'bootstrap'
            : (handle == null ? 'legacy' : 'claimed'),
      );
    } catch (_) {}
  }

  /// Snapshot observation, not a claim that Dart performed native recovery.
  static void nativeSnapshot(Map<String, Object?> data) {
    if (!enabled) return;
    try {
      final recovery = data['lastRecovery'];
      emit(
        RuntimeDiagEvent.nativeState,
        RuntimeDiagStage.observed,
        code: _text(data['health']),
        db: _text(data['boundDbUuid']),
        ledger: _text(data['ledgerEpoch']),
        process: _text(data['processEpoch']),
        engine: _text(data['engineId']),
        participants: recovery is Map
            ? _integer(recovery['participants'])
            : null,
        permits: recovery is Map ? _integer(recovery['permits']) : null,
        barriers: recovery is Map ? _integer(recovery['barriers']) : null,
      );
    } catch (_) {}
  }

  /// Correlates concurrent channel invocations within pid/source. No request or
  /// capability is minted and turning diagnostics off does not affect callers.
  static int nextCall() => ++_calls;
}
