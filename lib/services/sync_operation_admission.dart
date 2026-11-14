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

  /// 정상 수집 zone인가. 계정 변경 가드(runAccountChange)의 owner는 SQL 참가권을
  /// 발급하지 않는다.
  bool collectionZone = false;

  /// 수집 종료·취소가 시작됐는가. 신규 SQL 참가는 봉쇄하고 등록된 것만 join한다.
  bool sealed = false;

  /// 등록된 짧은 SQL 참가. 수집 종료 때 join한다(HTTP 전체는 기다리지 않는다).
  final List<Future<void>> pendingSql = [];
}

/// 현재 normal 수집 owner만 발급하는 process-local opaque SQL 참가권.
///
/// private 생성자라 외부에서 만들 수 없다. 원 owner·lease token·세대·접근
/// revision·DB scope에 묶인다. lease 읽기만으로 합류권을 추정하지 않는다.
/// AccountChangeGuard·다른 isolate·소멸한 owner의 참가권은 발급하지 않는다.
/// DB·WorkManager 입력에 serialize하지 않는다(메모리 수명).
final class SyncSqlParticipation {
  SyncSqlParticipation._(
    this._owner,
    this._leaseId,
    this._generation,
    this._accessRevision,
    this._context,
  );

  final _SyncOwner _owner;
  final String _leaseId;
  final String _generation;
  final String? _accessRevision;
  final Map<String, Object?>? _context;

  /// 원 owner가 살아 있고 봉쇄되지 않았는가(현재 값 기준, 검사는 실행 때 다시 한다).
  bool get isLive =>
      identical(SyncOperationAdmission._owner, _owner) &&
      !_owner.lost &&
      !_owner.sealed;

  /// 참가권의 짧은 SQL만 원 owner zone에서 실행한다. HTTP는 참가하지 않는다.
  ///
  /// 실행 전에 원 owner·lease·세대·revision·scope가 현재인지 확인하고, 짧은
  /// 참가 Future를 등록한 뒤 CONTROL의 검증된 SQL만 실행한다. 현재 uploader의
  /// AuthExecutionContext zone 값은 보존하고 원 sync-owner key만 교체한다.
  /// 원 token으로 lease를 갱신·해제하거나 일반 수집을 시작할 권한은 없다.
  /// 실패는 그대로 호출자에게 전달한다(공유 서버 거절을 개인 수집 취소로 바꾸지
  /// 않는다 — owner.lost를 세우지 않는다).
  /// 참가 callback은 SQL-only 계약이다. 임의 async body를 owner zone에 넣는
  /// 공개 escape가 아니다 — CONTROL의 preflight/atomic 경로만 소비한다.
  /// 무효(stale) 참가권은 다른 owner나 독립 입장으로 자동 fallback하지 않는다.
  /// 모든 실패는 비동기로 전달한다(호출자는 await 자리에 try/catch를 둔다).
  Future<T> runSql<T>(Future<T> Function() sqlOnly) {
    final owner = _owner;
    return Future(() => _runSqlAsync(owner, sqlOnly));
  }

  Future<T> _runSqlAsync<T>(
    _SyncOwner owner,
    Future<T> Function() sqlOnly,
  ) async {
    final store = owner.store;
    if (store == null ||
        !identical(SyncOperationAdmission._owner, owner) ||
        owner.lost ||
        owner.sealed ||
        !owner.collectionZone) {
      throw StateError('sync_participation_ended');
    }
    await SyncOperationAdmission._requireParticipationScope(owner, this, null);
    // 여기부터 등록까지 await이 없다 — 같은 isolate에서 원자적이다.
    // 봉쇄 뒤의 신규 참가는 막고, 이미 시작된 실행은 반드시 등록한다.
    if (owner.sealed ||
        owner.lost ||
        !identical(SyncOperationAdmission._owner, owner)) {
      throw StateError('sync_participation_ended');
    }
    late final Future<T> execution;
    execution = runZoned(
      sqlOnly,
      zoneValues: {SyncOperationAdmission._ownerKey: owner},
    );
    final tracked = execution.then<void>((_) {}, onError: (_) {});
    // 추적 slot만 settle한다(끝남 표시). 원 execution의 오류는 그대로 두어
    // caller의 await가 받는다. seal의 join은 실패한 SQL도 끝난 것으로 센다.
    owner.pendingSql.add(tracked);
    try {
      return await execution;
    } finally {
      owner.pendingSql.remove(tracked);
    }
  }

  /// 원 DB·원 owner·취소·work_generation·접근거절 revision·공유 scope를 그 tx
  /// 안에서 검증한다. 새 owner의 현재값으로 원 evidence를 바꾸지 않으며,
  /// 실패해도 owner.lost를 세우지 않는다.
  Future<void> requireInTx(Transaction tx) {
    final owner = _owner;
    if (!identical(SyncOperationAdmission._owner, owner) ||
        owner.lost ||
        !owner.collectionZone) {
      throw StateError('sync_participation_ended');
    }
    if (SyncOperationAdmission.cancelled) {
      throw StateError('sync_cancelled');
    }
    return SyncOperationAdmission._requireParticipationScope(owner, this, tx);
  }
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
      ..personalOnly = personalOnly
      ..collectionZone = true;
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
      // 신규 SQL 참가를 먼저 봉쇄하고, 이미 등록된 짧은 SQL만 join한다.
      // raw HTTP 전체는 기다리지 않는다.
      owner.sealed = true;
      try {
        await Future.wait(owner.pendingSql.toList());
      } catch (_) {
        // 참가 실패는 uploader의 보존/대기 결과로 이미 전달됐다.
      }
      try {
        if (store != null) {
          await store.releaseLease('personal_sync', owner.leaseId);
        }
      } finally {
        if (identical(_owner, owner)) _owner = null;
      }
    }
  }

  /// 현재 normal 수집 owner만 SQL 참가권을 발급한다. 계정 변경 가드·다른
  /// isolate·소멸한 owner·봉쇄된 owner에게는 발급하지 않는다.
  /// lease 읽기만으로 합류권을 추정하지 않는다.
  static SyncSqlParticipation? issueSqlParticipation() {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    if (owner == null ||
        !identical(_owner, owner) ||
        owner.lost ||
        owner.sealed ||
        !owner.collectionZone ||
        owner.store == null) {
      return null;
    }
    return SyncSqlParticipation._(
      owner,
      owner.leaseId,
      owner.generation,
      owner.accessRevision,
      owner.context == null ? null : Map.of(owner.context!),
    );
  }

  /// 참가권의 짧은 SQL만 원 owner zone에서 실행한다. HTTP는 참가하지 않는다.
  ///
  /// 실행 전에 원 owner·lease·세대·revision·scope가 현재인지 확인하고, 짧은
  /// 참가 Future를 등록한 뒤 CONTROL의 검증된 SQL만 실행한다. 원 token으로
  /// lease를 갱신·해제하거나 일반 수집을 시작할 권한은 없다.
  /// 실패는 그대로 호출자에게 전달한다(공유 서버 거절을 개인 수집 취소로 바꾸지
  /// 않는다 — owner.lost를 세우지 않는다).
  /// 참가 callback은 SQL-only 계약이다. 임의 async body를 owner zone에 넣는
  /// 공개 escape가 아니다 — CONTROL의 preflight/atomic 경로만 소비한다.
  static Future<T> runSql<T>(
    SyncSqlParticipation participation,
    Future<T> Function(Transaction tx) sql,
  ) async {
    final owner = participation._owner;
    final store = owner.store;
    if (store == null ||
        !identical(_owner, owner) ||
        owner.lost ||
        owner.sealed ||
        !owner.collectionZone) {
      throw StateError('sync_participation_ended');
    }
    await _requireParticipationScope(owner, participation, null);
    final execution = runZoned(
      () => store.transaction((tx) async {
        await requireInTx(tx, participation);
        return sql(tx);
      }),
      zoneValues: {_ownerKey: owner},
    );
    final tracked = execution.then<void>((_) {});
    // 봉쇄와 등록 사이에는 await이 없다 — 같은 isolate에서 원자적이다.
    if (owner.sealed || owner.lost || !identical(_owner, owner)) {
      throw StateError('sync_participation_ended');
    }
    owner.pendingSql.add(tracked);
    try {
      return await execution;
    } finally {
      owner.pendingSql.remove(tracked);
    }
  }

  /// 원 DB·원 owner·취소·work_generation·접근거절 revision·공유 scope를 같은
  /// transaction 안에서 검사한다. 새 owner의 현재값으로 원 evidence를 바꾸지
  /// 않으며, 실패해도 owner.lost를 세우지 않는다.
  static Future<void> requireInTx(
    Transaction tx,
    SyncSqlParticipation participation,
  ) async {
    final owner = participation._owner;
    if (!identical(_owner, owner) || owner.lost || !owner.collectionZone) {
      throw StateError('sync_participation_ended');
    }
    if (cancelled) throw StateError('sync_cancelled');
    await _requireParticipationScope(owner, participation, tx);
  }

  /// 참가권의 원 scope가 현재와 같은지 확인한다(공유 쓰기이므로 엄격 — 공유 전용
  /// 사유라도 revision이 바뀌면 참가하지 않는다).
  static Future<void> _requireParticipationScope(
    _SyncOwner owner,
    SyncSqlParticipation participation,
    DatabaseExecutor? executor,
  ) async {
    final store = owner.store;
    if (store == null) throw StateError('sync_participation_ended');
    final db = executor ?? store.db;
    final leases = await db.query(
      'leases',
      where: 'name=? AND owner=? AND until>?',
      whereArgs: ['personal_sync', participation._leaseId, isoUtc(DateTime.now())],
    );
    if (leases.isEmpty) throw StateError('sync_participation_scope_changed');
    if ((await store.meta('work_generation', executor) ?? '0') !=
        participation._generation) {
      throw StateError('sync_participation_scope_changed');
    }
    if ((await store.meta('access_denial_revision_v1', executor) ?? '0') !=
        (participation._accessRevision ?? '0')) {
      throw StateError('sync_participation_scope_changed');
    }
    if (participation._context != null) {
      final ctx = await db.query(
        'context',
        where: "id=1 AND state='active'",
      );
      if (ctx.isEmpty ||
          ![
            'contributor_fingerprint',
            'connection_id',
            'writer_epoch',
            'consent_grant_id',
            'dataset_key',
          ].every((k) => ctx.first[k] == participation._context![k])) {
        throw StateError('sync_participation_scope_changed');
      }
    }
  }

  /// HTTP 실행용: private sync-owner zone 값만 분리한다. 원 `_owner` static이나
  /// DB lease를 지우지 않고, 원 operation의 로그·취소 scope를 잃지 않는다.
  /// HTTP 실행 중에는 collection owner 재진입권이 없다(`ownsCurrentSync=false`).
  static Future<T> runDetached<T>(Future<T> Function() body) {
    if (Zone.current[_ownerKey] == null) return body();
    return runZoned(body, zoneValues: {_ownerKey: null});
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
