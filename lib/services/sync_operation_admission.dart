import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show mapEquals, visibleForTesting;
import '../community/community_store.dart';
import 'package:sqflite/sqflite.dart';

part 'account_change_guard.dart';

class _SyncOwner {
  final leaseId = newUuidV4();
  bool lost = false;
  String generation = '0';
  String authGeneration = '0';
  Map<String, Object?>? context;
  CommunityStore? store;
  bool Function()? stopRequested;
  Future<void> Function()? validateScope;
  void Function()? onProgress;
}

/// Exact admission token/work-generation check on the caller's executor.
/// No secure storage, lease renewal, or network I/O inside the transaction.
class AccountOpFence {
  AccountOpFence._(this._owner);
  final _SyncOwner _owner;
  String get token => _owner.leaseId;
  String get generation => _owner.generation;
  String get authGeneration => _owner.authGeneration;
  Future<bool> current(DatabaseExecutor executor) async {
    final store = _owner.store;
    if (store == null ||
        _owner.lost ||
        _owner.stopRequested?.call() == true ||
        !identical(SyncOperationAdmission._owner, _owner)) {
      return false;
    }
    if (executor is Transaction && !identical(executor.database, store.db)) {
      return false;
    }
    if ((await store.meta('work_generation', executor) ?? '0') != generation) {
      return false;
    }
    final leases = await executor.query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: ['personal_sync', token, isoUtc(DateTime.now())],
    );
    return leases.length == 1 && !_owner.lost;
  }
}

/// Manual sync and inbox drain share an owner. A drain may call its fallback
/// inside the same zone without acquiring its own admission twice.
class SyncOperationAdmission {
  /// 동기화 잠금(`personal_sync` lease) 유효 시간. 1분마다 연장한다. 동기화 중 앱이 강제 종료되면 이 시간이 지나야
  /// 다음 동기화가 시작된다 — 2026-10-25 사용자 결정으로 10분 → 5분.
  static const leaseDuration = Duration(minutes: 5);

  /// 다른 작업이 동기화 잠금을 쥐고 있을 때 남은 시간(없으면 null). 이 앱 프로세스에서 동기화가 돌고 있으면
  /// 실제로 진행 중이므로 null 이다. 그 밖에는 다른 isolate 의 동기화도 1분마다 연장하므로 '진행 중'과
  /// '비정상 종료 뒤 남은 잠금'을 구분할 수 없다 — 안내는 남은 시간 기준으로 한다.
  static Future<Duration?> busyRemaining({
    Future<CommunityStore> Function()? openStore,
  }) async {
    if (_owner != null) return null;
    try {
      final store = await (openStore?.call() ?? CommunityStore.open());
      final rows = await store.db.query(
        'leases',
        columns: ['until'],
        where: 'name=?',
        whereArgs: ['personal_sync'],
      );
      if (rows.isEmpty) return null;
      final until = DateTime.tryParse(rows.first['until'] as String? ?? '');
      if (until == null) return null;
      final left = until.difference(DateTime.now());
      return left > Duration.zero ? left : null;
    } catch (_) {
      return null;
    }
  }

  /// 동기화를 시작하지 못했을 때 사용자에게 보일 안내. 남은 시간을 분 단위로 올림해 알린다.
  static String busyMessage(Duration? remaining) {
    if (remaining == null) {
      return '다른 동기화가 진행 중입니다. 끝나면 다시 눌러 주세요.';
    }
    final minutes = (remaining.inSeconds / 60).ceil().clamp(1, 60);
    return '다른 동기화가 진행 중이거나 이전 동기화를 정리하고 있습니다. 약 $minutes분 뒤 다시 눌러 주세요.';
  }

  static final _ownerKey = Object();
  static _SyncOwner? _owner;
  static bool get hasOwner => _owner != null;
  static bool get cancelled {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    return owner != null && (owner.lost || owner.stopRequested?.call() == true);
  }

  static void reportProgress() =>
      (Zone.current[_ownerKey] as _SyncOwner?)?.onProgress?.call();

  /// Check after external awaits, and inside a transaction before publication.
  static Future<void> checkOwnership({DatabaseExecutor? executor}) async {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    if (owner == null) return;
    if (cancelled) throw StateError('sync_cancelled');
    if (executor == null) await owner.validateScope?.call();
    if (owner.context != null) {
      final ctx = await (executor ?? owner.store!.db).query(
        'context',
        where: "id=1 AND state='active'",
      );
      // 게이트의 일시 비활성화(poll 의 503·쿨다운)는 동기화를 끊지 않는다 — 그 처리는 capture 의 offline 경로에 맡긴다.
      // 식별 필드가 다를 때와 work_generation 변경만 실패로 본다.
      if (ctx.isNotEmpty &&
          ![
            'contributor_fingerprint',
            'connection_id',
            'writer_epoch',
            'consent_grant_id',
            'dataset_key',
          ].every((k) => ctx.first[k] == owner.context![k])) {
        owner.lost = true;
        throw StateError('sync_context_changed');
      }
    }
    final gen = await owner.store!.meta('work_generation', executor);
    if ((gen ?? '0') != owner.generation) {
      owner.lost = true;
      throw StateError('sync_generation_changed');
    }
    if ((await owner.store!.meta('community_auth_generation', executor) ??
            '0') !=
        owner.authGeneration) {
      owner.lost = true;
      throw StateError('sync_auth_generation_changed');
    }
    if (await owner.store!.meta(
          'community_auth_transition_pending',
          executor,
        ) !=
        null) {
      owner.lost = true;
      throw StateError('sync_auth_transition_pending');
    }
    final rows = await (executor ?? owner.store!.db).query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: ['personal_sync', owner.leaseId, isoUtc(DateTime.now())],
    );
    if (rows.isEmpty || cancelled) {
      owner.lost = true;
      throw StateError('sync_ownership_lost');
    }
  }

  /// Keep the admission lease locked while publishing to the separate personal DB.
  /// A different isolate cannot acquire ownership between the check and write.
  static Future<T> protectWrite<T>(Future<T> Function() body) async {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    if (owner == null) return body();
    await owner.validateScope?.call();
    return owner.store!.transaction((tx) async {
      await checkOwnership(executor: tx);
      return body();
    });
  }

  static Future<void> cancelAll(CommunityStore store) async {
    _owner?.lost = true;
    await store.transaction((tx) async {
      final gen =
          int.tryParse(await store.meta('work_generation', tx) ?? '0') ?? 0;
      await store.setMeta('work_generation', '${gen + 1}', tx);
    });
  }

  /// Separate admission: even a caller inside an existing sync must yield.
  static AccountOpFence? operationFence(CommunityStore store) {
    final local =
        Zone.current[_ownerKey] as _SyncOwner? ??
        AccountChangeGuard.current?._owner;
    if (local == null ||
        !identical(local, _owner) ||
        !identical(local.store, store)) {
      return null;
    }
    return AccountOpFence._(local);
  }

  /// Only authentication may reuse an account-change zone. Ordinary sync run()
  /// and runAccountChange() retain their original admission policy.
  static Future<T> runIdentity<T>(
    Future<T> Function() body,
    T busy, {
    Future<CommunityStore> Function()? openStore,
  }) async {
    final guard = AccountChangeGuard.current;
    if (guard != null && identical(guard._owner, _owner) && !guard._ended) {
      return runZoned(body, zoneValues: {_ownerKey: _owner});
    }
    return run(body, busy, openStore: openStore);
  }

  static Future<T> runAccountChange<T>(
    Future<T> Function(AccountChangeGuard guard) body,
    T busy, {
    required Future<void> Function() refreshScope,
    required void Function() checkMemory,
    Future<CommunityStore> Function()? openStore,
    Duration heartbeatInterval = const Duration(minutes: 1),
  }) async {
    if (_owner != null) return busy;
    final owner = _SyncOwner();
    _owner = owner;
    CommunityStore? store;
    Timer? heartbeat;
    AccountChangeGuard? guard;
    Object? failure;
    try {
      await refreshScope();
      checkMemory();
      store = await (openStore?.call() ?? CommunityStore.open());
      owner.store = store;
      guard = AccountChangeGuard._(owner, refreshScope, checkMemory);
      // Acquire the token and pin its generation/context in one transaction.
      // Otherwise a cancellation between acquire and snapshot could be adopted.
      final acquired = await store.transaction((tx) async {
        checkMemory();
        final now = DateTime.now();
        final leases = await tx.query(
          'leases',
          where: 'name=?',
          whereArgs: ['personal_sync'],
        );
        if (leases.isNotEmpty &&
            leases.single['owner'] != owner.leaseId &&
            (leases.single['until'] as String).compareTo(isoUtc(now)) > 0) {
          return false;
        }
        await tx.insert('leases', {
          'name': 'personal_sync',
          'owner': owner.leaseId,
          'until': isoUtc(now.add(leaseDuration)),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        owner.generation = await store!.meta('work_generation', tx) ?? '0';
        owner.authGeneration =
            await store!.meta('community_auth_generation', tx) ?? '0';
        final rows = await tx.query('context', where: 'id=1');
        guard!._context = rows.isEmpty ? null : Map.of(rows.single);
        guard._dataset = await store!.meta('local_dataset_id', tx) ?? '';
        checkMemory();
        return true;
      });
      if (!acquired) return busy;
      var renewing = false;
      final ownedStore = store;
      heartbeat = Timer.periodic(heartbeatInterval, (_) async {
        if (renewing || owner.lost) return;
        renewing = true;
        try {
          if (!await ownedStore.renewLease(
            'personal_sync',
            owner.leaseId,
            leaseDuration,
          )) {
            owner.lost = true;
          }
        } catch (_) {
          owner.lost = true;
        } finally {
          renewing = false;
        }
      });
      final ownedGuard = guard;
      return await runZoned(() async {
        await ownedGuard.check();
        return body(ownedGuard);
      }, zoneValues: {AccountChangeGuard._zoneKey: ownedGuard});
    } catch (e) {
      failure = e;
      rethrow;
    } finally {
      heartbeat?.cancel();
      if (guard != null) guard._ended = true;
      try {
        if (store != null) {
          await store.releaseLease('personal_sync', owner.leaseId);
        }
      } catch (_) {
        if (failure == null) rethrow;
      } finally {
        if (identical(_owner, owner)) _owner = null;
      }
    }
  }

  static Future<T> run<T>(
    Future<T> Function() body,
    T busy, {
    Future<CommunityStore> Function()? openStore,
    bool Function()? stopRequested,
    Future<void> Function()? validateScope,
    void Function()? onProgress,
  }) async {
    if (_owner != null) {
      if (identical(Zone.current[_ownerKey], _owner)) return body();
      return busy;
    }
    final owner = _SyncOwner()
      ..stopRequested = stopRequested
      ..validateScope = validateScope
      ..onProgress = onProgress;
    _owner = owner;
    CommunityStore? store;
    Timer? heartbeat;
    try {
      store = await (openStore?.call() ?? CommunityStore.open());
      owner.store = store;
      owner.generation = await store.meta('work_generation') ?? '0';
      owner.authGeneration =
          await store.meta('community_auth_generation') ?? '0';
      owner.context = await store.activeContext();
      if (!await store.acquireLease(
        'personal_sync',
        owner.leaseId,
        leaseDuration,
      )) {
        return busy;
      }
      final ownedStore = store;
      heartbeat = Timer.periodic(const Duration(minutes: 1), (_) async {
        try {
          if (!await ownedStore.renewLease(
            'personal_sync',
            owner.leaseId,
            leaseDuration,
          )) {
            owner.lost = true;
          }
        } catch (_) {
          owner.lost = true;
        }
      });
      return await runZoned(body, zoneValues: {_ownerKey: owner});
    } finally {
      heartbeat?.cancel();
      try {
        if (store != null) {
          await store.releaseLease('personal_sync', owner.leaseId);
        }
      } finally {
        if (identical(_owner, owner)) _owner = null;
      }
    }
  }
}
