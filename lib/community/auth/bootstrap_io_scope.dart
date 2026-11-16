// ENGINE-ORPHAN 3.2 (campaign-control-v2 optlink-4.8): the ONE I/O entry of the original
// bootstrap gateway. The whole body (community.db open, migration, creator, UUID read/
// ensure) runs inside a single storage activity that native admits against the granted
// bootstrap capability BEFORE any I/O starts and that ends only when the body's raw
// futures joined. Without the helper reservation/record it fails closed before any I/O:
// there is no unfenced fallback on Android.
import 'dart:async' show runZoned;
import 'dart:io' show Platform;
import 'dart:isolate' show SendPort;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show databaseFactory, getDatabasesPath;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart'
    show FfiMethodCall, srControlScopeZoneKey;

import '../../services/file_storage.dart';
import '../../services/orphan_db_recovery.dart' show OwnerHelperPortServer;
import '../community_store.dart' show communityStoreFileName;

/// Typed refusal: the bootstrap body was NOT started (no I/O happened).
class BootstrapIoUnregistered implements Exception {
  const BootstrapIoUnregistered(this.code);
  final String code;
  @override
  String toString() => 'BootstrapIoUnregistered($code)';
}

/// Runs [body] as the original bootstrap I/O fenced by [capability].
typedef BootstrapIoRunner =
    Future<T> Function<T>(String capability, Future<T> Function() body);

abstract final class BootstrapIoScope {
  /// Production runner; tests replace it only through [debugRunner].
  static Future<T> run<T>(String capability, Future<T> Function() body) {
    final override = debugRunner;
    if (override != null) return override<T>(capability, body);
    return _runFenced<T>(capability, body);
  }

  @visibleForTesting
  static BootstrapIoRunner? debugRunner;

  /// Host/unit tests that drive the Android storage bridge through a mocked channel.
  @visibleForTesting
  static Future<SendPort?> Function(String path)? debugHelperPort;

  @visibleForTesting
  static Future<String> Function()? debugCommunityPath;

  /// Tests that drive the Android bridge through a mocked storage channel set this.
  @visibleForTesting
  static bool debugAndroidFenced = false;

  static bool get _androidFenced => Platform.isAndroid || debugAndroidFenced;

  static Future<T> _runFenced<T>(
    String capability,
    Future<T> Function() body,
  ) async {
    // Darwin: the same rule is required (ENGINE-ORPHAN 8) on its own coordinator; it is
    // NOT implemented here yet and is reported as an iOS gap, never as Android coverage.
    if (!_androidFenced) return body();
    final path =
        await (debugCommunityPath ??
            () async =>
                p.join(await getDatabasesPath(), communityStoreFileName))();
    final String host;
    final int reservation;
    try {
      final helper =
          await (debugHelperPort ??
              (path) => OwnerHelperPortServer.ensureCurrentWith(
                () => databaseFactory,
                path,
              ))(path);
      if (helper == null) throw const BootstrapIoUnregistered('helper_missing');
      final r =
          await SqfliteIsolate(
                sendPort: helper,
              ).handle(FfiMethodCall('srOpenReserve', {'path': path}))
              as Map;
      host = r['hostId'] as String;
      reservation = r['reservation'] as int;
    } on BootstrapIoUnregistered {
      rethrow;
    } catch (error) {
      throw BootstrapIoUnregistered('helper_reservation_failed: $error');
    }
    // The helper binds this body's transactions/cursors to the scope (P11): every helper request issued
    // inside carries it, including ones made through a connection cached before this body started.
    DatabaseStorage.propagatedZoneKeys.add(srControlScopeZoneKey);
    return DatabaseStorage.readActivity<T>(
      path,
      () => runZoned(body, zoneValues: {srControlScopeZoneKey: reservation}),
      scopeHost: host,
      scopeReservation: reservation,
      controlBootstrap: capability,
    );
  }
}
