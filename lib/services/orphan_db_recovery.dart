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

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show DatabaseFactory, SqfliteFfiIsolatePortServer;
// The helper protocol client of the pinned sqflite_common_ffi (2.4.3).
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/isolate.dart'
    show SqfliteIsolate, SrHelperSpawnObserver;
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;

import 'file_storage.dart';

/// Port-name prefix; the suffix is the engine's lease owner id (a random UUID). No path or account.
const sqliteHelperPortPrefix = 'sr.sqlite_helper.';

/// One SQLite helper per engine, as before ([lookupPort] is always null), but its request port is
/// published under this engine's owner id so a later engine can ask it to close what it left open.
class OwnerHelperPortServer
    implements SqfliteFfiIsolatePortServer, SrHelperSpawnObserver {
  OwnerHelperPortServer(this.owner);

  /// Before the first open (P6b): the helper is watched by the process-wide [HelperExitObserver], which
  /// outlives this engine's root, so its exit stays on record for a later reclaim. Both the watch and the
  /// helper's evidence port must be confirmed (P10 contract 1, Reviewer(sol) b24-62b8e296 P2): otherwise
  /// this throws and the helper's creation fails before anything is granted.
  @override
  Future<void> srHelperSpawned(Isolate helper, SendPort requestPort) =>
      _confirmWatched(helper, requestPort);

  /// P10c (Reviewer(sol) b24 재검수 50b3b8dc P2): the helper's creation started. Its port is published —
  /// [currentPort] and the owner's port name — only when [ready] succeeds, i.e. after the outside watch and
  /// the evidence port were confirmed. Every caller meanwhile awaits the same result ([ensureCurrent]); a
  /// failure fails them all (the next request creates a new helper).
  @override
  void srHelperCreating(Future<SendPort> ready) {
    _creations++;
    currentPort = null;
    final published = ready.then((port) {
      IsolateNameServer.removePortNameMapping(_name);
      IsolateNameServer.registerPortWithName(port, _name);
      currentPort = port;
      // P10 (contract 7): a reclaim that always runs when an engine starts, so what ended engines left is
      // consumed without waiting for a Busy.
      unawaited(OrphanDbRecovery.reclaimAtEngineStart());
      return port;
    });
    _creating = published;
    void settled() {
      if (identical(_creating, published)) _creating = null;
    }

    published.then((_) => settled(), onError: (Object _) => settled());
  }

  /// The owner helper's creation in flight (none when idle, ready or failed).
  static Future<SendPort>? _creating;

  /// Owner helper creations started in this isolate.
  static int _creations = 0;

  Future<void> _confirmWatched(Isolate helper, SendPort requestPort) async {
    final host =
        (await SqfliteIsolate(sendPort: requestPort)
                    .handle(const FfiMethodCall('srHost'))
                    .timeout(OrphanDbRecovery.step)
                as Map)['hostId']
            as String;
    if (!await HelperExitObserver.watch(
      host,
      helper,
      ownerName: _name,
      requestPort: requestPort,
    )) {
      throw StateError('helper_watch_refused');
    }
    // P10 (contract 6): the helper hands its closing evidence to the observer before it ends.
    final observer = IsolateNameServer.lookupPortByName(
      HelperExitObserver.portName,
    );
    if (observer == null) throw StateError('helper_observer_missing');
    final reply = ReceivePort();
    requestPort.send({'srEvidencePort': observer, 'reply': reply.sendPort});
    final set = await reply.first.timeout(
      OrphanDbRecovery.step,
      onTimeout: () => false,
    );
    reply.close();
    if (set != true) throw StateError('helper_evidence_port_unconfirmed');
  }

  final String owner;
  String get _name => '$sqliteHelperPortPrefix$owner';

  @override
  SendPort? lookupPort() => null;

  /// This engine's own helper port (B2-2: raw workers are registered and started there) — set only once
  /// that helper is ready (P10c); null while none exists, while it is being created, or after it failed.
  static SendPort? currentPort;

  /// This engine's ready helper port. While a creation is in flight every caller awaits that same creation;
  /// otherwise a request through [factory] creates the helper (the first ordinary open may come before
  /// anything else used it, Reviewer(sol) b24-62b8e296 P2). Throws when the owner helper's creation failed —
  /// at any step, before or inside the observer callback — so no guard is issued without its helper. Null
  /// only when no owner helper creation happened for the request: [factory] is not served by an owner helper
  /// (host factories), and such a guard stays plain, as before. (The FFI layer keeps one helper per isolate,
  /// so this state is that isolate's — the installed factory's — helper.)
  static Future<SendPort?> ensureCurrent(
    DatabaseFactory factory,
    String path,
  ) => ensureCurrentWith(() => factory, path);

  /// [ensureCurrent] with the factory looked up only when a helper must be created (the global factory
  /// getter throws where none is installed: then no owner creation happens and the answer is null).
  static Future<SendPort?> ensureCurrentWith(
    DatabaseFactory Function() factory,
    String path,
  ) {
    if (currentPort != null) return Future.value(currentPort);
    final inFlight = _creating;
    if (inFlight != null) return inFlight;
    // Callers that arrive before the creation registered itself share this one attempt and its result.
    return _ensuring ??= _ensure(factory, path).whenComplete(() {
      _ensuring = null;
    });
  }

  static Future<SendPort?>? _ensuring;

  static Future<SendPort?> _ensure(
    DatabaseFactory Function() factory,
    String path,
  ) async {
    final before = _creations;
    Object? error;
    try {
      await factory().databaseExists(path);
    } catch (e) {
      error = e;
    }
    if (_creations == before) return currentPort; // not an owner helper factory
    final again = _creating;
    if (again != null) return await again;
    if (currentPort != null) return currentPort;
    throw StateError('helper_bootstrap_failed: $error');
  }

  /// The created helper's port, held back until it is ready ([srHelperCreating]).
  @override
  bool registerPort(SendPort sendPort) => true;

  @override
  bool unregisterPort() => IsolateNameServer.removePortNameMapping(_name);
}

/// B2-1 (Astra 구현 방식 결정 2, Reviewer(sol) b21-c97b3db0 P2): one observer isolate per process records
/// the real exit of every SQLite helper registered with it. It is not tied to any engine's root (a destroyed
/// engine's spawned isolates live on, as the helper itself does), so a helper's exit observed after its
/// engine and even after the reclaiming caller are gone can still be looked up. Only an observed exit counts:
/// a dead port, a kill request or a timeout is never evidence. If the observer itself is gone, nothing is on
/// record and the leases stay held.
class HelperExitObserver {
  static const portName = 'sr.helper_exit_observer';

  /// Watches helper [host] through [helper]'s control port. True once the exit listener is installed
  /// (confirmed by a ping on the same control channel, so the helper was alive and is now watched).
  ///
  /// With [ownerName] and [requestPort], the observer also removes that port-name registration when the
  /// helper's exit is recorded and the name still points to that helper (P9: a retired helper leaves no name).
  static Future<bool> watch(
    String host,
    Isolate helper, {
    String? ownerName,
    SendPort? requestPort,
  }) async {
    final port = await _observer();
    if (port == null) return false;
    final reply = ReceivePort();
    try {
      port.send([
        'watch',
        host,
        helper.controlPort,
        reply.sendPort,
        ownerName,
        requestPort,
      ]);
      return await reply.first.timeout(
            OrphanDbRecovery.step,
            onTimeout: () => false,
          ) ==
          true;
    } finally {
      reply.close();
    }
  }

  /// 'exited' (observed), 'watching' (alive when last seen) or 'unknown' (never registered, observer gone).
  static Future<String> state(String host) async {
    final port = IsolateNameServer.lookupPortByName(portName);
    if (port == null) return 'unknown';
    final reply = ReceivePort();
    try {
      port.send(['state', host, reply.sendPort]);
      final r = await reply.first.timeout(
        OrphanDbRecovery.step,
        onTimeout: () => 'unknown',
      );
      return r is String ? r : 'unknown';
    } finally {
      reply.close();
    }
  }

  /// P10: what the observer holds for [host]: `{exited, prepared}` — prepared is the evidence the helper
  /// handed over before it ended (closed handles, reservation and worker states), or null.
  static Future<Map<String, Object?>> record(String host) async {
    final port = IsolateNameServer.lookupPortByName(portName);
    if (port == null) return const {'exited': false};
    final reply = ReceivePort();
    try {
      port.send(['record', host, reply.sendPort]);
      final r = await reply.first.timeout(
        OrphanDbRecovery.step,
        onTimeout: () => null,
      );
      return r is Map ? Map<String, Object?>.from(r) : const {'exited': false};
    } finally {
      reply.close();
    }
  }

  /// Hosts whose exit is on record.
  static Future<Set<String>> exitedHosts() async {
    final port = IsolateNameServer.lookupPortByName(portName);
    if (port == null) return const {};
    final reply = ReceivePort();
    try {
      port.send(['exitedHosts', reply.sendPort]);
      final r = await reply.first.timeout(
        OrphanDbRecovery.step,
        onTimeout: () => const <String>[],
      );
      return {for (final h in r as List) '$h'};
    } finally {
      reply.close();
    }
  }

  /// P10 (contract 7): drops the records of these exited hosts (the caller established that nothing needs
  /// them, see OrphanDbRecovery._forgetUnreferenced). Watching hosts stay. Returns how many were dropped.
  static Future<int> forgetExited(Set<String> hosts) async {
    final port = IsolateNameServer.lookupPortByName(portName);
    if (port == null) return 0;
    final reply = ReceivePort();
    try {
      port.send(['forgetExited', hosts.toList(), reply.sendPort]);
      final r = await reply.first.timeout(
        OrphanDbRecovery.step,
        onTimeout: () => 0,
      );
      return r is int ? r : 0;
    } finally {
      reply.close();
    }
  }

  /// Diagnostics/tests: `{watching, exited, prepared}` counts.
  static Future<Map<String, int>> counts() async {
    final port = IsolateNameServer.lookupPortByName(portName);
    if (port == null) return const {};
    final reply = ReceivePort();
    try {
      port.send(['counts', reply.sendPort]);
      final r = await reply.first.timeout(
        OrphanDbRecovery.step,
        onTimeout: () => null,
      );
      return r is Map ? Map<String, int>.from(r) : const {};
    } finally {
      reply.close();
    }
  }

  static Future<SendPort?> _observer() async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final existing = IsolateNameServer.lookupPortByName(portName);
      if (existing != null) {
        if (await _alive(existing)) return existing;
        // A registration left by an observer that is gone: its records are gone too.
        IsolateNameServer.removePortNameMapping(portName);
      }
      final ready = ReceivePort();
      try {
        await Isolate.spawn(
          _observerMain,
          ready.sendPort,
          debugName: 'SrHelperExitObserver',
        );
        await ready.first.timeout(OrphanDbRecovery.step);
      } catch (_) {
      } finally {
        ready.close();
      }
    }
    return IsolateNameServer.lookupPortByName(portName);
  }

  static Future<bool> _alive(SendPort port) async {
    final reply = ReceivePort();
    try {
      port.send(['ping', reply.sendPort]);
      return await reply.first.timeout(
            OrphanDbRecovery.step,
            onTimeout: () => false,
          ) ==
          true;
    } finally {
      reply.close();
    }
  }
}

/// The observer isolate. Registers itself (atomically; a second one quits) and keeps the exit record.
void _observerMain(SendPort ready) {
  final requests = ReceivePort(), exits = ReceivePort();
  if (!IsolateNameServer.registerPortWithName(
    requests.sendPort,
    HelperExitObserver.portName,
  )) {
    requests.close();
    exits.close();
    ready.send(false); // another observer won; the caller uses that one
    return;
  }
  final watching = <String>{}, exited = <String>{};
  final names = <String, (String, SendPort)>{};
  final prepared = <String, Object?>{};
  exits.listen((host) {
    if (host is String) {
      watching.remove(host);
      exited.add(host);
      final n = names.remove(host);
      if (n != null && IsolateNameServer.lookupPortByName(n.$1) == n.$2) {
        IsolateNameServer.removePortNameMapping(n.$1);
      }
    }
  });
  requests.listen((m) async {
    if (m is! List || m.isEmpty) return;
    switch (m[0]) {
      case 'watch':
        final host = m[1] as String, reply = m[3] as SendPort;
        if (m.length > 5 && m[4] is String && m[5] is SendPort) {
          names[host] = (m[4] as String, m[5] as SendPort);
        }
        final helper = Isolate(m[2] as SendPort);
        helper.addOnExitListener(exits.sendPort, response: host);
        // Control messages are handled in order: the ping answer means the listener is installed.
        final pong = ReceivePort();
        helper.ping(pong.sendPort, response: true, priority: Isolate.immediate);
        final alive = await pong.first.timeout(
          OrphanDbRecovery.step,
          onTimeout: () => false,
        );
        pong.close();
        if (alive == true && !exited.contains(host)) watching.add(host);
        reply.send(alive == true);
      case 'state':
        final host = m[1] as String;
        (m[2] as SendPort).send(
          exited.contains(host)
              ? 'exited'
              : watching.contains(host)
              ? 'watching'
              : 'unknown',
        );
      case 'prepare':
        // P10: the helper's closing evidence, kept apart from its actual exit (both are needed).
        prepared[m[1] as String] = m[2];
        (m[3] as SendPort).send(true);
      case 'record':
        final host = m[1] as String;
        (m[2] as SendPort).send({
          'exited': exited.contains(host),
          'prepared': prepared[host],
        });
      case 'exitedHosts':
        (m[1] as SendPort).send(exited.toList());
      case 'forgetExited':
        final only = (m[1] as List).cast<String>().toSet();
        final drop = [
          for (final h in exited)
            if (only.contains(h)) h,
        ];
        for (final h in drop) {
          exited.remove(h);
          prepared.remove(h);
          names.remove(h);
        }
        (m[2] as SendPort).send(drop.length);
      case 'counts':
        (m[1] as SendPort).send({
          'watching': watching.length,
          'exited': exited.length,
          'prepared': prepared.length,
        });
      case 'ping':
        (m[1] as SendPort).send(true);
    }
  });
  ready.send(true);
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
  /// [closedIds]: SQLite handles the helper closed; [closedWorkers]: raw workers it reports
  /// closed / exited / cancelled (B2-2).
  Future<int> finish(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedIds, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  });
}

/// ENGINE-ORPHAN 3.4: a source that releases a detached owner's bootstrap/recovery body records on helper
/// body-scope evidence (quiescent settle or observed helper exit). Kept apart from [ReceiptLeaseSource]
/// so open-reservation receipts can never release them.
abstract class ScopeReceiptSource {
  Future<int> finishScopes(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedScopes,
  );
}

/// B2-3: a source that can hand a dead owner's exchange over (after its borrowed handles are proven
/// closed) instead of releasing it. Optional: without it a dead exchange stays held.
abstract class ExchangeAdoptingSource {
  /// `{drain, exchange}` tokens now owned by this engine, or a thrown refusal.
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  );
}

/// Reviewer(sol) b24-62b8e296 P2: native's own view of what still names a helper host, the only proof that
/// an exited helper's evidence is no longer needed.
abstract class HostReferenceSource {
  /// `{hosts: [...], detaching: n, claims: n}`: hosts any lease names (every owner, attached or not), engines
  /// still waiting at their file-queue barrier, reclaim claims running.
  Future<Map<String, Object?>> referencedHosts();
}

class _NativeOrphanLeaseSource
    implements
        ReceiptLeaseSource,
        ExchangeAdoptingSource,
        HostReferenceSource,
        ScopeReceiptSource {
  const _NativeOrphanLeaseSource();
  @override
  Future<int> finishScopes(
    ReclaimClaim claim,
    String owner,
    String family,
    String hostId,
    List<int> closedScopes,
  ) => DatabaseStorage.reclaimFinish(
    claimId: claim.id,
    owner: owner,
    path: family,
    hostId: hostId,
    closedIds: const [],
    closedScopes: closedScopes,
  );
  @override
  Future<Map<String, Object?>> referencedHosts() =>
      DatabaseStorage.referencedHosts();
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
    List<int> closedIds, {
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
  }) => DatabaseStorage.reclaimFinish(
    claimId: claim.id,
    owner: owner,
    path: family,
    hostId: hostId,
    closedIds: closedIds,
    closedWorkers: closedWorkers,
    closedReservations: closedReservations,
  );

  @override
  Future<Map<String, String>> adopt(
    ReclaimClaim claim,
    String owner,
    String family,
  ) => DatabaseStorage.exchangeAdopt(
    claimId: claim.id,
    owner: owner,
    path: family,
  );
}

class ReclaimClaim {
  const ReclaimClaim(this.id, this.operationId, {this.takeover = false});
  final String id;

  /// Same across a takeover, so the helper answers a repeated close with the stored receipt.
  final String operationId;

  /// The claim was inherited from a claimant that died before finishing (native sets it; diagnostic only:
  /// a claim acquired after waiting always runs the reclaim, inherited or not).
  final bool takeover;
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
    return ReclaimClaim(
      c['claimId'] as String,
      c['operationId'] as String,
      takeover: c['takeover'] == true,
    );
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
    if (released >= 0) {
      // Each finished round leaves a name (process-wide, outlives this isolate): round n, and whether it
      // released anything.
      final family = claim.id;
      final n = _rounds(family) + 1;
      final mark = ReceivePort()..close();
      IsolateNameServer.registerPortWithName(mark.sendPort, _round(family, n));
      if (released > 0) {
        IsolateNameServer.registerPortWithName(
          mark.sendPort,
          '${_round(family, n)}.released',
        );
      }
    }
    IsolateNameServer.removePortNameMapping(_name(claim.id));
    _ports.remove(claim.id)?.close();
  }

  static String _round(String family, int n) =>
      'sr.orphan_reclaim_round.${family.hashCode}.$n';

  static int _rounds(String family) {
    var n = 0;
    while (IsolateNameServer.lookupPortByName(_round(family, n + 1)) != null) {
      n++;
    }
    return n;
  }

  /// The family's last finished round in this process, or null if none.
  static Map<String, Object?>? result(String family) {
    final n = _rounds(family);
    if (n == 0) return null;
    bool released(int i) =>
        IsolateNameServer.lookupPortByName('${_round(family, i)}.released') !=
        null;
    var total = 0;
    for (var i = 1; i <= n; i++) {
      if (released(i)) total++;
    }
    return {
      'operationId': 'round-$n',
      'revision': n,
      'released': released(n) ? 1 : 0,
      'releasedTotal': total,
    };
  }
}

class OrphanDbRecovery {
  static OrphanLeaseSource source = const _NativeOrphanLeaseSource();

  /// B2-3: recovers a handed-over exchange record inside the adopted scope (LocalDatabaseExchange.recover;
  /// injected by the app — this file does not depend on the personal DB service).
  static Future<void> Function(String family)? recoverExchange;

  /// B2-3: runs [body] in the adopted scope (DatabaseStorage.withAdoptedExchange; replaceable in tests).
  @visibleForTesting
  static Future<void> Function(
    String family,
    Map<String, String> tokens,
    Future<void> Function() body,
  )
  runAdopted = (family, tokens, body) => DatabaseStorage.withAdoptedExchange(
    family,
    tokens['drain']!,
    tokens['exchange']!,
    body,
  );

  /// B2-3: releases what is left of an adopted scope that already ended (DatabaseStorage.finishAdoptedExchange;
  /// replaceable in tests). False when that scope has not ended and must be run again.
  @visibleForTesting
  static Future<bool> Function(String family, Map<String, String> tokens)
  finishAdopted = (family, tokens) => DatabaseStorage.finishAdoptedExchange(
    family,
    tokens['drain']!,
    tokens['exchange']!,
  );

  /// Separate iOS adapter setup; Android and host default selection is unchanged.
  static void configureDarwinCoordinator() {
    if (!Platform.isIOS) throw UnsupportedError('darwin_coordinator');
    claims = const _NativeClaims();
    familyResult = DatabaseStorage.reclaimResult;
  }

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
    // This engine already holds the family's handed-over exchange: retry its recovery, nothing else.
    if (_held.containsKey(family)) return _retryHeld(family);
    // Snapshot the family result BEFORE asking for the claim (Reviewer(sol) fd01b2d3 P2): a holder that
    // finishes between our Busy and a later lookup must count as "finished while we waited".
    final before = await _familyResult(family);
    var claim = await claims.acquire(family);
    if (claim == null) {
      final until = DateTime.now().add(claimWait);
      while (claim == null && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        claim = await claims.acquire(family);
      }
      if (claim == null) return false;
      // The caller we waited for finished this family (a newer result revision than our snapshot): its
      // result answers us. An inherited claim (that caller died mid-way) or an unknown outcome is not
      // finished: run the reclaim with it — same operation id, so the helper answers with its stored
      // receipt (never close an inherited operation with 0).
      final after = await _familyResult(family);
      if (!claim.takeover && after != null && _newer(after, before)) {
        try {
          await claims.release(claim, noRun); // keeps that caller's result
        } catch (_) {}
        // Anything released since our snapshot (the running total only grows) is worth one retry.
        return _total(after) > (before == null ? 0 : _total(before));
      }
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

  /// A family result's revision (native counts up on every finished run; older maps: `at`).
  static Object? _revision(Map<String, Object?> r) => r['revision'] ?? r['at'];

  /// Tokens released by this family's runs so far (only grows; older maps: the last run's count).
  static num _total(Map<String, Object?> r) =>
      (r['releasedTotal'] ?? r['released'] ?? 0) as num;

  static bool _newer(Map<String, Object?> after, Map<String, Object?>? before) {
    if (before == null) return true;
    final a = _revision(after), b = _revision(before);
    if (a is num && b is num) return a > b;
    return a != b || after['operationId'] != before['operationId'];
  }

  /// P10 (contract 7): the personal families to reclaim when an engine starts (set by the app).
  static Future<List<String>> Function()? startupFamilies;

  /// P10 (contract 7): a reclaim that always runs when an engine starts — not only on a Busy — so what
  /// ended engines left (handles their helpers already closed, reservations, finished workers) is returned
  /// with the exit evidence at the next start. Then the observer drops the records no lease needs any more.
  static Future<void> reclaimAtEngineStart() async {
    final families = startupFamilies;
    if (families == null) return;
    try {
      final paths = await families();
      for (final f in paths) {
        await reclaim(f);
      }
      await _forgetUnreferenced(paths);
    } catch (_) {}
  }

  /// Hosts a reclaim of this process finished a receipt for, with that host's owner.
  static final Map<String, String> _finishedHosts = {};

  /// Drops exit records nothing can need any more (Reviewer(sol) b24-62b8e296 P2). Only hosts already exited
  /// before native is asked: their engine's detach was marked before its root (and so its helper) ended, so
  /// native either counts it as waiting at its file-queue barrier or has applied every call it queued.
  /// Native ([HostReferenceSource]) decides: nothing is dropped while an engine waits at its barrier or a
  /// claim runs, and never a host any lease names (any owner, attached or detached). A source that cannot
  /// say drops only hosts whose owner a reclaim here finished and that is no longer listed — an owner
  /// missing from the detached list (still attached at its barrier) is never proof that nothing names it.
  static Future<int> _forgetUnreferenced(List<String> paths) async {
    final exited = await HelperExitObserver.exitedHosts();
    if (exited.isEmpty) return 0;
    final drop = <String>{};
    final src = source;
    if (src is HostReferenceSource) {
      final refs = await (src as HostReferenceSource).referencedHosts();
      if ((refs['detaching'] as num? ?? 1) != 0) return 0;
      if ((refs['claims'] as num? ?? 1) != 0) return 0;
      final named = {for (final h in refs['hosts'] as List? ?? const []) '$h'};
      drop.addAll(exited.where((h) => !named.contains(h)));
    } else {
      final listed = <String>{}, named = <String>{};
      for (final f in paths) {
        for (final row in await src.detachedOwners(f)) {
          listed.add('${row['owner']}');
          for (final key in ['handles', 'reservations', 'workers']) {
            final list = row[key];
            if (list is! List) continue;
            for (final e in list) {
              if (e is Map && e['host'] is String) {
                named.add(e['host'] as String);
              }
            }
          }
        }
      }
      drop.addAll(
        exited.where(
          (h) =>
              _finishedHosts.containsKey(h) &&
              !listed.contains(_finishedHosts[h]) &&
              !named.contains(h),
        ),
      );
    }
    if (drop.isEmpty) return 0;
    final n = await HelperExitObserver.forgetExited(drop);
    _finishedHosts.removeWhere((h, _) => drop.contains(h));
    return n;
  }

  /// Released count for a claim that ran nothing: the family's previous result stays.
  static const noRun = -1;

  /// The family's last finished reclaim (`{operationId, released, revision, releasedTotal}`; native keeps it,
  /// host keeps IsolateNameServer round names); null where unknown.
  @visibleForTesting
  static Future<Map<String, Object?>?> Function(String family) familyResult =
      (family) async => Platform.isAndroid
      ? DatabaseStorage.reclaimResult(family)
      : _NameServerClaims.result(family);

  static Future<Map<String, Object?>?> _familyResult(String family) async {
    try {
      return await familyResult(family);
    } catch (_) {
      return null;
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
      final workers = row['workers'] ?? const [];
      final reservations = row['reservations'] ?? const [];
      final exchange = row['exchange'] == true;
      final drainOnly = row['drainOnly'] == true;
      // ENGINE-ORPHAN 3.3/3.4: a bootstrap/recovery body record ends only on its helper body scope's
      // quiescence or the helper's observed exit; its open reservation's disposition is never evidence.
      final scopes = row['scopes'] ?? const [];
      if (owner is String && scopes is List && scopes.isNotEmpty) {
        final scopeSource = source is ScopeReceiptSource
            ? source as ScopeReceiptSource
            : null;
        if (scopeSource != null) {
          releasedTokens += await _settleScopes(
            scopeSource,
            claim,
            owner,
            family,
            scopes,
          );
        }
      }
      if (owner is! String ||
          handles is! List ||
          workers is! List ||
          reservations is! List ||
          (handles.isEmpty &&
              workers.isEmpty &&
              reservations.isEmpty &&
              !exchange &&
              !drainOnly)) {
        skipped++; // nothing a helper tracks: e.g. only an unmanaged activity guard proves nothing
        continue;
      }
      // An all-or-nothing source may release only a fully provable owner.
      if (receiptSource == null &&
          (row['provable'] != true || (row['activity'] ?? 0) != 0)) {
        skipped++;
        continue;
      }
      // Observed exits first, per host, whatever the owner's current helper does (Reviewer(sol) fd01b2d3
      // P2): one owner can have handles on several helpers (a new helper after the first one ended). A
      // helper's exit proves its own handles and open reservations; a raw worker it spawned is a separate
      // isolate (B2-2) and is not covered.
      final (
        exitReleased,
        exitClosed,
        exitedHosts,
        provenWorkers,
      ) = await _byObservedExit(
        receiptSource,
        claim,
        owner,
        family,
        handles,
        reservations,
        workers,
      );
      releasedTokens += exitReleased;
      closedHandles += exitClosed;
      var ownerReleased = exitReleased;
      var finishedHere = exitedHosts.isNotEmpty;
      var kept = false;
      bool onExited(Object? e) => e is Map && exitedHosts.contains(e['host']);
      final live = [
        for (final h in handles)
          if (!onExited(h)) h,
      ];
      final liveReservations = [
        for (final r in reservations)
          if (!onExited(r)) r,
      ];
      final liveWorkers = [
        for (final w in workers)
          if (!(w is Map && provenWorkers.contains('${w['host']}:${w['id']}')))
            w,
      ];
      var silent = false;
      if (live.isNotEmpty ||
          liveWorkers.isNotEmpty ||
          liveReservations.isNotEmpty) {
        final port = lookupHelper(owner);
        final helper = port == null ? null : SqfliteIsolate(sendPort: port);
        if (helper == null || !await helper.ping(timeout: step)) {
          silent = true;
          kept =
              true; // no answering helper and no recorded exit for these hosts or workers
        } else {
          try {
            final host =
                (await helper
                            .handle(const FfiMethodCall('srHost'))
                            .timeout(step)
                        as Map)['hostId']
                    as String;
            // What is listed for another helper (another host id) is not this helper's.
            final ids = <int>[
              for (final h in live)
                if (h is int)
                  h
                else if (h is Map && h['host'] == host)
                  h['id'] as int,
            ];
            final workerIds = <int>[
              for (final w in liveWorkers)
                if (w is Map && w['host'] == host) w['id'] as int,
            ];
            final reservationIds = <int>[
              for (final r in liveReservations)
                if (r is Map && r['host'] == host) r['id'] as int,
            ];
            if (ids.length < live.length ||
                workerIds.length < liveWorkers.length ||
                reservationIds.length < liveReservations.length) {
              kept =
                  true; // neither answering here nor recorded as exited: stays held
            }
            if (ids.isNotEmpty ||
                workerIds.isNotEmpty ||
                reservationIds.isNotEmpty) {
              // Opens in flight and the ordinary-open guard (B2-3): settle each reservation on its helper
              // (a reserved one is cancelled, so a late open is refused; an opened one names its handle,
              // which joins the close).
              final closedReservations = <int>[];
              final reservationHandles = <int, int>{};
              if (reservationIds.isNotEmpty) {
                final settled =
                    await helper
                            .handle(
                              FfiMethodCall('srSettleOpens', {
                                'reservations': reservationIds,
                              }),
                            )
                            .timeout(closeStep)
                        as Map;
                if (settled['hostId'] == host) {
                  final st = settled['status'] as Map;
                  for (final id in reservationIds) {
                    final e = st['$id'] as Map?;
                    switch (e?['state']) {
                      case 'cancelled' || 'failed' || 'reused':
                        closedReservations.add(id);
                      case 'opened':
                        reservationHandles[id] = e!['dbId'] as int;
                        if (!ids.contains(e['dbId'])) ids.add(e['dbId'] as int);
                    }
                  }
                }
              }
              // Raw workers (B2-2): a registered one is cancelled (a late start is refused); a running one
              // keeps its protection until it reports its own close or its exit is observed.
              final closedWorkers = <int>[];
              if (workerIds.isNotEmpty) {
                final settled =
                    await helper
                            .handle(
                              FfiMethodCall('srRawSettle', {
                                'workerIds': workerIds,
                              }),
                            )
                            .timeout(step)
                        as Map;
                if (settled['hostId'] == host) {
                  final st = settled['status'] as Map;
                  for (final id in workerIds) {
                    if (const {
                      'closed',
                      'exited',
                      'cancelled',
                    }.contains(st['$id'])) {
                      closedWorkers.add(id);
                    }
                  }
                }
              }
              final receipt = ids.isEmpty
                  ? <String, Object?>{'hostId': host, 'status': const {}}
                  : await helper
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
                kept = true;
              } else {
                final status = receipt['status'] as Map;
                final closed = [
                  for (final id in ids)
                    if (status['$id'] == 'closed' ||
                        status['$id'] == 'closed_before')
                      id,
                ];
                closedHandles += closed.length;
                reservationHandles.forEach((rid, dbId) {
                  if (closed.contains(dbId)) closedReservations.add(rid);
                });
                final released = receiptSource != null
                    ? await receiptSource.finish(
                        claim,
                        owner,
                        family,
                        host,
                        closed,
                        closedWorkers: closedWorkers,
                        closedReservations: closedReservations,
                      )
                    : (closed.length == ids.length &&
                              workerIds.isEmpty &&
                              reservationIds.isEmpty &&
                              !kept
                          ? await source.releaseDetached(owner, family)
                          : 0);
                finishedHere = true;
                if (receiptSource != null) _finishedHosts[host] = owner;
                releasedTokens += released;
                ownerReleased += released;
                if (closed.length < ids.length ||
                    closedWorkers.length < workerIds.length ||
                    closedReservations.length < reservationIds.length) {
                  kept = true;
                }
              }
            }
          } catch (_) {
            // No receipt (timeout, lost reply, refused): nothing is released; the same operation id
            // asks the helper again on the next attempt and gets the stored receipt.
            silent = true;
            kept = true;
          }
        }
        // The helper may have just ended (it cleans itself up once its engine is gone, B2-4): its exit is
        // recorded a moment later. Wait for that briefly and continue on the exit evidence, instead of
        // answering "nothing reclaimed" for resources that are already closed.
        // Only hosts the exit pass above did not already settle (an exited host's unproven worker stays held).
        bool unsettled(Object? e) =>
            e is Map && !exitedHosts.contains(e['host']);
        final pendingWorkers = liveWorkers.where(unsettled).toList();
        if (kept &&
            silent &&
            receiptSource != null &&
            (live.isNotEmpty ||
                liveReservations.isNotEmpty ||
                pendingWorkers.isNotEmpty)) {
          final until = DateTime.now().add(step);
          while (DateTime.now().isBefore(until)) {
            final (
              late,
              lateClosed,
              lateHosts,
              lateWorkers,
            ) = await _byObservedExit(
              receiptSource,
              claim,
              owner,
              family,
              live,
              liveReservations,
              pendingWorkers,
            );
            if (lateHosts.isNotEmpty) {
              releasedTokens += late;
              closedHandles += lateClosed;
              ownerReleased += late;
              finishedHere = true;
              bool stillLive(Object? e) =>
                  e is Map && !lateHosts.contains(e['host']);
              kept =
                  live.any(stillLive) ||
                  liveReservations.any(stillLive) ||
                  liveWorkers.any(
                    (w) =>
                        w is Map &&
                        !lateWorkers.contains('${w['host']}:${w['id']}'),
                  );
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        }
      }
      // A drain that never reached its exchange is released by any finish of this owner (B2-3: no file work
      // started; the owner is detached only after its file queue drained). Make sure one is sent.
      if ((drainOnly || exchange) && !finishedHere && receiptSource != null) {
        try {
          final released = await receiptSource.finish(
            claim,
            owner,
            family,
            '',
            const [],
          );
          releasedTokens += released;
          ownerReleased += released;
        } catch (_) {
          kept = true;
        }
      }
      // A dead exchange whose borrowed handles are now all proven closed: hand it over (never release it)
      // and recover its exchange record in that protected scope (B2-3, Astra 4.5).
      if (exchange) {
        final adopted = await _adoptExchange(claim, owner, family);
        releasedTokens += adopted;
        ownerReleased += adopted;
        if (adopted == 0) kept = true;
      }
      if (ownerReleased > 0) closedOwners++;
      if (kept || ownerReleased == 0) skipped++;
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

  /// A dead exchange whose borrowed handles are proven closed (released by finish): take it over (never
  /// release it), recover its exchange record in that protected scope, then end the scope normally.
  /// Returns the two scope tokens handed back, or 0 when not all is proven or recovery was refused (the
  /// protection — or the record — stays).
  static Future<int> _adoptExchange(
    ReclaimClaim claim,
    String owner,
    String family,
  ) async {
    final adopting = source is ExchangeAdoptingSource
        ? source as ExchangeAdoptingSource
        : null;
    final recover = recoverExchange;
    if (adopting == null || recover == null) return 0;
    final Map<String, String> tokens;
    try {
      tokens = await adopting.adopt(claim, owner, family);
    } catch (_) {
      return 0; // not all proven: the dead owner keeps its protection
    }
    // The handed-over scope stays open until the record is recovered (Reviewer(sol) b23-0dcb5821 P1). A
    // refused or failed recovery keeps it open — ordinary admission stays blocked — and the next reclaim of
    // this family retries under the same protection ([_retryHeld]). Success is reported only once the whole
    // scope ended, its drain/exchange released (Reviewer(sol) c781de7c P2): the caller's one retry then
    // meets normal admission.
    final held = _HeldRecovery(tokens);
    final first = held.attempt;
    _runHeld(family, held, recover);
    return await first.future ? 2 : 0;
  }

  /// Runs (or re-runs) the handed-over scope: recovery attempts inside it; [held]'s attempt completes true
  /// only after the scope ended and released its leases. A failure of that release keeps the scope state:
  /// the next retry releases only what is left ([finishAdopted]), or runs the scope again with the same
  /// tokens when it had not ended.
  static void _runHeld(
    String family,
    _HeldRecovery held,
    Future<void> Function(String) recover,
  ) {
    held.waitingInside = false;
    unawaited(
      runAdopted(family, held.tokens, () async {
        while (true) {
          try {
            await recover(family);
            return;
          } catch (_) {
            _emit(
              'exchange_recovery_held',
              owners: 1,
              handles: 0,
              skipped: 1,
              ms: 0,
            );
            held.retry = Completer<void>();
            held.waitingInside = true;
            _held[family] = held;
            if (!held.attempt.isCompleted) held.attempt.complete(false);
            await held.retry.future;
            held.waitingInside = false;
          }
        }
      }).then(
        (_) {
          _held.remove(family);
          if (!held.attempt.isCompleted) held.attempt.complete(true);
        },
        onError: (Object _) {
          // The scope could not end cleanly (e.g. its release failed): keep it for a re-run.
          held.waitingInside = false;
          _held[family] = held;
          if (!held.attempt.isCompleted) held.attempt.complete(false);
        },
      ),
    );
  }

  /// Exchange scopes this engine took over whose record is not recovered yet (kept open, admission blocked).
  static final Map<String, _HeldRecovery> _held = {};

  /// Retries a held scope; true once it ended — record recovered and leases released (admission resumes).
  /// A scope that already ended and only failed to release a lease is finished by releasing what is left
  /// (Reviewer(sol) b24-62b8e296 P2): its exchange token may already be gone, so the recovery is not run
  /// again under it.
  static Future<bool> _retryHeld(String family) async {
    final h = _held.remove(family)!;
    h.attempt = Completer<bool>();
    if (h.waitingInside) {
      h.retry.complete();
      return h.attempt.future;
    }
    try {
      if (await finishAdopted(family, h.tokens)) return true;
    } catch (_) {
      // A release failed again: keep what is left for the next retry.
      _held[family] = h;
      return false;
    }
    final recover = recoverExchange;
    if (recover == null) {
      _held[family] = h;
      return false;
    }
    _runHeld(family, h, recover);
    return h.attempt.future;
  }

  /// ENGINE-ORPHAN 3.4: per helper host, a bootstrap/recovery body scope is released only when (a) the
  /// helper's exit was observed (no SQL of any scope can still run; its handles closed with it), or (b) the
  /// owner's live helper — the same host — sealed the scope and reported it `quiescent` (P11
  /// `srSettleScope`; it rolls back only the scope's own uncommitted transaction). `busy`/`unknown`, a
  /// silent helper or another host release nothing; the same claim tries again on the next event.
  static Future<int> _settleScopes(
    ScopeReceiptSource receipts,
    ReclaimClaim claim,
    String owner,
    String family,
    List scopes,
  ) async {
    final byHost = <String, List<int>>{};
    for (final e in scopes) {
      if (e is Map && e['host'] is String && e['id'] is int) {
        byHost.putIfAbsent(e['host'] as String, () => []).add(e['id'] as int);
      }
    }
    var released = 0;
    for (final MapEntry(key: host, value: rids) in byHost.entries) {
      var closed = const <int>[];
      try {
        final record = await HelperExitObserver.record(host);
        if (record['exited'] == true) {
          closed = rids;
        } else {
          final port = lookupHelper(owner);
          final helper = port == null ? null : SqfliteIsolate(sendPort: port);
          if (helper != null && await helper.ping(timeout: step)) {
            final me =
                await helper.handle(const FfiMethodCall('srHost')).timeout(step)
                    as Map;
            if (me['hostId'] == host) {
              final settled =
                  await helper
                          .handle(
                            FfiMethodCall('srSettleScope', {'scopes': rids}),
                          )
                          .timeout(closeStep)
                      as Map;
              if (settled['hostId'] == host) {
                final st = settled['status'] as Map;
                closed = [
                  for (final r in rids)
                    if (st['$r'] == 'quiescent') r,
                ];
                final busy = [
                  for (final r in rids)
                    if (st['$r'] == 'busy') r,
                ];
                if (busy.isNotEmpty) {
                  _rerunWhenFamilyIdle(helper, host, owner, family, busy.first);
                }
              }
            }
          }
        }
        if (closed.isNotEmpty) {
          released += await receipts.finishScopes(
            claim,
            owner,
            family,
            host,
            closed,
          );
        }
      } catch (error) {
        // No evidence (timeout, lost reply, refused): nothing is released and the same claim retries later.
        // The failure is still recorded by its closed kind (review P3-1) — never its message, path or ids.
        final kind = ScopeSettleFailure.of(error);
        scopeSettleFailures[kind] = (scopeSettleFailures[kind] ?? 0) + 1;
        debugPrint('SR_RECLAIM scope_settle_failed (${kind.name})');
      }
    }
    return released;
  }

  /// owner|family → the token of the ONE pending idle wait (review round-2 P3-B: a nested reclaim may register
  /// its own wait; the outer one only ever removes its own token).
  static final Map<String, Object> _idleReruns = {};

  /// The re-run after an idle event (test seam; production is [reclaim]).
  @visibleForTesting
  static Future<bool> Function(String family) rerunReclaim = reclaim;

  /// Review P3-3: a scope that is `busy` only because of other work on its family is settled again when that
  /// work ends — the helper wakes us (event, no polling, no time limit) and the same family reclaim runs once
  /// more, so the bootstrap waiting on this record is woken by the release, not by a later app start.
  static void _rerunWhenFamilyIdle(
    SqfliteIsolate helper,
    String host,
    String owner,
    String family,
    int scope,
  ) {
    final key = '$owner|$family';
    if (_idleReruns.containsKey(key)) return;
    final token = Object();
    _idleReruns[key] = token;
    void release() {
      if (identical(_idleReruns[key], token)) _idleReruns.remove(key);
    }

    unawaited(() async {
      try {
        final r =
            await helper.handle(
                  FfiMethodCall('srWhenScopeFamilyIdle', {'scope': scope}),
                )
                as Map;
        if (r['hostId'] == host && r['idle'] == 'idle') {
          release(); // before the re-run, so its own busy result may wait again
          await rerunReclaim(family);
        }
      } catch (error) {
        final kind = ScopeSettleFailure.of(error);
        scopeSettleFailures[kind] = (scopeSettleFailures[kind] ?? 0) + 1;
        debugPrint('SR_RECLAIM idle_wait_failed (${kind.name})');
      } finally {
        release();
      }
    }());
  }

  @visibleForTesting
  static Future<int> debugSettleScopes(
    ScopeReceiptSource receipts,
    ReclaimClaim claim,
    String owner,
    String family,
    List scopes,
  ) => _settleScopes(receipts, claim, owner, family, scopes);

  /// Per-process count of helper scope-settle attempts that produced no evidence, by closed kind.
  static final Map<ScopeSettleFailure, int> scopeSettleFailures = {};

  /// For each host whose exit [HelperExitObserver] recorded, every handle and open reservation listed for
  /// it closed with it (the exiting isolate's native finalizers finalize its statements and close its
  /// handles; a reserved open can no longer happen). A raw worker is separate isolate: it is returned only
  /// when the helper's prepared evidence (P10, handed over before it ended) shows that worker finished —
  /// never from the helper's exit alone. Other hosts, and hosts merely silent or unknown to the observer, stay
  /// held. Returns tokens released, handles closed, the hosts native accepted and the workers proven
  /// ("host:id").
  static Future<(int, int, Set<String>, Set<String>)> _byObservedExit(
    ReceiptLeaseSource? receipts,
    ReclaimClaim claim,
    String owner,
    String family,
    List handles,
    List reservations, [
    List workers = const [],
  ]) async {
    if (receipts == null) return (0, 0, <String>{}, <String>{});
    final ids = <String, List<int>>{},
        rids = <String, List<int>>{},
        wids = <String, List<int>>{};
    void collect(List from, Map<String, List<int>> into) {
      for (final e in from) {
        if (e is Map && e['host'] is String && e['id'] is int) {
          into.putIfAbsent(e['host'] as String, () => []).add(e['id'] as int);
        }
      }
    }

    collect(handles, ids);
    collect(reservations, rids);
    collect(workers, wids);
    var released = 0, closed = 0;
    final exited = <String>{}, provenWorkers = <String>{};
    for (final host in {...ids.keys, ...rids.keys, ...wids.keys}) {
      try {
        final record = await HelperExitObserver.record(host);
        if (record['exited'] != true) continue;
        final prepared = record['prepared'];
        final workerStates = prepared is Map && prepared['workers'] is Map
            ? prepared['workers'] as Map
            : const {};
        final closedWorkers = [
          for (final id in wids[host] ?? const <int>[])
            if (const {
              'closed',
              'exited',
              'cancelled',
            }.contains(workerStates['$id']))
              id,
        ];
        released += await receipts.finish(
          claim,
          owner,
          family,
          host,
          ids[host] ?? const [],
          closedReservations: rids[host] ?? const [],
          closedWorkers: closedWorkers,
        );
        closed += ids[host]?.length ?? 0;
        _finishedHosts[host] = owner;
        // Only once native took the proof; otherwise it stays in the live lists.
        exited.add(host);
        provenWorkers.addAll([for (final id in closedWorkers) '$host:$id']);
      } catch (_) {}
    }
    return (released, closed, exited, provenWorkers);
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

class _HeldRecovery {
  _HeldRecovery(this.tokens);
  final Map<String, String> tokens;
  Completer<bool> attempt = Completer<bool>();
  Completer<void> retry = Completer<void>();

  /// The scope is open and its body waits for [retry] (else: the scope must be run again).
  bool waitingInside = false;
}

/// Why a helper scope-settle attempt produced no evidence (closed set; diagnostics only, never a release).
enum ScopeSettleFailure {
  timeout,
  nativeRefused,
  helperProtocol,
  other;

  static ScopeSettleFailure of(Object error) => switch (error) {
    TimeoutException() => timeout,
    PlatformException() => nativeRefused,
    TypeError() || FormatException() || StateError() => helperProtocol,
    _ => other,
  };
}
