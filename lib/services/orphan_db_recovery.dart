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
import 'dart:io' show Platform, pid;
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

/// Process-wide, per-family reclaim coordination across engines/isolates.
abstract class ReclaimClaims {
  /// A token, or null while someone else holds this family's claim.
  Future<Object?> acquire(String family);
  Future<void> release(Object token);
}

/// Android: native DatabaseBridge claim (dropped automatically if the claiming engine is destroyed).
class _NativeClaims implements ReclaimClaims {
  const _NativeClaims();
  @override
  Future<Object?> acquire(String family) => DatabaseStorage.reclaimClaim(family);
  @override
  Future<void> release(Object token) =>
      DatabaseStorage.reclaimDone(token as String);
}

/// Elsewhere (host): an IsolateNameServer name is atomic and shared by every isolate of the process.
class _NameServerClaims implements ReclaimClaims {
  final _ports = <String, ReceivePort>{};
  String _name(String family) => 'sr.orphan_reclaim.${family.hashCode}';
  @override
  Future<Object?> acquire(String family) async {
    final port = ReceivePort();
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _name(family))) {
      port.close();
      return null;
    }
    _ports[family] = port;
    return family;
  }

  @override
  Future<void> release(Object token) async {
    final family = token as String;
    IsolateNameServer.removePortNameMapping(_name(family));
    _ports.remove(family)?.close();
  }
}

class OrphanDbRecovery {
  static OrphanLeaseSource source = const _NativeOrphanLeaseSource();

  static ReclaimClaims claims = Platform.isAndroid
      ? const _NativeClaims()
      : _NameServerClaims();

  @visibleForTesting
  static SendPort? Function(String owner) lookupHelper = (owner) =>
      IsolateNameServer.lookupPortByName('$sqliteHelperPortPrefix$owner');

  static const step = Duration(seconds: 2);

  /// How long a caller waits for another engine's reclaim of the same family.
  static const claimWait = Duration(seconds: 10);

  /// Optional synchronous observer for tests (SR_U2 line).
  @visibleForTesting
  static void Function(String line)? sink;

  static final Map<String, Future<bool>> _running = {};

  /// One run per family in this isolate (callers share it); across isolates/engines the native
  /// per-family claim allows one at a time. A caller that waited for another holder returns true
  /// (the refused step is worth one retry) without listing or releasing anything itself.
  static Future<bool> reclaim(String family) {
    final running = _running[family];
    if (running != null) return running;
    // A block body: returning the removed Future from whenComplete would make `run` wait on itself.
    final run = _claimed(family).whenComplete(() {
      _running.remove(family);
    });
    _running[family] = run;
    return run;
  }

  static Future<bool> _claimed(String family) async {
    var token = await claims.acquire(family);
    if (token == null) {
      final until = DateTime.now().add(claimWait);
      while (token == null && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        token = await claims.acquire(family);
      }
      if (token == null) return false;
      await claims.release(token);
      return true; // another engine/isolate just ran this family's reclaim
    }
    try {
      return await _reclaim(family);
    } finally {
      try {
        await claims.release(token);
      } catch (_) {}
    }
  }

  static Future<bool> _reclaim(String family) async {
    final started = DateTime.now();
    final owners = await source.detachedOwners(family);
    if (owners.isEmpty) return false;
    var closedOwners = 0, closedHandles = 0, skipped = 0;
    for (final row in owners) {
      final owner = row['owner'];
      final handles = row['handles'];
      final cursors = row['cursors'] ?? const [];
      // Dart-side guard as well as native: only an owner whose every lease is a SQLite handle its own
      // helper can close. No handle (e.g. only an activity that may cover a raw worker) proves nothing.
      if (owner is! String ||
          handles is! List ||
          handles.isEmpty ||
          cursors is! List ||
          row['provable'] != true ||
          (row['activity'] ?? 0) != 0) {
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
      // Unfinished paged cursors keep their statement — and the file — open after a plain close.
      for (final c in cursors) {
        if (c is! Map) {
          acknowledged = false;
          break;
        }
        try {
          await helper
              .handle(
                FfiMethodCall('queryCursorNext', {
                  'id': c['handle'],
                  'cursorId': c['cursor'],
                  'cancel': true,
                  'transactionId': -1, // past a transaction the dead engine left open
                }),
              )
              .timeout(step);
        } catch (e) {
          if (!e.toString().contains('not found')) {
            acknowledged = false;
            break;
          }
        }
      }
      for (final id in handles) {
        if (!acknowledged) break;
        try {
          await helper
              .handle(FfiMethodCall('closeDatabase', {'id': id}))
              .timeout(step);
          closedHandles++;
        } catch (e) {
          // "Database N not found": that handle is already closed in its helper.
          if (!e.toString().contains('not found')) acknowledged = false;
        }
      }
      if (!acknowledged) {
        skipped++;
        continue;
      }
      try {
        // Only what native actually released counts (another engine may have finished it first).
        if (await source.releaseDetached(owner, family) > 0) closedOwners++;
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
