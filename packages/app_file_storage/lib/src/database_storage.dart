import 'transfer_channel.dart';
import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common/sqflite_logger.dart'
    show SqfliteDatabaseFactoryLogger;
// Pinned sqflite transport adapter preserves real executor/transaction classes,
// including getVersion/setVersion, batch and cursor extension compatibility.
// ignore: implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart';
// ignore: implementation_imports
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
// ignore: implementation_imports
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
// ignore: implementation_imports
import 'package:sqflite_common/src/factory_mixin.dart'
    show SqfliteDatabaseFactoryMixin;
import 'storage_platform.dart';

part 'control_scope.dart';

/// The community store stays closed until the transferred-in shared family is fully quarantined (F6 T3).
class TransferQuarantinePending implements Exception {
  const TransferQuarantinePending();
  @override
  String toString() => 'TransferQuarantinePending';
}

class DatabaseStorageBusy implements Exception {
  const DatabaseStorageBusy([this.detail]);

  /// Android only: which native step was refused (`method`, `range`) and an
  /// identifier-free count of lease holders by kind and owner
  /// (`connection_self`, `connection_other`, `connection_detached`, ...).
  final Map<String, Object?>? detail;
  // 언제 풀릴지 약속하지 않는다: 없어진 화면이 남긴 연결은 실제로 닫힐 때까지 남는다(file-storage-c2.md).
  @override
  String toString() => '지금은 자료를 사용 중이라 이 작업을 할 수 없어요.';
}

/// Typed refusal from journaled no-clobber publication: every byte is
/// preserved, no replace/copy/delete happened. [code] is a closed value
/// (`stage_missing`, `stage_changed`, `target_exists`, `conflict`,
/// `corrupt_preserved`, `journal_corrupt`, `unsupported`, `owner_detached`).
class PublishRefused implements Exception {
  const PublishRefused(this.code);
  final String code;
  @override
  String toString() => '파일을 저장하지 못했어요. ($code)';
}

/// Typed entry for one journaled no-clobber publication (optlink-4.1 Q2).
/// All fields are identity: a re-entry with any changed field is refused.
///
/// The journal path is NOT caller-chosen: it is always
/// [PublishPaths.journalFor] of the target (contract optlink-4.7: custom
/// sibling journal paths are closed, so "no journal here" is enumerable).
/// The stage path follows [PublishPaths.stageFor] for community creations;
/// the primitive re-verifies the exact pair before link/unlink.
final class PublishEntry {
  const PublishEntry({
    required this.op,
    required this.stage,
    required this.target,
    required this.expectedHash,
    required this.epoch,
    this.strategy = 'link_then_unlink',
    this.exchangeToken,
    this.programRef,
    this.creationOp,
  });

  final String op;
  final String stage;
  final String target;

  /// SHA-256 hex of the complete stage content.
  final String expectedHash;

  /// Original publication journal marker, allocated once by the original
  /// publisher before PLANNED. Independent of any native value, immutable
  /// across re-entry: a retry never issues a new epoch.
  final int epoch;
  final String strategy;

  /// Optional held-exchange token, validated against the actual ownership
  /// registry. Absent for first-creation (no family lease exists yet).
  final String? exchangeToken;

  /// Original publication authorization (optlink-4.5 Q-a). Null ONLY for a
  /// positively known original non-control personal creator.
  final PublishProgramRef? programRef;

  /// Original creation binding (optlink-4.9): the creationOperationId minted
  /// at genesis. Personal publications require it; the primitive matches it
  /// against the fixed no-backup record. Null never opens one.
  final String? creationOp;

  /// Durable phase journal. Fixed by [PublishPaths], never caller-chosen.
  String get journal => PublishPaths.journalFor(target);

  Map<String, Object?> toArgs() => {
    'op': op,
    'stage': stage,
    'target': target,
    'expectedHash': expectedHash,
    'epoch': epoch,
    'strategy': strategy,
    if (exchangeToken != null) 'exchangeToken': exchangeToken,
    if (programRef != null) 'programRef': programRef!.toArgs(),
    if (creationOp != null) 'creationOp': creationOp,
    'journal': journal,
  };
}

/// Original publication authorization (optlink-4.5 Q-a): the recovery's
/// identity as issued by the native private coordinator from its actually
/// held plan — {recoveryId, original sourceCheckId, candidateEpoch}.
/// `sourceCheckId` never follows the rotating current challenge;
/// `candidateEpoch` must match the native original plan's UUID.
final class PublishProgramRef {
  const PublishProgramRef({
    required this.recoveryId,
    required this.sourceCheckId,
    required this.candidateEpoch,
  });

  final String recoveryId;
  final String sourceCheckId;
  final String candidateEpoch;

  Map<String, Object?> toArgs() => {
    'recoveryId': recoveryId,
    'sourceCheckId': sourceCheckId,
    'candidateEpoch': candidateEpoch,
  };
}

/// Fixed publication file layout (contract optlink-4.7 namespace table).
/// One source of truth: the creator boundary, the open journal check, the
/// Kotlin dispatch check, and the strict reader all derive names from here.
/// No other journal/stage paths exist in product code (grep-verified).
abstract final class PublishPaths {
  /// `<target>.publish-journal`: the only durable phase journal location.
  static String journalFor(String target) => '$target.publish-journal';

  /// `<target>.publish-journal.tmp`: journal commit staging file.
  static String journalTmpFor(String target) => '${journalFor(target)}.tmp';

  /// `<target>.publish-stage`: the only stage location community creations
  /// may use (single fixed name; one publication per target at a time).
  static String stageFor(String target) => '$target.publish-stage';

  /// `<target>.publish-lock`: the per-target OS lock file (transient).
  static String lockFor(String target) => '$target.publish-lock';
}

class _Token {
  _Token(
    this.family,
    this.id,
    this.kind, {
    this.borrowed,
    this.bootstrapRecord = false,
  }) : controlOwner = ControlStorageScope._current {
    controlOwner?._token(this);
  }
  final ControlStorageScope? controlOwner;
  final String family, kind;
  final Object? id;
  final _Exchange? borrowed;

  /// ENGINE-ORPHAN 3.2: a native lock-free record fencing the original bootstrap I/O body. It has no
  /// coordinator range, so no write guard is taken on it; it ends by its own release (raw body joined).
  final bool bootstrapRecord;
  bool live = true;
  Future<void> check() async {
    if (!live) throw const DatabaseStorageBusy();
    if (borrowed != null) {
      await borrowed!.token.check();
      return;
    }
    if (id == null) return;
    if (DatabaseStorage._native) {
      if (kind == 'connection' || kind == 'exchange') {
        await DatabaseStorage._call('dbCheck', {'token': id});
      }
    } else {
      DatabaseStorage.platform.check(id! as int);
    }
  }

  Future<void> close() async {
    if (!live) return;
    if (id != null) {
      if (DatabaseStorage._native) {
        await DatabaseStorage._call('dbRelease', {'token': id});
      } else {
        DatabaseStorage.platform.release(id! as int);
      }
    }
    live = false;
    controlOwner?._released(this);
  }
}

class _Exchange {
  _Exchange(this.token);
  final _Token token;
  final Map<Object, Future<void> Function()> handles = {};
}

/// B2-3: the activity owns this reservation for the first open of its family.
class _ScopeReservation {
  _ScopeReservation({
    required this.host,
    required this.id,
    required this.family,
  });

  final String host, family;
  final int id;
  bool _claimed = false;

  ({String host, int id})? claim(String targetFamily) {
    if (_claimed || targetFamily != family) return null;
    _claimed = true;
    return (host: host, id: id);
  }
}

class _Handle {
  _Handle(this.connection) : controlOwner = ControlStorageScope._current;
  final ControlStorageScope? controlOwner;
  bool rawCloseAcknowledged = false, controlClosing = false;
  final Set<Future<void>> activeControlCalls = {};
  final Set<Future<void>> activeCalls = {};
  final Set<_Token> pendingWriteReleases = {};
  bool closing = false;
  Future<dynamic>? close;
  Object? rawCloseResult;
  final _Token connection;
  _Token? transaction;
  final Map<Object, _Token> cursors = {};

  /// B2-3: native record of a handle opened inside an exchange scope (no lease of its own).
  String? borrowRecord;

  // A control scope owns its close acknowledgment and retries it explicitly.
  bool get canRetryRelease =>
      controlOwner == null &&
      (Platform.isAndroid || DatabaseStorage.debugNativeBridge);

  Future<void> releaseWrite(_Token guard) async {
    pendingWriteReleases.add(guard);
    await guard.close();
    pendingWriteReleases.remove(guard);
  }
}

// iOS guard RPCs are asynchronous. Closing waits for accepted SQL to reach
// the helper, then lets helper close cancel queued work, then waits for native
// activity cleanup before releasing the connection. Other adapters stay on
// their existing transport path.
final _darwinDispatched = Object(), _darwinClosed = Object();

class _DarwinCalls {
  bool closing = false;
  Future<dynamic>? close;
  final preparing = <Future<void>>{}, finished = <Future<void>>{};
}

final _darwinCalls = Expando<_DarwinCalls>();

class DatabaseStorage {
  static const channel = storageChannel;

  /// Journaled no-clobber publication of one exact stage→target pair
  /// (optlink-4.1 Q2). The owner primitive lives in Kotlin
  /// (`NativeStorage.publishNoReplace`); this bridge only carries the typed
  /// entry and maps the typed refusal. Throws [PublishRefused] (every byte
  /// preserved — no replace/copy/delete happened) or [UnsupportedError] when
  /// this platform has no owner backend (iOS/host): the refusal happens
  /// BEFORE any mutation, never as a missing-plugin read of "no journal".
  static Future<void> publishNoReplace(PublishEntry entry) async {
    if (!DatabaseStorage._native) {
      throw UnsupportedError('publish_no_replace_unsupported');
    }
    try {
      await _call('dbPublishNoReplace', entry.toArgs());
    } on PlatformException catch (e) {
      if (e.code == 'PUBLISH_REFUSED') throw PublishRefused('${e.details}');
      rethrow;
    }
  }

  /// Host tests only: take the native-bridge branches (Android) against a mocked [channel].
  @visibleForTesting
  static bool debugNativeBridge = false;
  static StoragePlatform get platform =>
      storagePlatform(debugAndroidBridge: debugNativeBridge);
  static bool get _native => platform.coordinated;
  static final Object _scopeKey = Object();

  /// The shared one-use slot installed by [readActivity].
  static final Object _reservationKey = Object();

  /// Zone values the transport must keep when it re-enters the root zone (e.g. the SQLite helper's
  /// control body scope key, ENGINE-ORPHAN 3.4). Registered by the app; this package names none.
  static final Set<Object> propagatedZoneKeys = {};
  static final Map<DatabaseFactory, DatabaseFactory> _factories = {};
  static final Map<DatabaseFactory, DatabaseFactory> _decorated = {};
  static final Map<DatabaseFactory, Map<Object, _Handle>> _handles = {};
  static Future<void> Function(String path)? onDrain;

  /// Reclaims leases left on [family] by destroyed engines, after their own
  /// SQLite helper acknowledged closing every handle (app side, B단계 c').
  /// Returns true when something was released, so the refused step is tried
  /// once more. Never called for a live engine's lease.
  static Future<bool> Function(String family)? reclaimOrphans;

  static Future<bool> _reclaim(String family) async {
    final reclaim = reclaimOrphans;
    if (reclaim == null || family.isEmpty) return false;
    try {
      return await reclaim(family);
    } catch (_) {
      return false;
    }
  }

  /// Tells native what a retained write lease protects (B단계 reclaim). A lease
  /// left untagged stays unprovable, so a failure here is only fail-closed.
  static Future<void> _tag(
    _Token guard,
    String role, [
    Map<String, Object?> extra = const {},
  ]) async {
    if (!DatabaseStorage._native || guard.id == null) return;
    try {
      await _call('dbTag', {'token': guard.id, 'role': role, ...extra});
    } catch (_) {}
  }

  /// Process-wide, per-family reclaim claim (native): `{claimId, operationId, takeover}`, or null while
  /// a live engine holds it. A dead claimant's claim is taken over with the same operation id.
  static Future<Map<String, Object?>?> reclaimClaim(String path) async {
    try {
      final r = await _call('dbReclaimClaim', {'path': path}) as Map;
      return {for (final e in r.entries) '${e.key}': e.value};
    } on DatabaseStorageBusy {
      return null;
    }
  }

  /// The family's last finished reclaim (native keeps it per family), or null.
  static Future<Map<String, Object?>?> reclaimResult(String path) async {
    final r = await _call('dbReclaimResult', {'path': path});
    if (r is! Map) return null;
    return {for (final e in r.entries) '${e.key}': e.value};
  }

  static Future<void> reclaimDone(String claimId, int released) =>
      _call('dbReclaimDone', {'claimId': claimId, 'released': released});

  /// Releases, under a current claim, only the leases of [owner] that [hostId]'s close receipt proves
  /// (the listed closed handle ids and the writes taken on them). Returns tokens released.
  static Future<int> reclaimFinish({
    required String claimId,
    required String owner,
    required String path,
    required String hostId,
    required List<int> closedIds,
    List<int> closedWorkers = const [],
    List<int> closedReservations = const [],
    List<int> closedScopes = const [],
  }) async =>
      await _call('dbReclaimFinish', {
            'claimId': claimId,
            'owner': owner,
            'path': path,
            'hostId': hostId,
            'closedIds': closedIds,
            'closedWorkers': closedWorkers,
            'closedReservations': closedReservations,
            'closedScopes': closedScopes,
          })
          as int;

  /// This engine's lease owner id (Android). Names its SQLite helper port.
  static Future<String?> engineOwner() async =>
      DatabaseStorage._native ? await _call('dbOwner', {}) as String? : null;

  /// Destroyed engines still holding leases on [path]'s family:
  /// `{owner, handles: [{host, id}], remaining: {...}, provable}`.
  static Future<List<Map<String, Object?>>> detachedOwners(String path) async {
    if (!DatabaseStorage._native) return const [];
    final rows = await _call('dbDetachedOwners', {'path': path}) as List;
    return [
      for (final r in rows)
        {for (final e in (r as Map).entries) '${e.key}': e.value},
    ];
  }

  /// B2-4: `{hosts, detaching, claims}` — every helper host a lease names (any owner), engines still waiting
  /// at their file-queue barrier and running reclaim claims (DatabaseBridge.referencedHosts).
  static Future<Map<String, Object?>> referencedHosts() async {
    final r = await _call('dbReferencedHosts', const {}) as Map;
    return {for (final e in r.entries) '${e.key}': e.value};
  }

  static bool _listening = false;
  static Future<dynamic> _call(
    String method,
    Map<String, Object?> arguments,
  ) async {
    try {
      return await platform.invoke(method, arguments);
    } on PlatformException catch (e) {
      if (e.code == 'DATABASE_BUSY') {
        final details = e.details;
        throw DatabaseStorageBusy(
          details is Map
              ? {for (final e in details.entries) '${e.key}': e.value}
              : null,
        );
      }
      rethrow;
    }
  }

  static void _listen() {
    if (!DatabaseStorage._native || _listening) return;
    _listening = true;
    Zone.root.run(() {
      platform.listen((path) async {
        await onDrain?.call(path);
      });
    });
  }

  static Future<({String path, String family})> resolve(
    String path, {
    String? controlBootstrap,
    String? controlRecoverySource,
  }) async {
    if (path == inMemoryDatabasePath) return (path: path, family: '');
    if (DatabaseStorage._native) {
      final map =
          await _call('dbResolve', {
                'path': path,
                'controlBootstrap': ?controlBootstrap,
                'controlRecoverySource': ?controlRecoverySource,
              })
              as Map;
      return (path: map['path'] as String, family: map['family'] as String);
    }
    final normalized = p.normalize(p.absolute(path));
    final parent = Directory(p.dirname(normalized));
    final actual = await parent.exists()
        ? p.join(await parent.resolveSymbolicLinks(), p.basename(normalized))
        : normalized;
    final name = p.basename(actual);
    final index = name.indexOf('.db.');
    return (
      path: actual,
      family: index < 0
          ? actual
          : p.join(p.dirname(actual), name.substring(0, index + 3)),
    );
  }

  static Map<String, _Exchange> get _scopes =>
      (Zone.current[_scopeKey] as Map<String, _Exchange>?) ?? const {};
  static Future<_Token> _connect(
    String path, {
    String? role,
    Map<String, Object?> worker = const {},
  }) async {
    final controlBootstrap = worker['controlBootstrap'] as String?;
    final controlRecoverySource = worker['controlRecoverySource'] as String?;
    final r = await resolve(
      path,
      controlBootstrap: controlBootstrap,
      controlRecoverySource: controlRecoverySource,
    );
    if (r.family.isEmpty) return _Token('', null, 'connection');
    final scope = _scopes[r.family];
    if (scope != null) {
      await scope.token.check();
      if (DatabaseStorage._native) {
        await _call('dbCheckExclusiveOpen', {
          'path': r.family,
          'token': scope.token.id,
          if (Platform.isIOS && !debugNativeBridge) 'sqlitePath': r.path,
        });
      }
      return _Token(r.family, null, 'connection', borrowed: scope);
    }
    if (DatabaseStorage._native) {
      return _Token(
        r.family,
        await _connectAndroid(r.family, role, {
          ...worker,
          if (Platform.isIOS && !debugNativeBridge) 'sqlitePath': r.path,
        }),
        'connection',
        bootstrapRecord: controlBootstrap != null || controlRecoverySource != null,
      );
    }
    final gate = DatabaseStorage.platform.acquire(r.family, 0, true);
    try {
      return _Token(
        r.family,
        DatabaseStorage.platform.acquire(r.family, 1, true),
        'connection',
      );
    } finally {
      DatabaseStorage.platform.release(gate);
    }
  }

  static Future<Object?> _connectAndroid(
    String family,
    String? role,
    Map<String, Object?> worker,
  ) async {
    final args = {'path': family, 'role': ?role, ...worker};
    try {
      return await _call('dbConnect', args);
    } on DatabaseStorageBusy {
      // A destroyed engine may hold the open admission (drain) — reclaim once.
      if (!await _reclaim(family)) rethrow;
      return _call('dbConnect', args);
    }
  }

  static Future<_Token> _write(_Token connection) async {
    await connection.check();
    if (connection.borrowed != null ||
        connection.id == null ||
        connection.bootstrapRecord) {
      return _Token(
        connection.family,
        null,
        'write',
        borrowed: connection.borrowed,
      );
    }
    if (DatabaseStorage._native) {
      return _Token(
        connection.family,
        await _call('dbWrite', {'token': connection.id}),
        'write',
      );
    }
    return _Token(
      connection.family,
      DatabaseStorage.platform.acquire(connection.family, 2, true),
      'write',
    );
  }

  /// Set [waitForDrain] to false when the caller holds locks that a draining
  /// participant may need. The caller can then retry after releasing them.
  static Future<T> withExchange<T>(
    String path,
    Future<T> Function() body, {
    bool waitForDrain = true,
  }) {
    final scope = ControlStorageScope._current;
    Future<T> start() => _withExchange(path, body, waitForDrain: waitForDrain);
    return scope == null ? start() : scope._observe(start);
  }

  static Future<T> _withExchange<T>(
    String path,
    Future<T> Function() body, {
    required bool waitForDrain,
  }) async {
    _listen();
    final r = await resolve(path);
    if (r.family.isEmpty) return body();
    if (_scopes[r.family] case final active?) {
      await active.token.check();
      return body();
    }
    if (Platform.isAndroid || debugNativeBridge) {
      // sqflite forgets a closed database even if its transport reported a
      // release error. Resume only exact handles with a raw close ACK.
      for (final entry in _handles.entries.toList()) {
        for (final item in entry.value.entries.toList()) {
          final h = item.value;
          if (h.connection.family == r.family &&
              h.canRetryRelease &&
              h.rawCloseAcknowledged &&
              h.close == null &&
              identical(entry.value[item.key], h)) {
            await _invoke(entry.key, 'closeDatabase', {'id': item.key});
          }
        }
      }
    }
    final drain = DatabaseStorage._native
        ? _Token(
            r.family,
            waitForDrain
                ? await _drainAndroid(r.family)
                : await _call('dbDrain', {'path': r.family}),
            'drain',
          )
        : _Token(
            r.family,
            DatabaseStorage.platform.acquire(r.family, 0, false),
            'drain',
          );
    _Token? exchange;
    bool closed = false;
    try {
      if (DatabaseStorage._native) {
        final until = DateTime.now().add(const Duration(seconds: 5));
        var reclaimTried = false;
        while (true) {
          try {
            exchange = _Token(
              r.family,
              await _call('dbExchange', {'token': drain.id}),
              'exchange',
            );
            break;
          } on DatabaseStorageBusy {
            // Reclaim may await another claim or run adopted-exchange
            // recovery. Lock-holding callers must release their locks before
            // running it (or using a draining exchange).
            if (!waitForDrain) rethrow;
            // Live engines get databaseDrain and close; a destroyed engine's
            // handle can only be closed by its own helper (reclaim, once).
            if (!reclaimTried) {
              reclaimTried = true;
              if (await _reclaim(r.family)) continue;
            }
            if (DateTime.now().isAfter(until)) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
        }
      } else {
        exchange = _Token(
          r.family,
          DatabaseStorage.platform.acquire(r.family, 1, false),
          'exchange',
        );
      }
      return await _runScope(r.family, exchange, body, () => closed = true);
    } finally {
      if (exchange == null || closed) {
        if (exchange != null) await exchange.close();
        await drain.close();
      }
    }
  }

  static Future<Object?> _drainAndroid(String family) async {
    try {
      return await _call('dbDrain', {'path': family});
    } on DatabaseStorageBusy {
      if (!await _reclaim(family)) rethrow;
      return _call('dbDrain', {'path': family});
    }
  }

  /// [onClosed] runs once every borrowed handle really closed — also when [body] threw (the scope's
  /// leases may then be released, as before).
  static Future<T> _runScope<T>(
    String family,
    _Token exchange,
    Future<T> Function() body,
    void Function() onClosed,
  ) {
    final scope = _Exchange(exchange);
    return runZoned(
      () async {
        try {
          return await body();
        } finally {
          // Borrowed SQL handles must actually close before range1 is released.
          while (scope.handles.isNotEmpty) {
            final before = scope.handles.keys.toSet();
            for (final close in List.of(scope.handles.values)) {
              await close();
            }
            if (before.length == scope.handles.length &&
                before.every(scope.handles.containsKey)) {
              throw const DatabaseStorageBusy();
            }
          }
          onClosed();
        }
      },
      zoneValues: {
        _scopeKey: {..._scopes, family: scope},
      },
    );
  }

  /// B2-3: run [body] in an exchange scope whose drain/exchange leases were handed over from a destroyed
  /// engine ([exchangeAdopt]); release them only if [body] completed (the record was recovered). Used to recover that engine's exchange record
  /// with nothing slipping in between.
  static Future<T> withAdoptedExchange<T>(
    String path,
    String drainToken,
    String exchangeToken,
    Future<T> Function() body,
  ) async {
    _listen();
    final r = await resolve(path);
    final exchange = _Token(r.family, exchangeToken, 'exchange');
    var closed = false, recovered = false;
    try {
      return await _runScope(r.family, exchange, () async {
        final value = await body();
        recovered = true;
        return value;
      }, () => closed = true);
    } finally {
      // Only a completed recovery hands the family back (Reviewer(sol) b23-0dcb5821 P1): a refused or failed
      // one keeps drain and exchange held, so ordinary admission stays blocked.
      if (closed && recovered) {
        // From here only the two releases remain (Reviewer(sol) b24-62b8e296 P2): a release that fails is
        // finished later by [finishAdoptedExchange], never by running the recovery again.
        _adoptedEnded.putIfAbsent(exchangeToken, () => false);
        await _finishAdopted(r.family, drainToken, exchangeToken);
      }
    }
  }

  /// Adopted scopes that ended (record recovered, handles closed) but whose leases are not all released:
  /// exchange token → whether that exchange token is already released.
  static final Map<String, bool> _adoptedEnded = {};

  static Future<void> _finishAdopted(
    String family,
    String drainToken,
    String exchangeToken,
  ) async {
    if (_adoptedEnded[exchangeToken] == false) {
      await _Token(family, exchangeToken, 'exchange').close();
      _adoptedEnded[exchangeToken] = true;
    }
    await _Token(family, drainToken, 'drain').close();
    _adoptedEnded.remove(exchangeToken);
  }

  /// B2-3: an adopted scope that already ended and only failed to release its leases: release what is left
  /// (an exchange token released before is not touched again). False when that scope has not ended — run it.
  /// Throws when a release fails again (the rest stays recorded for the next call).
  static Future<bool> finishAdoptedExchange(
    String path,
    String drainToken,
    String exchangeToken,
  ) async {
    if (!_adoptedEnded.containsKey(exchangeToken)) return false;
    final r = await resolve(path);
    await _finishAdopted(r.family, drainToken, exchangeToken);
    return true;
  }

  /// B2-3: take over a destroyed engine's exchange after its borrowed handles are proven closed:
  /// `{drain, exchange}` tokens, now owned by this engine.
  static Future<Map<String, String>> exchangeAdopt({
    required String claimId,
    required String owner,
    required String path,
  }) async {
    final r =
        await _call('dbExchangeAdopt', {
              'claimId': claimId,
              'owner': owner,
              'path': path,
            })
            as Map;
    return {for (final e in r.entries) '${e.key}': '${e.value}'};
  }

  static Future<bool> isExclusive(String path) async {
    final r = await resolve(path);
    return _scopes.containsKey(r.family);
  }

  /// [workerHost]/[workerId]: a raw worker registered with this engine's SQLite helper (B2-2). The guard
  /// is tagged with them in the same native call, so its helper's worker receipt can return it later.
  ///
  /// [scopeHost]/[scopeReservation] (B2-3): this engine's helper reservation for [body]'s first open of
  /// this family. The guard is tagged with it, so settling that reservation proves both.
  ///
  /// [onReleased] runs once the guard and everything it took natively are released — or native granted
  /// nothing (Reviewer(sol) b24-62b8e296 P2): only then may a caller drop the helper's evidence for that
  /// guard. A failed release never calls it, whether [body] succeeded or not.
  static Future<T> readActivity<T>(
    String path,
    Future<T> Function() body, {
    String? workerHost,
    int? workerId,
    String? scopeHost,
    int? scopeReservation,
    String? controlBootstrap,
    String? controlRecoverySource,
    void Function()? onReleased,
  }) {
    if (controlBootstrap != null && controlRecoverySource != null) {
      // Fail closed before any I/O: the two fences are mutually exclusive.
      throw ArgumentError(
        'controlBootstrap and controlRecoverySource are mutually exclusive',
      );
    }
    final scope = ControlStorageScope._current;
    Future<T> start() => _readActivity(
      path,
      body,
      workerHost: workerHost,
      workerId: workerId,
      scopeHost: scopeHost,
      scopeReservation: scopeReservation,
      controlBootstrap: controlBootstrap,
      controlRecoverySource: controlRecoverySource,
      onReleased: onReleased,
    );
    return scope == null ? start() : scope._observe(start);
  }

  static Future<T> _readActivity<T>(
    String path,
    Future<T> Function() body, {
    String? workerHost,
    int? workerId,
    String? scopeHost,
    int? scopeReservation,
    String? controlBootstrap,
    String? controlRecoverySource,
    void Function()? onReleased,
  }) async {
    final _Token connection;
    try {
      connection = await _connect(
        path,
        role: 'activity',
        worker: workerHost != null
            ? {'hostId': workerHost, 'workerId': workerId}
            : scopeHost != null
            ? {
                'hostId': scopeHost,
                'scopeReservation': scopeReservation,
                // ENGINE-ORPHAN 3.2: fence this original bootstrap body's I/O to its native capability.
                'controlBootstrap': ?controlBootstrap,
                'controlRecoverySource': ?controlRecoverySource,
              }
            : {
                'controlBootstrap': ?controlBootstrap,
                'controlRecoverySource': ?controlRecoverySource,
              },
      );
    } catch (_) {
      onReleased?.call(); // nothing was granted
      rethrow;
    }
    if (scopeHost != null) {
      final inner = body;
      body = () async {
        final family = connection.family.isNotEmpty
            ? connection.family
            : (await resolve(path, controlBootstrap: controlBootstrap)).path;
        return runZoned(
          inner,
          zoneValues: {
            _reservationKey: _ScopeReservation(
              host: scopeHost,
              id: scopeReservation!,
              family: family,
            ),
          },
        );
      };
    }
    final scope = connection.borrowed;
    // Inside an exchange scope the activity has no lease of its own: record it natively under that exchange
    // (Reviewer(sol) b23-0dcb5821 P1), tagged with its worker or its open reservation so a receipt can prove
    // it; without either the record is unprovable and blocks a handover until it is released here.
    String? borrowRecord;
    _Token? taken;
    try {
      if (scope != null && _native) {
        borrowRecord =
            await _call('dbBorrow', {
                  'token': scope.token.id,
                  'role': 'activity',
                  if (workerHost != null) ...{
                    'hostId': workerHost,
                    'workerId': workerId,
                  } else if (scopeHost != null) ...{
                    'hostId': scopeHost,
                    'scopeReservation': scopeReservation,
                  },
                })
                as String;
      }
      taken = await _write(connection);
      await _tag(taken, 'activity');
    } catch (_) {
      // Everything taken so far is released before the error goes on; only then is nothing held.
      await taken?.close();
      await connection.close();
      if (borrowRecord != null) {
        await _call('dbRelease', {'token': borrowRecord});
      }
      onReleased?.call();
      rethrow;
    }
    final guard = taken;
    final key = Object();
    final finished = Completer<void>();
    if (scope != null) scope.handles[key] = () => finished.future;
    try {
      return await body();
    } finally {
      await guard.close();
      await connection.close();
      // The body is over: a managed raw worker answered only after its own close or its observed exit.
      if (borrowRecord != null) {
        await _call('dbRelease', {'token': borrowRecord});
      }
      scope?.handles.remove(key);
      finished.complete();
      onReleased?.call();
    }
  }

  static Future<String> validateFile(String path, {bool read = false}) async {
    if (path.contains('\x00')) throw ArgumentError('invalid_path');
    if (!DatabaseStorage._native) return p.normalize(p.absolute(path));
    final r = await resolve(path);
    final active =
        _scopes[r.family] ??
        (_scopes.values
            .where(
              (s) =>
                  p.dirname(s.token.family) == p.dirname(path) ||
                  p.isWithin(p.dirname(s.token.family), path),
            )
            .firstOrNull);
    return await _call('dbValidateFile', {
          'path': path,
          'read': read,
          if (active != null) 'token': active.token.id,
        })
        as String;
  }

  static Future<void> requireExchange(String path) async {
    final r = await resolve(path);
    final scope = _scopes[r.family];
    if (scope == null) throw const DatabaseStorageBusy();
    await scope.token.check();
  }

  static Future<void> requireClosedExchange(String path) async {
    final r = await resolve(path);
    final scope = _scopes[r.family];
    if (scope == null || scope.handles.isNotEmpty) {
      throw const DatabaseStorageBusy();
    }
    await scope.token.check();
  }

  static DatabaseFactory _coordinatedFactory(DatabaseFactory backend) {
    if (backend is! SqfliteInvokeHandler) {
      throw UnsupportedError('coordinated_factory_required');
    }
    return _factories.putIfAbsent(backend, () => _CoordinatedFactory(backend));
  }

  /// Install SQL diagnostics/decorators above the coordinated transport, so
  /// their real executor/transaction hooks and failure injection remain intact.
  /// An opaque decorator cannot safely be reconstructed from invokeMethod.
  static DatabaseFactory decorateFactory(
    DatabaseFactory backend,
    DatabaseFactory Function(DatabaseFactory coordinated) decorate,
  ) {
    final port = _decorated[backend] ?? backend;
    final result = decorate(
      _decorated.containsKey(backend) ? backend : _coordinatedFactory(backend),
    );
    _decorated[result] = port;
    return result;
  }

  static Future<Database> open(
    DatabaseFactory backend,
    String path, {
    OpenDatabaseOptions? options,
  }) {
    final scope = ControlStorageScope._current;
    Future<Database> open() async {
      final db = await _open(backend, path, options: options);
      final port = _decorated[backend] ?? backend;
      final handle = db is SqfliteDatabase ? (_handles[port]?[db.id]) : null;
      if (scope == null) {
        _knownControlDatabases[db] = true;
      } else {
        scope._database(db, handle, port);
      }
      return db;
    }

    return scope == null ? open() : scope._observe(open);
  }

  /// optlink-4.9.1 F6 (CREATION-SCOPE §6 T2/T3): while a transferred-in shared family is not fully quarantined
  /// (unfinished manifest on disk, or this process's startup step did not finish), NO path — startup, screen or
  /// background engine — opens the community store: it would read the copied files or create a second genesis.
  ///
  /// The community store calls this BEFORE any write of its family (the OWNER creation record, publication journal
  /// recovery, the SQLite file): the creation record family is itself F6 transfer evidence. [_open] runs the same
  /// check, so no open of `community.db` bypasses it. Throws [TransferQuarantinePending]; other stores are never
  /// asked.
  static Future<void> requireCommunityOpenAllowed(String path) async {
    _listen();
    await _requireCommunityOpenAllowed((await resolve(path)).path);
  }

  static Future<void> _requireCommunityOpenAllowed(String resolvedPath) async {
    if (DatabaseStorage._native &&
        p.basename(resolvedPath) == 'community.db' &&
        await _call(
              TransferChannel.communityOpenAllowed,
              TransferChannel.arguments(TransferChannel.communityOpenAllowed),
            ) !=
            true) {
      throw const TransferQuarantinePending();
    }
  }

  /// Creates the parent directory of a database file before its first open (OWNER 12th review P1). On the
  /// coordinated Android bridge it goes through native `dbEnsureDatabaseParent`, which creates only the app's own
  /// databases directory and refuses every other path (the private-directory entry refuses the databases
  /// directory because it is not a private root). Elsewhere (desktop/iOS/tests) the directory is created here.
  /// The branch follows the injectable storage platform ([debugNativeBridge]), never a direct platform check.
  /// Failures are thrown unchanged.
  static Future<void> ensureDatabaseParent(String databasePath) async {
    final parent = p.dirname(p.absolute(databasePath));
    if (DatabaseStorage._native) {
      if (await _call('dbEnsureDatabaseParent', {'path': parent}) != true) {
        throw StateError('database_parent_unconfirmed');
      }
      return;
    }
    await Directory(parent).create(recursive: true);
  }

  static Future<Database> _open(
    DatabaseFactory backend,
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    _listen();
    final resolved = await resolve(path);
    await _requireCommunityOpenAllowed(resolved.path);
    final named = const {
      'standalone_reports.db',
      'standalone_reports_demo.db',
    }.contains(p.basename(resolved.family));
    if (ControlStorageScope._current == null &&
        (resolved.family.isEmpty ||
            (!DatabaseStorage._native &&
                !named &&
                !_scopes.containsKey(resolved.family)))) {
      return backend.openDatabase(path, options: options);
    }
    if (backend is SqfliteDatabaseFactoryLogger &&
        !_decorated.containsKey(backend)) {
      throw UnsupportedError('use_DatabaseStorage_decorateFactory');
    }
    final port = _decorated[backend] ?? backend;
    final factory = _decorated.containsKey(backend)
        ? backend
        : _coordinatedFactory(backend);
    // Include an in-flight open before the backend can allocate a SQLite FD.
    // If a caller starts it without awaiting it, scope exit still waits for the
    // resulting handle and its real close ACK before releasing range1.
    final active = _scopes.values.toList();
    final key = Object(), finished = Completer<void>();
    for (final scope in active) {
      scope.handles[key] = () => finished.future;
    }
    try {
      final db = await factory.openDatabase(path, options: options);
      if (db is SqfliteDatabase) {
        final h = _handles[port]?[db.id];
        if (h?.connection.borrowed case final scope?) {
          final id = db.id!;
          scope.handles[(port, id)] = () async {
            await db.close();
            if (h!.canRetryRelease &&
                h.rawCloseAcknowledged &&
                identical(_handles[port]?[id], h)) {
              await _invoke(port, 'closeDatabase', {'id': id});
            }
          };
        }
      }
      return db;
    } finally {
      for (final scope in active) {
        scope.handles.remove(key);
      }
      finished.complete();
    }
  }

  static Future<dynamic> _invoke(
    DatabaseFactory backend,
    String method,
    Object? arguments,
  ) {
    final scope = ControlStorageScope._current;
    final id = arguments is Map ? arguments['id'] : null;
    final handle = _handles[backend]?[id];
    final ordinary = handle?.controlOwner != null && method != 'closeDatabase';
    if (ordinary && handle!.controlClosing) {
      return Future.error(const DatabaseStorageBusy());
    }
    final done = ordinary ? Completer<void>() : null;
    if (done != null) {
      handle!.activeControlCalls.add(done.future);
    }
    Future<dynamic> invoke() => _invokeUntracked(backend, method, arguments);
    final actual = scope == null
        ? invoke()
        : scope._observe(invoke, cleanup: method == 'closeDatabase');
    return actual.whenComplete(() {
      if (done != null) {
        handle!.activeControlCalls.remove(done.future);
        done.complete();
      }
    });
  }

  static Future<dynamic> _invokeUntracked(
    DatabaseFactory backend,
    String method,
    Object? arguments,
  ) {
    // Transport completion/FD-close ACK must progress independently of a
    // caller's paused zone (e.g. a Flutter frame/fake clock). Business callbacks
    // remain in sqflite's caller zone; preserve only the explicit IO lease scope.
    final scopes = _scopes;
    final scopeSlot = Zone.current[_reservationKey];
    final propagated = {
      for (final key in propagatedZoneKeys) key: Zone.current[key],
    };
    final controlScope = ControlStorageScope._current;
    final controlAdmission = Zone.current[_controlStorageAdmissionKey];
    // IO always awaits before settling; synchronous delivery avoids queueing a
    // second completion event onto the caller's paused frame/fake-clock zone.
    final reply = Completer<dynamic>.sync();
    Zone.root.run(() {
      runZoned(
        () => Platform.isIOS && !debugNativeBridge
            ? _invokeDarwin(backend, method, arguments)
            : _invokeIo(backend, method, arguments),
        zoneValues: {
          _scopeKey: scopes,
          _reservationKey: scopeSlot,
          ...propagated,
          _controlStorageKey: controlScope,
          _controlStorageAdmissionKey: controlAdmission,
        },
      ).then(
        reply.complete,
        onError: (Object error, StackTrace stack) {
          // A Future error must not cross distinct error zones directly. Deliver
          // it to the caller-owned Future while transport cleanup keeps running.
          reply.completeError(error, stack);
        },
      );
    });
    return reply.future;
  }

  static Future<dynamic> _invokeDarwin(
    DatabaseFactory backend,
    String method,
    Object? args,
  ) async {
    final id = args is Map ? args['id'] : null;
    final handle = _handles[backend]?[id];
    if (handle == null) return _invokeIo(backend, method, args);
    final state = _darwinCalls[handle] ??= _DarwinCalls();
    if (method == 'closeDatabase') {
      if (state.close != null) return state.close;
      state.closing = true;
      final closing = () async {
        await Future.wait(state.preparing.toList());
        return runZoned(
          () => _invokeIo(backend, method, args),
          zoneValues: {
            _darwinClosed: () async {
              await Future.wait(state.finished.toList());
            },
          },
        );
      }();
      state.close = closing;
      try {
        return await closing;
      } catch (_) {
        state.close = null;
        state.closing = false;
        rethrow;
      }
    }
    if (state.closing) throw const DatabaseStorageBusy();
    final preparing = Completer<void>.sync(), finished = Completer<void>.sync();
    state.preparing.add(preparing.future);
    state.finished.add(finished.future);
    void dispatched() {
      if (!preparing.isCompleted) {
        state.preparing.remove(preparing.future);
        preparing.complete();
      }
    }

    try {
      return await runZoned(
        () => _invokeIo(backend, method, args),
        zoneValues: {_darwinDispatched: dispatched},
      );
    } finally {
      dispatched();
      state.finished.remove(finished.future);
      finished.complete();
    }
  }

  static Future<dynamic> _invokeIo(
    DatabaseFactory backend,
    String method,
    Object? arguments,
  ) async {
    final port = backend as SqfliteInvokeHandler;
    final args = (arguments is Map)
        ? Map<String, Object?>.from(arguments)
        : <String, Object?>{};
    final map = _handles.putIfAbsent(backend, () => {});
    if (method == 'openDatabase') {
      // B2-3: reserve the open with the helper first, so the helper knows it before any lease or open
      // exists; the lease is tagged with the reservation in the same native call.
      final scopeSlot = Zone.current[_reservationKey] as _ScopeReservation?;
      ({String host, int id})? reservation;
      if (scopeSlot != null) {
        final target = await resolve(args['path'] as String);
        final targetKey = target.family.isNotEmpty
            ? target.family
            : target.path;
        reservation = scopeSlot.claim(targetKey);
      }
      // A scope's reservation (readActivity) is forgotten by that scope after its guard is released.
      final ownReservation = reservation == null;
      if (reservation == null) {
        try {
          final r =
              await port.invokeMethod<dynamic>('srOpenReserve', {
                    'path': args['path'],
                  })
                  as Map;
          reservation = (
            host: r['hostId'] as String,
            id: r['reservation'] as int,
          );
        } catch (_) {
          // A backend without the pinned helper patch: the lease stays untagged (fail-closed).
        }
      }
      final reserved = reservation == null
          ? const <String, Object?>{}
          : {'hostId': reservation.host, 'reservation': reservation.id};
      final connection = await _connect(
        args['path'] as String,
        role: reservation == null ? null : 'pending',
        worker: reserved,
      );
      String? borrowRecord;
      if (DatabaseStorage._native && connection.borrowed != null) {
        // Without a reservation (a backend without the pinned helper patch) the record is unprovable and
        // blocks a handover until released (fail-closed), instead of opening with no record at all.
        borrowRecord =
            await _call('dbBorrow', {
                  'token': connection.borrowed!.token.id,
                  ...reserved,
                })
                as String;
      }
      if (reservation != null) {
        arguments = {...args, 'srReservation': reservation.id};
      }
      Future<void> forget() async {
        if (reservation == null || !ownReservation) return;
        try {
          await port.invokeMethod<dynamic>('srForgetReservation', {
            'reservation': reservation.id,
          });
        } catch (_) {}
      }

      late _Token guard;
      try {
        guard = await _write(connection);
      } catch (_) {
        await connection.close();
        rethrow;
      }
      var registered = false;
      try {
        final result = await port.invokeMethod<dynamic>(method, arguments);
        final id = (result as Map)['id']!;
        if (map.containsKey(id)) {
          await guard.close();
          await connection.close();
          if (borrowRecord != null) {
            await _call('dbRelease', {'token': borrowRecord});
          }
          await forget();
        } else {
          // Record the actual SQLite handle before a lease release can fail.
          // It must remain protected/closeable until the real backend ACK.
          final handle = _Handle(connection)
            ..transaction = guard
            ..borrowRecord = borrowRecord;
          map[id] = handle;
          registered = true;
          // Tie the native connection lease to this helper db id, so a
          // destroyed engine's handle can be closed by its helper and only
          // then released (reclaim). An untagged lease stays fail-closed.
          final host = result['srHost'];
          final tagToken = connection.id ?? borrowRecord;
          // Without a native lease (non-Android) there is nothing to retag; otherwise the reservation is
          // forgotten only once the lease names the handle itself.
          var retagged = !DatabaseStorage._native || tagToken == null;
          if (DatabaseStorage._native && tagToken != null && host is String) {
            try {
              await _call('dbTag', {
                'token': tagToken,
                'hostId': host,
                'sqliteId': id,
              });
              retagged = true;
            } catch (_) {}
          }
          if (retagged) await forget();
          connection.borrowed?.handles[(backend, id)] = () async {
            await _invoke(backend, 'closeDatabase', {'id': id});
          };
          await guard.close();
          handle.transaction = null;
        }
        return result;
      } catch (_) {
        if (!registered) {
          await guard.close();
          await connection.close();
          if (borrowRecord != null) {
            try {
              await _call('dbRelease', {'token': borrowRecord});
            } catch (_) {}
          }
          await forget();
        }
        rethrow;
      }
    }
    final id = args['id'];
    final h = map[id];
    if (h == null) return port.invokeMethod<dynamic>(method, arguments);
    final darwin = Platform.isIOS && !debugNativeBridge;
    if (method == 'closeDatabase') {
      // Darwin already gates preparation and joins helper cleanup in its
      // transport wrapper. Other transports use this handle's own barrier.
      if (darwin) return _closeHandle(backend, port, map, id, h, arguments);
      if (h.close case final pending?) return pending;
      h.closing = true;
      final closing = Future.microtask(
        () => _closeHandle(backend, port, map, id, h, arguments),
      );
      h.close = closing;
      try {
        return await closing;
      } finally {
        h.close = null;
      }
    }
    if (h.closing) throw const DatabaseStorageBusy();
    final done = darwin ? null : Completer<void>();
    if (done != null) h.activeCalls.add(done.future);
    try {
      return await _invokeHandleSql(port, method, arguments, args, h);
    } finally {
      if (done != null) {
        h.activeCalls.remove(done.future);
        done.complete();
      }
    }
  }

  static Future<dynamic> _closeHandle(
    DatabaseFactory backend,
    SqfliteInvokeHandler port,
    Map<Object, _Handle> map,
    Object? id,
    _Handle h,
    Object? arguments,
  ) async {
    if (!h.rawCloseAcknowledged) {
      h.rawCloseResult = await port.invokeMethod<dynamic>(
        'closeDatabase',
        arguments,
      );
      h.rawCloseAcknowledged = true;
    }
    final afterClose = Zone.current[_darwinClosed] as Future<void> Function()?;
    if (afterClose != null) await afterClose();
    if (h.activeCalls.isNotEmpty) await Future.wait(h.activeCalls.toList());
    Future<void> release() async {
      for (final guard in h.pendingWriteReleases.toList()) {
        await h.releaseWrite(guard);
      }
      await h.transaction?.close();
      for (final g in h.cursors.values) {
        await g.close();
      }
      await h.connection.close();
      if (h.borrowRecord != null) {
        await _call('dbRelease', {'token': h.borrowRecord});
      }
    }

    try {
      await release();
    } on PlatformException {
      if (!h.canRetryRelease) rethrow;
      // dbRelease is idempotent, including when native acted but the reply
      // was lost. Keep the ACK and tokens for the next exchange if it fails again.
      await release();
    }
    h.connection.borrowed?.handles.remove((backend, id));
    map.remove(id);
    return h.rawCloseResult;
  }

  static Future<dynamic> _invokeHandleSql(
    SqfliteInvokeHandler port,
    String method,
    Object? arguments,
    Map<String, Object?> args,
    _Handle h,
  ) async {
    await h.connection.check();
    if (h.closing) throw const DatabaseStorageBusy();
    final sql = (args['sql'] as String? ?? '').trimLeft().toUpperCase();
    final begin = RegExp(r'^BEGIN\b').hasMatch(sql),
        end = RegExp(r'^(COMMIT|ROLLBACK|END)\b').hasMatch(sql);
    final cursorId = args['cursorId'];
    final existing = h.transaction ?? h.cursors[cursorId];
    final guard = existing ?? await _write(h.connection);
    var retained = existing != null;
    try {
      if (h.closing) throw const DatabaseStorageBusy();
      final result = await _invokeSql(
        port,
        method,
        arguments,
        h.connection.family,
        canRetry: () => !h.closing,
        // Only a call that provably did nothing (Reviewer(sol) b21-c97b3db0 P1): one statement — a lone
        // BEGIN, or a single autocommit statement, which SQLite rolls back whole when it fails. A call
        // with several statements may have committed its first ones before the lock; it goes back to the
        // caller, as does anything inside a transaction, a batch or a cursor.
        retryable:
            _retryMethods.contains(method) &&
            cursorId == null &&
            (begin || h.transaction == null) &&
            isSingleSqlStatement(args['sql'] as String? ?? ''),
      );
      if (begin) {
        h.transaction = guard;
        retained = true;
        await _tag(guard, 'txn');
      }
      if (end && h.transaction != null) {
        await h.transaction!.close();
        h.transaction = null;
      }
      if (method == 'query' &&
          result is Map &&
          result['cursorId'] != null &&
          h.transaction == null) {
        h.cursors[result['cursorId']!] = guard;
        retained = true;
        // An unfinished cursor keeps its statement (and the file) open after a
        // plain close; reclaim cancels it by id first, or stays fail-closed.
        await _tag(guard, 'cursor', {
          'sqliteId': args['id'],
          'cursorId': result['cursorId'],
        });
      }
      if (method == 'queryCursorNext' &&
          (args['cancel'] == true ||
              result == null ||
              (result is Map && result['cursorId'] == null))) {
        final cursor = h.cursors.remove(cursorId);
        if (cursor != null) await h.releaseWrite(cursor);
      }
      return result;
    } finally {
      if (!retained) await h.releaseWrite(guard);
    }
  }
}

const _retryMethods = {'execute', 'insert', 'update', 'query'};

/// Whether [sql] holds exactly one statement: no further statement after a `;` outside string literals,
/// quoted names and comments. Conservative — a trigger body (`BEGIN ... ; ... END`) counts as several, so
/// it is never retried.
@visibleForTesting
bool isSingleSqlStatement(String sql) {
  var statements = 0, inStatement = false;
  var i = 0;
  while (i < sql.length) {
    final c = sql[i];
    if (c == '-' && i + 1 < sql.length && sql[i + 1] == '-') {
      final end = sql.indexOf('\n', i);
      i = end < 0 ? sql.length : end + 1;
      continue;
    }
    if (c == '/' && i + 1 < sql.length && sql[i + 1] == '*') {
      final end = sql.indexOf('*/', i + 2);
      if (end < 0) return false; // unterminated: not provably one statement
      i = end + 2;
      continue;
    }
    if (c == ';') {
      inStatement = false;
      i++;
      continue;
    }
    if (c.trim().isEmpty) {
      i++;
      continue;
    }
    if (!inStatement) {
      statements++;
      inStatement = true;
      if (statements > 1) return false;
    }
    final close = switch (c) {
      "'" => "'",
      '"' => '"',
      '`' => '`',
      '[' => ']',
      _ => null,
    };
    if (close != null) {
      var j = i + 1;
      while (true) {
        final k = sql.indexOf(close, j);
        if (k < 0) return false; // unterminated literal
        // '' inside a literal (and "" / `` inside a name) is an escaped quote
        if (close != ']' && k + 1 < sql.length && sql[k + 1] == close) {
          j = k + 2;
          continue;
        }
        i = k + 1;
        break;
      }
      continue;
    }
    i++;
  }
  return statements == 1;
}

/// SQL that waited out busy_timeout on a lock may be held by a destroyed
/// engine's uncommitted transaction (its helper isolate lives on). Reclaim
/// once — only that engine's handles, closed by its own helper — and retry.
Future<dynamic> _invokeSql(
  SqfliteInvokeHandler port,
  String method,
  Object? arguments,
  String family, {
  required bool retryable,
  required bool Function() canRetry,
}) async {
  try {
    final pending = port.invokeMethod<dynamic>(method, arguments);
    (Zone.current[_darwinDispatched] as void Function()?)?.call();
    return await pending;
  } catch (e) {
    // Only a statement that did nothing before it hit the lock is retried, once: an autocommit
    // single statement or the BEGIN of a transaction. Inside a transaction or a batch the error goes
    // back to the caller (the transaction rolls back) — a retry there could repeat earlier writes.
    if (!retryable || !_isLocked(e) || !canRetry()) rethrow;
    if (!await DatabaseStorage._reclaim(family)) rethrow;
    if (!canRetry()) rethrow;
    return port.invokeMethod<dynamic>(method, arguments);
  }
}

bool _isLocked(Object e) {
  if (e is DatabaseException) {
    final code = e.getResultCode();
    if (code == 5 || code == 6) return true;
  }
  final text = e.toString();
  return text.contains('database is locked') || text.contains('SQLITE_BUSY');
}

class _CoordinatedFactory with SqfliteDatabaseFactoryMixin {
  _CoordinatedFactory(this.backend);
  final DatabaseFactory backend;
  @override
  Future<T> invokeMethod<T>(String method, [Object? arguments]) async =>
      (await DatabaseStorage._invoke(backend, method, arguments)) as T;
  @override
  Future<String> getDatabasesPath() => backend.getDatabasesPath();
  @override
  Future<void> setDatabasesPath(String? path) async {
    if (path != null) {
      await backend.setDatabasesPath(path);
    } else if (backend is SqfliteDatabaseFactoryMixin) {
      (backend as SqfliteDatabaseFactoryMixin).setDatabasesPathOrNull(null);
    } else {
      throw UnsupportedError('nullable_database_path');
    }
  }

  @override
  Future<T> wrapDatabaseException<T>(Future<T> Function() action) =>
      backend is SqfliteDatabaseFactory
      ? (backend as SqfliteDatabaseFactory).wrapDatabaseException(action)
      : action();
}
