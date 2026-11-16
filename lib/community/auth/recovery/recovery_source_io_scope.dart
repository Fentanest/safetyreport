// D221 RECOVERY-PLAN v2 §1.3, §7.4 (ENGINE-ORPHAN §3.2/§7 R1, README "D221 sources bind every phase's owner by
// controlRecoverySource=sourceCheckId before its first I/O"): the ONE I/O entry of the control-only private
// source. The whole validation body (community/personal read-only opens, raw secure/prefs reads, native
// inspectSequence and the notice) runs inside a single storage activity that native admits against the
// `recovery_source` owner registered for the native-issued sourceCheckId BEFORE any I/O starts, and that ends
// only when the body joined. Same shape as BootstrapIoScope (bootstrap_io_scope.dart:90-103).
//
// Read-only results that are not SQL (secure storage, prefs, exchange artifacts, installation ID) are only ever
// consumed by the notice sent INSIDE this activity: if native sealed the lease (engine lost, R1 "read-only
// result fenced/discarded") the notice is refused and those results are discarded with it.
//
// Without the OWNER lease port the body is NOT started: there is no unfenced fallback on Android.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;

/// Typed refusal: the source body was NOT started (no I/O happened).
class RecoverySourceIoUnregistered implements Exception {
  const RecoverySourceIoUnregistered(this.code);
  final String code;
  @override
  String toString() => 'RecoverySourceIoUnregistered($code)';
}

/// Runs [body] as the control-only source I/O fenced by [sourceCheckId] over the community store at [path].
typedef RecoverySourceIoRunner =
    Future<T> Function<T>(
      String sourceCheckId,
      String path,
      Future<T> Function() body,
    );

abstract final class RecoverySourceIoScope {
  /// Production runner; tests replace it only through [debugRunner].
  static Future<T> run<T>(
    String sourceCheckId,
    String path,
    Future<T> Function() body,
  ) {
    final override = debugRunner;
    if (override != null) return override<T>(sourceCheckId, path, body);
    return _runFenced<T>(sourceCheckId, path, body);
  }

  @visibleForTesting
  static RecoverySourceIoRunner? debugRunner;

  /// Tests that drive the Android storage bridge through a mocked channel set this.
  @visibleForTesting
  static bool debugAndroidFenced = false;

  static bool get _androidFenced => Platform.isAndroid || debugAndroidFenced;

  static Future<T> _runFenced<T>(
    String sourceCheckId,
    String path,
    Future<T> Function() body,
  ) async {
    // Darwin: D227 defers iOS control recovery; native never issues a control-only plan there.
    if (!_androidFenced) {
      throw const RecoverySourceIoUnregistered('recovery_source_unsupported');
    }
    // D221 §7.4: the body runs only through
    // `DatabaseStorage.readActivity(path, body, scopeHost:, scopeReservation:, controlRecoverySource: sourceCheckId)`
    // (O1, app_file_storage). That OWNER argument is not in this tree yet (O1 7bb9e094 carries the Kotlin port
    // only), so the source is refused BEFORE any I/O instead of running unfenced.
    throw const RecoverySourceIoUnregistered(
      'recovery_source_lease_unavailable',
    );
  }
}
