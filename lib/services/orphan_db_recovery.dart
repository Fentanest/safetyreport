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
import 'dart:math' as math;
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
/// [releaseDetached] is the all-or-nothing release older fakes model; the native source instead
/// implements [ReceiptLeaseSource] and releases only what a helper receipt proves.
abstract class OrphanLeaseSource {
  Future<List<Map<String, Object?>>> detachedOwners(String family);
  Future<int> releaseDetached(String owner, String family);
}

/// Releases, under a claim, only the leases a helper close receipt proves (B2-1).
abstract class ReceiptLeaseSource implements OrphanLeaseSource {
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedIds,
  );
}

class _NativeOrphanLeaseSource implements ReceiptLeaseSource {
  const _NativeOrphanLeaseSource();
  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) =>
      DatabaseStorage.detachedOwners(family);
  @override
  Future<int> releaseDetached(String owner, String family) =>
      throw UnsupportedError('receipt_required');
  @override
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedIds,
  ) => DatabaseStorage.reclaimFinish(
    claimId: claim.id,
    owner: owner,
    path: family,
    hostId: hostId,
    closedIds: closedIds,
  );
}

class ReclaimClaim {
  const ReclaimClaim(this.id, this.operationId);
  final String id;

  /// Same across a takeover, so the helper answers a repeated close with the stored receipt.
  final String operationId;
}

/// Process-wide, per-family reclaim coordination across engines/isolates.
abstract class ReclaimClaims {
  /// A claim, or null while someone else (alive) holds this family's claim.
  Future<ReclaimClaim?> acquire(String family);
  Future<void> release(ReclaimClaim claim, int released);
}

/// Android: native DatabaseBridge claim (a dead claimant's claim is taken over with the same operation).
class _NativeClaims implements ReclaimClaims {
  const _NativeClaims();
  @override
  Future<ReclaimClaim?> acquire(String family) async {
    final c = await DatabaseStorage.reclaimClaim(family);
    if (c == null) return null;
    return ReclaimClaim(c['claimId'] as String, c['operationId'] as String);
  }

  @override
  Future<void> release(ReclaimClaim claim, int released) =>
      DatabaseStorage.reclaimDone(claim.id, released);
}

/// Elsewhere (host): an IsolateNameServer name is atomic and shared by every isolate of the process.
class _NameServerClaims implements ReclaimClaims {
  final _ports = <String, ReceivePort>{};
  String _name(String family) => 'sr.orphan_reclaim.${family.hashCode}';
  @override
  Future<ReclaimClaim?> acquire(String family) async {
    final port = ReceivePort();
    if (!IsolateNameServer.registerPortWithName(port.sendPort, _name(family))) {
      port.close();
      return null;
    }
    _ports[family] = port;
    final r = math.Random.secure();
    return ReclaimClaim(
      family,
      List.generate(16, (_) => r.nextInt(256).toRadixString(16)).join(),
    );
  }

  @override
  Future<void> release(ReclaimClaim claim, int released) async {
    IsolateNameServer.removePortNameMapping(_name(claim.id));
    _ports.remove(claim.id)?.close();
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

  /// The helper waits for a statement already running on the handle before closing it.
  static const closeStep = Duration(seconds: 10);

  /// How long a caller waits for another engine's reclaim of the same family.
  static const claimWait = Duration(seconds: 15);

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
    var claim = await claims.acquire(family);
    if (claim == null) {
      final until = DateTime.now().add(claimWait);
      while (claim == null && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        claim = await claims.acquire(family);
      }
      if (claim == null) return false;
      await claims.release(claim, 0);
      return true; // another engine/isolate just ran this family's reclaim
    }
    var released = 0;
    try {
      released = await _reclaim(family, claim);
      return released > 0;
    } finally {
      try {
        await claims.release(claim, released);
      } catch (_) {}
    }
  }

  static Future<int> _reclaim(String family, ReclaimClaim claim) async {
    final started = DateTime.now();
    final owners = await source.detachedOwners(family);
    if (owners.isEmpty) return 0;
    final receiptSource = source is ReceiptLeaseSource
        ? source as ReceiptLeaseSource
        : null;
    var releasedTokens = 0, closedOwners = 0, closedHandles = 0, skipped = 0;
    for (final row in owners) {
      final owner = row['owner'];
      final handles = row['handles'];
      if (owner is! String || handles is! List || handles.isEmpty) {
        skipped++; // no SQLite handle a helper can close proves nothing (e.g. only an activity guard)
        continue;
      }
      // An all-or-nothing source may release only a fully provable owner.
      if (receiptSource == null &&
          (row['provable'] != true || (row['activity'] ?? 0) != 0)) {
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
      try {
        final host =
            (await helper
                    .handle(const FfiMethodCall('srHost'))
                    .timeout(step)
                as Map)['hostId']
                as String;
        // Handles listed for another helper (another host id) are not this helper's to close.
        final ids = <int>[
          for (final h in handles)
            if (h is int) h else if (h is Map && h['host'] == host) h['id'] as int,
        ];
        if (ids.isEmpty) {
          skipped++;
          continue;
        }
        final receipt =
            await helper
                    .handle(
                      FfiMethodCall('srQuiesceClose', {
                        'operationId': '${claim.operationId}:$owner',
                        'family': family,
                        'ids': ids,
                      }),
                    )
                    .timeout(closeStep)
                as Map;
        if (receipt['hostId'] != host) {
          skipped++;
          continue;
        }
        final status = receipt['status'] as Map;
        final closed = [
          for (final id in ids)
            if (status['$id'] == 'closed' || status['$id'] == 'closed_before')
              id,
        ];
        closedHandles += closed.length;
        final released = receiptSource != null
            ? await receiptSource.finish(claim, owner, family, host, closed)
            : (closed.length == ids.length
                  ? await source.releaseDetached(owner, family)
                  : 0);
        releasedTokens += released;
        if (released > 0) closedOwners++;
        if (closed.length < ids.length) skipped++;
      } catch (_) {
        // No receipt (timeout, lost reply, refused): nothing is released; the same operation id
        // asks the helper again on the next attempt and gets the stored receipt.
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
    return releasedTokens;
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
