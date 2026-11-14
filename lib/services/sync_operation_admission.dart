import 'dart:async';
import '../community/ownership/admission.dart';
import '../community/auth/authorized_sql.dart' show AuthSessionReader;
import '../community/auth/auth_commit_fence.dart';
import 'dart:convert';
import 'package:flutter/foundation.dart' show mapEquals, visibleForTesting;
import '../community/community_store.dart';
import 'package:sqflite/sqflite.dart';

part 'account_change_guard.dart';

enum SyncAdmissionReason { ownershipBlocked, communityBlocked }

class SyncAdmissionDenied implements Exception {
  const SyncAdmissionDenied(this.reason);
  final SyncAdmissionReason reason;
  static const ownershipMessage = '공유 업로드가 보류됐어요. 운영자에게 문의해 주세요.';
  @override
  String toString() => reason == SyncAdmissionReason.ownershipBlocked
      ? ownershipMessage
      : '계정이나 공유 동의를 확인해야 해요. 앱에서 다시 확인해 주세요.';
}

class _SyncOwner {
  final leaseId = newUuidV4();
  bool lost = false;
  bool ownershipStopRequested = false;
  String generation = '0';
  String? accessRevision;
  Map<String, Object?>? context;
  CommunityStore? store;
  bool Function()? stopRequested;
  Future<void> Function()? validateScope;
  void Function()? onProgress;

  /// 개인 수집 입장(runPersonal)으로 들어왔는가. 진행 중 검사에서 공유 전용
  /// 사유(revision·context)를 취소 조건으로 쓰지 않는다.
  bool personalOnly = false;
}

/// 개인 수집도 중단시키는 거부 사유(DB·local·안전신문고 계정·주인·버전 잠금).
/// 공유 전용 사유(서버 세션·동의·연결·공유 정지·연결·기기 확인)는 개인을 멈추지
/// 않는다. revision은 `AccessEvidence.reject`에서만 오르고 사유는
/// `access_explicit_denial_v1`에 따로 남으므로, 섞인 값을 통째로 무시하지 않고
/// 사유로 가른다. 공유 전용이 아닌 사유(모르는 값·비어 있음 포함)는 멈추는 쪽으로 둔다.
bool personalDenialStops(String? reason) {
  if (reason == null || reason.isEmpty) return true;
  final r = reason.replaceFirst(
    RegExp(r'^(gate:|invalidated:|status:|writer:)'),
    '',
  );
  // 아래만 공유 전용이다. 이 밖에 개인 보호 사유(db_owner_mismatch,
  // official_account_*, logout, ownership_*, update_required 등)와 모르는
  // 사유는 개인 수집을 중단시킨다.
  return !const {
    'kakao_required',
    'kakao_reauth_required',
    'auth_required',
    'login_required',
    'kakao_missing',
    'reauth_required',
    'consent_required',
    'consent_revoked',
    'consent_outdated',
    'revoke_pending',
    'suspended',
    'contributor_suspended',
    'writer_superseded',
    'connection_superseded',
    'connection_suspended',
    'needs_foreground',
  }.contains(r);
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
      return '다른 동기화가 진행 중이에요. 끝나면 다시 눌러 주세요.';
    }
    final minutes = (remaining.inSeconds / 60).ceil().clamp(1, 60);
    return '다른 동기화가 진행 중이거나 이전 동기화를 마무리하고 있어요. 약 $minutes분 뒤 다시 눌러 주세요.';
  }

  @visibleForTesting
  static AuthSessionReader? ownershipSessionsForTest;

  // D83: only a confirmed restriction of this authenticated account blocks
  // official sync. Unknown upload admission still follows existing local auth.
  static Future<bool> _ownershipBlocked(CommunityStore store) async =>
      (await ownershipUploadAdmission(
        store: store,
        sessions: ownershipSessionsForTest,
      )).reason ==
      OwnershipAdmissionReason.ownershipBlocked;

  static Future<void> _refreshOwnershipStop(_SyncOwner owner) async {
    if (await _ownershipBlocked(owner.store!)) {
      owner.ownershipStopRequested = true;
    }
  }

  static final _ownerKey = Object();
  static _SyncOwner? _owner;
  static bool get hasOwner => _owner != null;
  static bool get ownsCurrentSync =>
      _owner != null && identical(Zone.current[_ownerKey], _owner);
  static AccountTransitionAdmission? transitionAdmission(CommunityStore store) {
    final guard = AccountChangeGuard.current;
    if (guard == null ||
        guard._ended ||
        !identical(guard._owner, _owner) ||
        !identical(guard.store, store)) {
      return null;
    }
    return AccountTransitionAdmission._(guard);
  }

  static AccountOpFence? accountFence(
    CommunityStore store,
    AuthCommitFence auth,
    AuthTicket ticket,
  ) {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    if (owner == null ||
        !identical(owner, _owner) ||
        !identical(owner.store, store) ||
        !identical(auth.store, store)) {
      return null;
    }
    return AccountOpFence._(owner, auth, ticket);
  }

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
    if (executor == null) await _refreshOwnershipStop(owner);
    if (cancelled) throw StateError('sync_cancelled');
    if (executor == null) await owner.validateScope?.call();
    if (owner.context != null) {
      final ctx = await (executor ?? owner.store!.db).query(
        'context',
        where: "id=1 AND state='active'",
      );
      // 게이트의 일시 비활성화(poll 의 503·쿨다운)는 동기화를 끊지 않는다 — 그 처리는 capture 의 offline 경로에 맡긴다.
      // 식별 필드가 다를 때와 work_generation 변경만 실패로 본다.
      if (ctx.isNotEmpty) {
        if (owner.personalOnly) {
          // 개인 수집은 공식 계정 바인딩(dataset_key)만 본다. 공유 연결의
          // grant·connection·epoch·카카오 지문 churn은 개인을 멈추지 않는다
          // ("카카오에서 철회해도 개인 계속").
          if (ctx.first['dataset_key'] != owner.context!['dataset_key']) {
            owner.lost = true;
            throw StateError('sync_context_changed');
          }
        } else if (![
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
    }
    if (owner.accessRevision != null) {
      final currentRevision =
          await owner.store!.meta('access_denial_revision_v1', executor) ??
          '0';
      if (currentRevision != owner.accessRevision) {
        var endsRun = true;
        if (owner.personalOnly) {
          // revision은 공유 전용 사유로도 오른다. 사유를 가려 공유 사유면
          // 그 지점을 다시 기준으로 삼고 계속한다. 개인 사유면 중단한다.
          final reason = await owner.store!.meta(
            'access_explicit_denial_v1',
            executor,
          );
          if (!personalDenialStops(reason)) {
            owner.accessRevision = currentRevision;
            endsRun = false;
          }
        }
        if (endsRun) {
          owner.lost = true;
          throw StateError('sync_access_denied');
        }
      }
    }
    final gen = await owner.store!.meta('work_generation', executor);
    if ((gen ?? '0') != owner.generation) {
      owner.lost = true;
      throw StateError('sync_generation_changed');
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
    await _refreshOwnershipStop(owner);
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
  }) => _run(
    body,
    busy,
    personalOnly: false,
    openStore: openStore,
    stopRequested: stopRequested,
    validateScope: validateScope,
    onProgress: onProgress,
  );

  /// 개인 수집·저장용 입장. 공유 서버의 명시적 거부(`access_explicit_denial_v1`)는
  /// 개인 작업을 거절하지 않는다(서버 세션·동의·공유 정지는 공유만 제한).
  /// 개인 작업의 중복 실행·DB 범위·공식 계정 변경 방지는 그대로 둔다.
  /// 소유권 확인(확정된 중복 차단)은 양쪽에 둔다 — 서버에 묻지 않고 로컬 판정만 쓴다.
  static Future<T> runPersonal<T>(
    Future<T> Function() body,
    T busy, {
    Future<CommunityStore> Function()? openStore,
    bool Function()? stopRequested,
    Future<void> Function()? validateScope,
    void Function()? onProgress,
  }) => _run(
    body,
    busy,
    personalOnly: true,
    openStore: openStore,
    stopRequested: stopRequested,
    validateScope: validateScope,
    onProgress: onProgress,
  );

  static Future<T> _run<T>(
    Future<T> Function() body,
    T busy, {
    required bool personalOnly,
    Future<CommunityStore> Function()? openStore,
    bool Function()? stopRequested,
    Future<void> Function()? validateScope,
    void Function()? onProgress,
  }) async {
    if (_owner != null) {
      if (identical(Zone.current[_ownerKey], _owner)) {
        await checkOwnership();
        return body();
      }
      return busy;
    }
    final owner = _SyncOwner()
      ..validateScope = validateScope
      ..onProgress = onProgress
      ..personalOnly = personalOnly;
    owner.stopRequested = () =>
        owner.ownershipStopRequested || stopRequested?.call() == true;
    _owner = owner;
    CommunityStore? store;
    Timer? heartbeat;
    try {
      store = await (openStore?.call() ?? CommunityStore.open());
      owner.store = store;
      if (!personalOnly &&
          await store.meta('access_explicit_denial_v1') != null) {
        throw const SyncAdmissionDenied(SyncAdmissionReason.communityBlocked);
      }
      if (await _ownershipBlocked(store)) {
        throw const SyncAdmissionDenied(SyncAdmissionReason.ownershipBlocked);
      }
      owner.generation = await store.meta('work_generation') ?? '0';
      owner.accessRevision =
          await store.meta('access_denial_revision_v1') ?? '0';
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

/// #23 admission ownership only. No second authentication generation exists.
class AccountTransitionAdmission {
  AccountTransitionAdmission._(this._guard);
  final AccountChangeGuard _guard;
  Future<bool> current(Transaction tx) async {
    final o = _guard._owner;
    if (_guard._ended ||
        o.lost ||
        !identical(SyncOperationAdmission._owner, o) ||
        !identical(AccountChangeGuard.current, _guard) ||
        !identical(tx.database, _guard.store.db)) {
      return false;
    }
    if ((await _guard.store.meta('work_generation', tx) ?? '0') !=
        o.generation) {
      return false;
    }
    return (await tx.query(
          'leases',
          where: 'name=? AND owner=? AND until>?',
          whereArgs: ['personal_sync', o.leaseId, isoUtc(DateTime.now())],
        )).length ==
        1;
  }
}

/// SQL-only composition of existing lease/work generation and the canonical
/// AuthTicket. Reusable only in the same live sync zone; no cached auth counter.
class AccountOpFence {
  AccountOpFence._(this._owner, this.auth, this.ticket);
  final _SyncOwner _owner;
  final AuthCommitFence auth;
  final AuthTicket ticket;
  Future<void> requireInTx(Transaction tx, AuthWriteContext context) async {
    if (!identical(Zone.current[SyncOperationAdmission._ownerKey], _owner) ||
        !identical(SyncOperationAdmission._owner, _owner) ||
        _owner.lost ||
        !identical(tx.database, auth.store.db)) {
      throw const AuthFenceWait('account_ownership_lost');
    }
    await SyncOperationAdmission.checkOwnership(executor: tx);
    await auth.requireAuthInTx(tx, ticket, context);
  }
}
