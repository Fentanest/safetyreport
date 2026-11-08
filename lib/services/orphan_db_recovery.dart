// B단계 (c'): reclaim the personal-DB leases a destroyed FlutterEngine left behind.
//
// Facts (2026-11-08, .team/status/opus-dbunavail.md "사실 조사" and S20 field check): destroying an engine
// shuts down only its root isolate. The sqflite_common_ffi helper isolate that owns the real SQLite handle
// keeps running, with the handle and any uncommitted transaction. The native lease therefore cannot be
// released on detach (no close ACK). Here the destroyed engine's OWN helper closes its handles; only that
// acknowledgement lets native release that engine's leases. Live engines are never touched (native refuses
// attached owners), and anything that cannot be proven stays fail-closed.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show pid;
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show SqfliteFfiIsolatePortServer;
// The helper protocol client of the pinned sqflite_common_ffi (2.4.3).
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart' show SqfliteIsolate;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;

import 'file_storage.dart';

/// Port-name prefix; the suffix is the engine's lease owner id (a random UUID). No path or account.
const sqliteHelperPortPrefix = 'sr.sqlite_helper.';

/// One SQLite helper per engine, as before ([lookupPort] is always null), but its request port is
/// published under this engine's owner id so a later engine can ask it to close what it left open.
class OwnerHelperPortServer implements SqfliteFfiIsolatePortServer {
  OwnerHelperPortServer(this.owner);
  final String owner;
  String get _name => '$sqliteHelperPortPrefix$owner';

  @override
  SendPort? lookupPort() => null;

  @override
  bool registerPort(SendPort sendPort) {
    IsolateNameServer.removePortNameMapping(_name);
    return IsolateNameServer.registerPortWithName(sendPort, _name);
  }

  @override
  bool unregisterPort() => IsolateNameServer.removePortNameMapping(_name);
}

/// Where orphan leases are listed and released (native DatabaseBridge on Android; fakes in tests).
abstract class OrphanLeaseSource {
  Future<List<Map<String, Object?>>> detachedOwners(String family);
  Future<int> releaseDetached(String owner, String family);
}

class _NativeOrphanLeaseSource implements OrphanLeaseSource {
  const _NativeOrphanLeaseSource();
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) =>
      DatabaseStorage.detachedOwners(family);
  @override
  Future<int> releaseDetached(String owner, String family) =>
      DatabaseStorage.releaseDetached(owner, family);
}

class OrphanDbRecovery {
  static OrphanLeaseSource source = const _NativeOrphanLeaseSource();

  @visibleForTesting
  static SendPort? Function(String owner) lookupHelper = (owner) =>
      IsolateNameServer.lookupPortByName('$sqliteHelperPortPrefix$owner');

  static const step = Duration(seconds: 2);

  /// Optional synchronous observer for tests (SR_U2 line).
  @visibleForTesting
  static void Function(String line)? sink;

  static Future<bool>? _running;

  /// Single run per process: concurrent callers share the same attempt.
  static Future<bool> reclaim(String family) {
    final running = _running;
    if (running != null) return running;
    final run = _reclaim(family).whenComplete(() => _running = null);
    _running = run;
    return run;
  }

  static Future<bool> _reclaim(String family) async {
    final started = DateTime.now();
    final owners = await source.detachedOwners(family);
    if (owners.isEmpty) return false;
    var closedOwners = 0, closedHandles = 0, skipped = 0;
    for (final row in owners) {
      final owner = row['owner'];
      final handles = row['handles'];
      if (owner is! String || handles is! List || row['provable'] != true) {
        skipped++;
        continue;
      }
      final port = lookupHelper(owner);
      if (port == null) {
        skipped++;
        continue;
      }
      final helper = SqfliteIsolate(sendPort: port);
      if (!await helper.ping(timeout: step)) {
        skipped++;
        continue;
      }
      var acknowledged = true;
      for (final id in handles) {
        try {
          await helper
              .handle(FfiMethodCall('closeDatabase', {'id': id}))
              .timeout(step);
          closedHandles++;
        } catch (e) {
          // "Database N not found": that handle is already closed in its helper.
          if (!e.toString().contains('not found')) {
            acknowledged = false;
            break;
          }
        }
      }
      if (!acknowledged) {
        skipped++;
        continue;
      }
      try {
        await source.releaseDetached(owner, family);
        closedOwners++;
      } catch (_) {
        skipped++;
      }
    }
    _emit(
      closedOwners > 0 ? 'orphan_closed' : 'orphan_kept',
      owners: closedOwners,
      handles: closedHandles,
      skipped: skipped,
      ms: DateTime.now().difference(started).inMilliseconds,
    );
    return closedOwners > 0;
  }

  static void _emit(
    String stage, {
    required int owners,
    required int handles,
    required int skipped,
    required int ms,
  }) {
    try {
      final line =
          'SR_U2 ${jsonEncode({'v': 1, 'pid': pid, 'event': 'dbLease', 'stage': stage, 'owners': owners, 'handles': handles, 'skipped': skipped, 'ms': ms})}';
      final out = sink;
      if (out != null) {
        out(line);
      } else {
        // ignore: avoid_print
        print(line);
      }
    } catch (_) {}
  }
}
