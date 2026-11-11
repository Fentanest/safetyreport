// ignore_for_file: implementation_imports, depend_on_referenced_packages
// B2 release-gate host tests (Reviewer(sol) b24 재검수 296f72f4, items 6, 7, 9, 10, 11): shared support.
//
// [NativeLedger] models the native lease ledger (DatabaseBridge.kt): leases with the same tags
// ("pending:<host>:<rid>", "scope:<host>:<rid>", "activity:<host>:<worker>", "handle:<host>:<id>"), writes on
// a connection, drain → exchange → borrowed records, attached owners, detachedOwners rows, finish releasing
// only what a receipt names, adopt handing a dead exchange over, referencedHosts. The Kotlin
// OrphanReclaimBridgeTest checks the real bridge; these tests check the Dart reclaim and the real helpers
// against the same contract. [LedgerSource] is the reclaim's source over it, in this isolate or (through a
// port) in another one.
import '../../support/open_fd_probe.dart';
import '../../support/darwin_host_storage.dart';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:app_file_storage/src/posix_io.dart' show PosixIo;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';

class Lease {
  Lease(this.owner, this.family, this.kind, {this.tag, this.parent});
  String owner;
  final String family, kind; // connection | write | drain | exchange | borrowed
  String? tag;
  final String? parent;
}

class NativeLedger {
  final leases = <String, Lease>{};
  final attached = <String>{};
  final detaching = <String>{};

  /// Every lease released, with how often (a second release of the same lease is a fault of the model's user).
  final releases = <String, int>{};
  final events = <String>[];
  var _next = 0;

  String add(
    String owner,
    String family,
    String kind, {
    String? tag,
    String? parent,
  }) {
    final id = 'L${++_next}';
    leases[id] = Lease(owner, family, kind, tag: tag, parent: parent);
    return id;
  }

  void tag(String id, String tag) {
    final l = leases[id] ?? (throw StateError('database_lease_missing'));
    if (l.tag != null &&
        !(l.tag!.startsWith('pending:') && tag.startsWith('handle:'))) {
      throw StateError('database_tag');
    }
    l.tag = tag;
  }

  void release(String id) {
    if (leases.remove(id) != null) releases[id] = (releases[id] ?? 0) + 1;
  }

  List<String> _parts(Lease l) => l.tag?.split(':') ?? const [];
  bool _tagged(Lease l, String prefix) =>
      (l.kind == 'connection' || l.kind == 'borrowed') &&
      _parts(l).length == 3 &&
      _parts(l)[0] == prefix;
  Map<String, Object?> _ref(Lease l) => {
    'host': _parts(l)[1],
    'id': int.parse(_parts(l)[2]),
  };

  List<Map<String, Object?>> detachedOwners(String family) {
    final byOwner = <String, List<Lease>>{};
    for (final l in leases.values) {
      if (l.family == family && !attached.contains(l.owner)) {
        (byOwner[l.owner] ??= []).add(l);
      }
    }
    return [
      for (final e in byOwner.entries)
        () {
          final ls = e.value;
          final handles = [
            for (final l in ls)
              if (_tagged(l, 'handle')) _ref(l),
          ];
          final workers = [
            for (final l in ls)
              if (_tagged(l, 'activity')) _ref(l),
          ];
          final reservations = {
            for (final l in ls)
              if (_tagged(l, 'pending') || _tagged(l, 'scope'))
                '${l.tag}': _ref(l),
          }.values.toList();
          final exchange = ls.any((l) => l.kind == 'exchange');
          final drainOnly = !exchange && ls.any((l) => l.kind == 'drain');
          final unproven = ls.where(
            (l) =>
                !(l.kind == 'drain' || l.kind == 'exchange') &&
                !(_tagged(l, 'handle') ||
                    _tagged(l, 'activity') ||
                    _tagged(l, 'pending') ||
                    _tagged(l, 'scope')) &&
                !(l.kind == 'write' &&
                    l.parent != null &&
                    leases[l.parent] != null),
          );
          return <String, Object?>{
            'owner': e.key,
            'handles': handles,
            'workers': workers,
            'reservations': reservations,
            'exchange': exchange,
            'drainOnly': drainOnly,
            'borrowed': ls.where((l) => l.kind == 'borrowed').length,
            'provable':
                (handles.isNotEmpty ||
                    workers.isNotEmpty ||
                    reservations.isNotEmpty) &&
                unproven.isEmpty &&
                !exchange,
          };
        }(),
    ];
  }

  /// Releases only what [host]'s receipt proves (and the writes on a released connection); a drain that
  /// never reached its exchange goes with any finish of that owner.
  int finish(
    String owner,
    String family,
    String host,
    List<int> ids,
    List<int> workers,
    List<int> reservations,
  ) {
    if (attached.contains(owner)) throw StateError('database_owner_attached');
    events.add('finish:$owner:$host:$ids:$workers:$reservations');
    final gone = <String>[];
    leases.forEach((id, l) {
      if (l.owner != owner || l.family != family) return;
      final p = _parts(l);
      if (p.length != 3 || p[1] != host) return;
      final n = int.parse(p[2]);
      if ((p[0] == 'handle' && ids.contains(n)) ||
          (p[0] == 'activity' && workers.contains(n)) ||
          ((p[0] == 'pending' || p[0] == 'scope') &&
              reservations.contains(n))) {
        gone.add(id);
      }
    });
    final writes = [
      for (final e in leases.entries)
        if (e.value.kind == 'write' && gone.contains(e.value.parent)) e.key,
    ];
    final owned = leases.entries.where(
      (e) => e.value.owner == owner && e.value.family == family,
    );
    final drainOnly =
        !owned.any((e) => e.value.kind == 'exchange') &&
        owned.any((e) => e.value.kind == 'drain');
    final drains = drainOnly
        ? [
            for (final e in owned)
              if (e.value.kind == 'drain') e.key,
          ]
        : const <String>[];
    for (final id in [...gone, ...writes, ...drains]) {
      release(id);
    }
    return gone.length + writes.length + drains.length;
  }

  Map<String, String> adopt(String owner, String family, String claimant) {
    if (attached.contains(owner)) throw StateError('database_owner_attached');
    if (!attached.contains(claimant)) {
      throw StateError('database_claimant_detached');
    }
    final owned = leases.entries
        .where((e) => e.value.owner == owner && e.value.family == family)
        .toList();
    if (owned.any(
      (e) => e.value.kind == 'borrowed' || e.value.kind == 'connection',
    )) {
      events.add('adopt_refused:$owner');
      throw StateError('database_borrowed_open');
    }
    final drain = owned
        .where((e) => e.value.kind == 'drain')
        .map((e) => e.key)
        .firstOrNull;
    final exchange = owned
        .where((e) => e.value.kind == 'exchange')
        .map((e) => e.key)
        .firstOrNull;
    if (drain == null || exchange == null) {
      throw StateError('database_no_exchange');
    }
    leases[drain]!.owner = claimant;
    leases[exchange]!.owner = claimant;
    events.add('adopt:$owner->$claimant');
    return {'drain': drain, 'exchange': exchange};
  }

  // --- Claims per family, as DatabaseBridge.claim/claimDone/claimResult: Busy while a live engine holds the
  // family's claim; a claim whose claimant is no longer attached is taken over with the SAME operation id.
  final claims = <String, ({String id, String operationId, String claimant})>{};
  final results = <String, Map<String, Object?>>{};

  Map<String, Object?>? claim(String family, String owner) {
    final current = claims[family];
    if (current != null &&
        (current.claimant == owner || attached.contains(current.claimant))) {
      return null; // Busy
    }
    final next = (
      id: 'C${++_next}',
      operationId: current?.operationId ?? 'op${++_next}',
      claimant: owner,
    );
    claims[family] = next;
    events.add('claim:$family:$owner${current != null ? ':takeover' : ''}');
    return {
      'claimId': next.id,
      'operationId': next.operationId,
      'takeover': current != null,
    };
  }

  void claimDone(String claimId, int released) {
    final e = claims.entries.where((e) => e.value.id == claimId).firstOrNull;
    if (e == null) return;
    claims.remove(e.key);
    if (released >= 0) {
      final prev = results[e.key];
      results[e.key] = {
        'operationId': e.value.operationId,
        'released': released,
        'revision': ((prev?['revision'] as int?) ?? 0) + 1,
        'releasedTotal': ((prev?['releasedTotal'] as int?) ?? 0) + released,
      };
    }
  }

  Map<String, Object?> referencedHosts() => {
    'hosts': {
      for (final l in leases.values)
        if (_parts(l).length == 3) _parts(l)[1],
    }.toList(),
    'detaching': detaching.length,
    'claims': claims.length,
  };

  List<String> of(String owner) => [
    for (final e in leases.entries)
      if (e.value.owner == owner) '${e.value.kind}:${e.value.tag}',
  ];

  /// Remote calls: `[method, args..., reply]`.
  Object? handle(String me, List<Object?> call) {
    switch (call[0]) {
      case 'list':
        return detachedOwners(call[1] as String);
      case 'finish':
        return finish(
          call[1] as String,
          call[2] as String,
          call[3] as String,
          (call[4] as List).cast<int>(),
          (call[5] as List).cast<int>(),
          (call[6] as List).cast<int>(),
        );
      case 'adopt':
        return adopt(call[1] as String, call[2] as String, me);
      case 'refs':
        return referencedHosts();
      case 'release':
        release(call[1] as String);
        return null;
      case 'add': // [add, family, kind, tag?, parent?] by the calling engine
        return add(
          me,
          call[1] as String,
          call[2] as String,
          tag: call[3] as String?,
          parent: call[4] as String?,
        );
      case 'tag':
        tag(call[1] as String, call[2] as String);
        return null;
      case 'claim':
        return claim(call[1] as String, me);
      case 'claimDone':
        claimDone(call[1] as String, call[2] as int);
        return null;
      case 'claimResult':
        return results[call[1] as String];
    }
    throw StateError('unknown ${call[0]}');
  }

  /// Serves remote [LedgerSource]s; [intercept] may answer a call itself (or drop the reply: return
  /// [dropReply]).
  ReceivePort serve({
    Object? Function(String me, List<Object?> call)? intercept,
    Duration Function(String me, List<Object?> call)? delay,
  }) {
    final port = ReceivePort();
    port.listen((m) async {
      final me = (m as List)[0] as String;
      final call = (m[1] as List).cast<Object?>();
      final reply = m[2] as SendPort;
      final wait = delay?.call(me, call) ?? Duration.zero;
      if (wait > Duration.zero) await Future<void>.delayed(wait);
      Object? r;
      try {
        r = intercept?.call(me, call);
        if (identical(r, dropReply)) return;
        r ??= handle(me, call);
        reply.send(['ok', r]);
      } catch (e) {
        reply.send(['error', '$e']);
      }
    });
    return port;
  }
}

/// Returned by an intercept: apply nothing more and never answer (a lost reply).
const dropReply = #dropReply;

/// The reclaim's native source over a [NativeLedger], here or in another isolate.
class LedgerSource
    implements ReceiptLeaseSource, ExchangeAdoptingSource, HostReferenceSource {
  LedgerSource.local(NativeLedger ledger, this.me)
    : _ask = ((call) async => ledger.handle(me, call));
  LedgerSource.remote(SendPort ledger, this.me)
    : _ask = ((call) async {
        final reply = ReceivePort();
        ledger.send([me, call, reply.sendPort]);
        final r = await reply.first as List;
        reply.close();
        if (r[0] == 'error') throw StateError(r[1] as String);
        return r[1];
      });

  final String me;
  final Future<Object?> Function(List<Object?> call) _ask;
  Future<Object?> ask(List<Object?> call) => _ask(call);

  @override
  Future<List<Map<String, Object?>>> detachedOwners(String family) async => [
    for (final r in await _ask(['list', family]) as List)
      Map<String, Object?>.from(r as Map),
  ];
  @override
  Future<int> releaseDetached(String owner, String family) =>
      throw UnsupportedError('receipt_required');
  @override
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedIds, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) async =>
      await _ask([
            'finish',
            owner,
            family,
            hostId,
            closedIds,
            closedWorkers,
            closedReservations,
          ])
          as int;
  @override
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  ) async =>
      Map<String, String>.from(await _ask(['adopt', owner, family]) as Map);
  @override
  Future<Map<String, Object?>> referencedHosts() async =>
      Map<String, Object?>.from(await _ask(['refs']) as Map);
}

/// Open DB files (db, -wal, -shm) under [dir] in this process.
List<String> openDbFiles(String dir) {
  if (Platform.isMacOS) { return OpenFdProbe.directory(dir); }
  final out = <String>[];
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false)) {
    try {
      final t = Link(e.path).targetSync();
      if (t.startsWith(dir) &&
          RegExp(r'\.db(-wal|-shm|-journal)?$').hasMatch(t)) {
        out.add(t);
      }
    } catch (_) {}
  }
  return out;
}

Future<bool> until(
  FutureOr<bool> Function() check, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (await check()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return await check();
}

/// Waits until the isolate behind [control] has ended (an exit listener; false on timeout).
Future<bool> ended(
  SendPort control, {
  Duration timeout = const Duration(seconds: 12),
}) async {
  final done = ReceivePort();
  try {
    Isolate(control).addOnExitListener(done.sendPort);
    // An isolate that is already gone sends nothing: a ping without answer tells that apart.
    final pong = ReceivePort();
    Isolate(control).ping(pong.sendPort, response: true);
    final alive = await pong.first.timeout(
      const Duration(milliseconds: 500),
      onTimeout: () => false,
    );
    pong.close();
    if (alive != true) return true;
    return await done.first
        .then((_) => true)
        .timeout(timeout, onTimeout: () => false);
  } finally {
    done.close();
  }
}

/// The reclaim's claims over a [NativeLedger] (DatabaseBridge semantics, with takeover).
class LedgerClaims implements ReclaimClaims {
  LedgerClaims(this._source);
  final LedgerSource _source;
  @override
  Future<ReclaimClaim?> acquire(String family) async {
    final c = await _source.ask(['claim', family]);
    if (c is! Map) return null;
    return ReclaimClaim(
      c['claimId'] as String,
      c['operationId'] as String,
      takeover: c['takeover'] == true,
    );
  }

  @override
  Future<void> release(ReclaimClaim claim, int released) =>
      _source.ask(['claimDone', claim.id, released]);

  Future<Map<String, Object?>?> result(String family) async {
    final r = await _source.ask(['claimResult', family]);
    return r is Map ? Map<String, Object?>.from(r) : null;
  }
}

/// Host only: a dead engine's DatabaseStorage scope is an OFD lock held by a file descriptor its isolate
/// opened; nothing closes it when that isolate ends. On Android that protection is a native lease, which the
/// reclaim hands over (adopt) or releases (finish) — modelled by [NativeLedger]. This closes those leftover
/// lock descriptors under [dir], standing in for that hand-over, so the reclaimer's own host scope can run.
int releaseDeadEngineHostLocks(String dir) {
  if (Platform.isMacOS) { return DarwinHostStorage.releaseDeadLegacyLocks(dir); }
  var n = 0;
  for (final e in Directory('/proc/self/fd').listSync(followLinks: false)) {
    try {
      final t = Link(e.path).targetSync();
      if (t.startsWith(dir) && t.endsWith('.file-storage-connection.lock')) {
        PosixIo.close(int.parse(e.path.split('/').last));
        n++;
      }
    } catch (_) {}
  }
  return n;
}

/// A proxy in front of the real exit observer that holds back the evidence hand-over ('prepare') for
/// [delay]. [held] lists what it held.
class ObserverProxy {
  ObserverProxy._(this._real, this._port, this.delay);
  final SendPort _real;
  final ReceivePort _port;
  final Duration delay;
  final held = <Object?>[];

  static Future<ObserverProxy> start(String anyPath, Duration delay) async {
    // The real observer exists once some owner helper was created: create one in its own isolate (the FFI
    // layer keeps one helper per isolate, and this one may already have a plain one).
    await Isolate.run(
      () => createDatabaseFactoryFfi(
        isolatePortServer: OwnerHelperPortServer('observer-warmup'),
      ).databaseExists(anyPath),
    );
    final real = IsolateNameServer.lookupPortByName(
      HelperExitObserver.portName,
    )!;
    final proxy = ObserverProxy._(real, ReceivePort(), delay);
    proxy._port.listen((m) {
      if (m is List && m.isNotEmpty && m[0] == 'prepare') {
        proxy.held.add(m[2]);
        Future<void>.delayed(delay, () => real.send(m));
      } else {
        real.send(m);
      }
    });
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    IsolateNameServer.registerPortWithName(
      proxy._port.sendPort,
      HelperExitObserver.portName,
    );
    return proxy;
  }

  void stop() {
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    IsolateNameServer.registerPortWithName(_real, HelperExitObserver.portName);
    _port.close();
  }
}
