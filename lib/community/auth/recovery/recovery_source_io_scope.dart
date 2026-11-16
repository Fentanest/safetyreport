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
// Without the helper reservation or the native `recovery_source` owner (OWNER refuses an unknown/sealed checkId
// with database_bootstrap_unprovable) the body is NOT started: there is no unfenced fallback on Android.
import 'dart:async' show runZoned;
import 'dart:io' show Platform;
import 'dart:isolate' show SendPort;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart' show databaseFactory;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart'
    show FfiMethodCall, srControlScopeZoneKey;

import '../../../services/file_storage.dart';
import '../../../services/orphan_db_recovery.dart' show OwnerHelperPortServer;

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

  /// Host/unit tests that drive the Android storage bridge through a mocked channel.
  @visibleForTesting
  static Future<SendPort?> Function(String path)? debugHelperPort;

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
    final String host;
    final int reservation;
    try {
      final helper =
          await (debugHelperPort ??
              (path) => OwnerHelperPortServer.ensureCurrentWith(
                () => databaseFactory,
                path,
              ))(path);
      if (helper == null) {
        throw const RecoverySourceIoUnregistered('helper_missing');
      }
      final r =
          await SqfliteIsolate(
                sendPort: helper,
              ).handle(FfiMethodCall('srOpenReserve', {'path': path}))
              as Map;
      host = r['hostId'] as String;
      reservation = r['reservation'] as int;
    } on RecoverySourceIoUnregistered {
      rethrow;
    } catch (error) {
      throw RecoverySourceIoUnregistered('helper_reservation_failed: $error');
    }
    // The helper binds this body's transactions/cursors to the scope: every helper request issued inside
    // carries it, including ones made through a connection cached before this body started.
    DatabaseStorage.propagatedZoneKeys.add(srControlScopeZoneKey);
    return DatabaseStorage.readActivity<T>(
      path,
      () => runZoned(body, zoneValues: {srControlScopeZoneKey: reservation}),
      scopeHost: host,
      scopeReservation: reservation,
      controlRecoverySource: sourceCheckId,
    );
  }
}
