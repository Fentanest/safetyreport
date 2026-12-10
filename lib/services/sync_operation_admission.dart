import '../community/auth/fence_facts.dart';
import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;
import '../community/ownership/admission.dart';
import '../community/auth/authorized_sql.dart' show AuthSessionReader;
import '../community/auth/auth_commit_fence.dart';
import 'dart:convert';
import 'package:flutter/foundation.dart'
    show Listenable, ValueNotifier, mapEquals, visibleForTesting;
import '../community/community_store.dart';
import '../community/diagnostics/runtime_diagnostics.dart';
import '../community/lease_liveness.dart';
import 'package:sqflite/sqflite.dart';

part 'account_change_guard.dart';

enum SyncAdmissionReason { ownershipBlocked, communityBlocked }

class SyncAdmissionDenied implements Exception {
  const SyncAdmissionDenied(this.reason);
  final SyncAdmissionReason reason;
  static const ownershipMessage =
      '공유만 보류됐어요. 운영자에게 문의해 주세요. 신고 조회·동기화는 그대로 쓸 수 있어요.';
  @override
  String toString() => reason == SyncAdmissionReason.ownershipBlocked
      ? ownershipMessage
      : '계정이나 공유 동의를 확인해야 해요. 앱에서 다시 확인해 주세요.';
}

/// Diagnostic-only description of whoever refused an independent admission.
/// It carries closed names and a liveness judgement, never the lease owner's
/// pid, uuid or text.
class SyncAdmissionBusyFacts {
  const SyncAdmissionBusyFacts({
    required this.refusal,
    this.entry = AdmissionWorkEntry.unknown,
    this.shortSql,
    this.dead,
  });

  final AdmissionRefusalSource refusal;
  final AdmissionWorkEntry entry;
  final bool? shortSql;

  /// Existing `CommunityStore.isLeaseOwnerDead` answer. `false` means "not
  /// judged dead" (alive or unknown) — the existing API does not separate them.
  final bool? dead;
}

class _SyncOwner {
  // The suffix stays in the UUID segment, preserving the liveness format.
  _SyncOwner({this.shortSql = false})
    : leaseId = '${LeaseLiveness.system.mint()}${shortSql ? '-sql' : ''}',
      accountChange = false;

  _SyncOwner.accountChange()
    : leaseId = newUuidV4(),
      shortSql = false,
      accountChange = true;

  final String leaseId;
  final bool shortSql;
  final bool accountChange;
  final done = Completer<void>();
  final completionWaiters = <SendPort>[];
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
    this.diagnosticSequence,
  );

  final _SyncOwner _owner;
  final String _leaseId;
  final String _generation;
  final String? _accessRevision;
  final Map<String, Object?>? _context;

  /// Short process-local sequence used only to join this permit's diagnostic
  /// events. It is not an owner, lease or account identifier.
  final int diagnosticSequence;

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
  /// 동기 fast-fail(끝난·봉쇄·교체)도 Future 오류로 나간다.
  Future<T> runSql<T>(Future<T> Function() sqlOnly) {
    final owner = _owner;
    if (owner.store == null ||
        !identical(SyncOperationAdmission._owner, owner) ||
        owner.lost ||
        owner.sealed ||
        !owner.collectionZone) {
      return Future.error(StateError('sync_participation_ended'));
    }
    return _runSqlAsync(owner, sqlOnly);
  }

  Future<T> _runSqlAsync<T>(
    _SyncOwner owner,
    Future<T> Function() sqlOnly,
  ) async {
    // Kept (S3 reverted here): this pre-check is runSql's own contract — any
    // participant body is refused on a changed scope before it runs, even one
    // that does not re-check inside its transaction
    // (sync_sql_participation_test "scope change rejects participation…").
    await SyncOperationAdmission._requireParticipationScope(owner, this, null);
    // 여기부터 실행 시작까지 await이 없다 — 같은 isolate에서 원자적이다.
    // 봉쇄 뒤의 신규 참가는 막고, slot 등록을 callback 시작보다 먼저 둔다.
    // callback이 동기적으로 throw해도 slot은 settle된다.
    if (owner.sealed ||
        owner.lost ||
        !identical(SyncOperationAdmission._owner, owner)) {
      throw StateError('sync_participation_ended');
    }
    final done = Completer<void>();
    owner.pendingSql.add(done.future);
    late final Future<T> execution;
    try {
      execution = runZoned(
        sqlOnly,
        zoneValues: {SyncOperationAdmission._ownerKey: owner},
      );
    } catch (_) {
      done.complete();
      owner.pendingSql.remove(done.future);
      rethrow;
    }
    execution.then((_) => done.complete(), onError: (_) => done.complete());
    try {
      return await execution;
    } finally {
      owner.pendingSql.remove(done.future);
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
    // 같은 값을 복제해 둔 다른 DB의 tx는 받지 않는다 — 원 DB 자체여야 한다.
    // (AccountTransitionAdmission.current의 DB identity 검사와 같은 규칙)
    final store = owner.store;
    if (store == null || !identical(tx.database, store.db)) {
      throw StateError('sync_participation_scope_changed');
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
  /// 동기화 잠금 유효 시간. 1분마다 연장하고 죽은 것으로 확인한 소유자의 잠금은 넘겨받는다.
  static const leaseDuration = Duration(minutes: 5);
  static const _sqlHandoffLimit = Duration(milliseconds: 250);

  /// Test/diagnostics counter: independent S4 writes that lost the
  /// `personal_sync` lease race inside the exclusive transaction (after native
  /// write permits were reserved).
  @visibleForTesting
  static int debugInTxBusyCount = 0;

  /// 이 실행부에서 진행 중이거나 유효한 잠금이 없으면 null이다.
  static Future<Duration?> busyRemaining({
    Future<CommunityStore> Function()? openStore,
  }) async {
    if (_owner != null) return null;
    try {
      final store = await (openStore?.call() ?? CommunityStore.open());
      final lease = await store.leaseRow('personal_sync');
      if (lease == null || store.isLeaseOwnerDead(lease['owner'] as String)) {
        return null;
      }
      final until = DateTime.tryParse(lease['until'] as String);
      if (until == null) return null;
      final left = until.difference(DateTime.now());
      return left > Duration.zero ? left : null;
    } catch (_) {
      return null;
    }
  }

  static String _completionPort(String owner) => 'personal_sync.done:$owner';
  // Keep the endpoint available after a lease ends. An already-sent request
  // still needs its reply even if release removed the name in the meantime.
  static final _sqlCompletions = RawReceivePort((Object? message) {
    if (message case (String leaseId, SendPort reply)) {
      final holder = _owner;
      if (holder != null && holder.leaseId == leaseId) {
        holder.completionWaiters.add(reply);
      } else {
        reply.send(true);
      }
    }
  })..keepIsolateAlive = false;

  static Future<bool> _awaitLocalSql(_SyncOwner holder, Stopwatch wait) async {
    if (!holder.shortSql) return false;
    wait.start();
    final remaining = _sqlHandoffLimit - wait.elapsed;
    if (remaining <= Duration.zero) return false;
    return holder.done.future
        .then((_) => true)
        .timeout(remaining, onTimeout: () => false);
  }

  static Future<({bool acquired, int? ticket})> _acquire(
    CommunityStore store,
    _SyncOwner owner, {
    required Stopwatch? handoff,
    required Future<void> Function(Transaction) pin,
    required AdmissionHolderKind holderKind,
  }) async {
    String? missingPort;
    while (true) {
      final result = await store.transaction((tx) async {
        // The previous row is read inside the same transaction that acquires
        // the lease, so a dead/expired takeover is observed atomically with
        // the acquisition and never needs another write transaction.
        AdmissionTicketReason? takeover;
        final prev = await store.leaseRow('personal_sync', tx);
        if (prev != null) {
          final prevOwner = prev['owner'];
          if (prevOwner is String && prevOwner != owner.leaseId) {
            final prevUntil = prev['until'];
            if (store.isLeaseOwnerDead(prevOwner)) {
              takeover = AdmissionTicketReason.deadOwner;
            } else if (prevUntil is String &&
                prevUntil.compareTo(isoUtc(DateTime.now())) <= 0) {
              takeover = AdmissionTicketReason.expiredRow;
            }
          }
        }
        if (await store.acquireLease(
          'personal_sync',
          owner.leaseId,
          leaseDuration,
          executor: tx,
        )) {
          await pin(tx);
          return (acquired: true, shortOwner: null, takeover: takeover);
        }
        if (handoff == null) {
          return (acquired: false, shortOwner: null, takeover: null);
        }
        final lease = (await store.leaseRow('personal_sync', tx))!;
        final blockedBy = lease['owner'] as String;
        return (
          acquired: false,
          shortOwner: blockedBy.endsWith('-sql') ? blockedBy : null,
          takeover: null,
        );
      });
      if (result.acquired) {
        final ticket = RuntimeDiagnostics.nextAdmissionTicket();
        if (result.takeover != null) {
          RuntimeDiagnostics.admissionTicket(
            AdmissionTicketStage.takeover,
            leaseKind: AdmissionLeaseKind.personalSync,
            holderKind: holderKind,
            ticket: ticket,
            reason: result.takeover!,
          );
        }
        RuntimeDiagnostics.admissionTicket(
          AdmissionTicketStage.acquired,
          leaseKind: AdmissionLeaseKind.personalSync,
          holderKind: holderKind,
          ticket: ticket,
        );
        return (acquired: true, ticket: ticket);
      }
      final shortOwner = result.shortOwner;
      if (handoff == null || shortOwner == null) {
        return (acquired: false, ticket: null);
      }
      handoff.start();
      final remaining = _sqlHandoffLimit - handoff.elapsed;
      if (remaining <= Duration.zero) return (acquired: false, ticket: null);
      final port = IsolateNameServer.lookupPortByName(
        _completionPort(shortOwner),
      );
      if (port == null) {
        // Release can commit between the SQL snapshot and the port lookup.
        if (missingPort == shortOwner) return (acquired: false, ticket: null);
        missingPort = shortOwner;
        continue;
      }
      final reply = ReceivePort();
      final completed =
          await Future<void>.sync(() => port.send((shortOwner, reply.sendPort)))
              .then(
                (_) => reply.first.timeout(remaining, onTimeout: () => false),
              )
              .whenComplete(reply.close);
      if (completed != true) return (acquired: false, ticket: null);
    }
  }

  /// Release reason from the body's failure and the existing cancellation
  /// flags. Observation only; the guard below never throws into the caller.
  static AdmissionTicketReason _releaseReason(
    Object? failure,
    _SyncOwner owner,
  ) {
    var stopped = false;
    try {
      stopped = owner.stopRequested?.call() == true;
    } catch (_) {
      stopped = false;
    }
    if (failure != null) {
      return stopped || owner.lost
          ? AdmissionTicketReason.cancelled
          : AdmissionTicketReason.exception;
    }
    return stopped
        ? AdmissionTicketReason.cancelled
        : AdmissionTicketReason.normal;
  }

  static void _recordRelease(
    AdmissionHolderKind holderKind,
    int? ticket, {
    required bool renewLost,
    required Object? failure,
    required _SyncOwner owner,
  }) {
    if (ticket == null) return;
    if (renewLost) {
      RuntimeDiagnostics.admissionTicket(
        AdmissionTicketStage.expired,
        leaseKind: AdmissionLeaseKind.personalSync,
        holderKind: holderKind,
        ticket: ticket,
        reason: AdmissionTicketReason.renewLost,
      );
      return;
    }
    RuntimeDiagnostics.admissionTicket(
      AdmissionTicketStage.released,
      leaseKind: AdmissionLeaseKind.personalSync,
      holderKind: holderKind,
      ticket: ticket,
      reason: _releaseReason(failure, owner),
    );
  }

  static void _refuse(
    AdmissionLeaseKind leaseKind,
    AdmissionHolderKind holderKind,
    AdmissionTicketReason reason,
  ) => RuntimeDiagnostics.admissionTicket(
    AdmissionTicketStage.refused,
    leaseKind: leaseKind,
    holderKind: holderKind,
    reason: reason,
  );

  static Future<void> _release(CommunityStore store, _SyncOwner owner) =>
      store.releaseLease('personal_sync', owner.leaseId);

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

  // D220(D83 대체): 확정된 소유권 보류는 공유 입장만 막는다. 개인 입장은
  // _run에서 거절하지 않고 진행 중에도 중단하지 않는다.
  static Future<bool> _ownershipBlocked(CommunityStore store) async =>
      (await ownershipUploadAdmission(
        store: store,
        sessions: ownershipSessionsForTest,
      )).reason ==
      OwnershipAdmissionReason.ownershipBlocked;

  // D220(D83 대체): 소유권 보류는 공유만 막는다. 개인 수집(수동·자동·전체
  // 다시 불러오기)은 보류 중에도 돈다. 진행 중인 개인 수집도 소유 보류로
  // 중단되지 않는다.
  static Future<void> _refreshOwnershipStop(_SyncOwner owner) async {
    if (owner.personalOnly) return;
    if (await _ownershipBlocked(owner.store!)) {
      owner.ownershipStopRequested = true;
    }
  }

  static final _ownerKey = Object();
  static _SyncOwner? _owner;
  static final ValueNotifier<int> _ownerChanges = ValueNotifier(0);

  /// 이 isolate 의 작업 소유자가 바뀔 때마다 울린다. 소유자가 풀린 뒤의 후속 drain 이
  /// `SyncEngine.runStateChanges`(수집 running/FGS)만으로는 깨어나지 못하는 경우를 메운다.
  static Listenable get ownerChanges => _ownerChanges;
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
      final ctx = await FenceFacts.activeContextRows(
        executor ?? owner.store!.db,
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
          await owner.store!.meta('access_denial_revision_v1', executor) ?? '0';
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
    final rows = await FenceFacts.leasesOwnedUntilAfter(
      executor ?? owner.store!.db,
      'personal_sync',
      owner.leaseId,
      isoUtc(DateTime.now()),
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
    final handoff = Stopwatch();
    while (_owner != null) {
      final holder = _owner!;
      final sameZone = identical(Zone.current[_ownerKey], holder);
      if (sameZone || !await _awaitLocalSql(holder, handoff)) {
        try {
          final facts = _ownerBusyFacts(
            holder,
            sameZone
                ? AdmissionRefusalSource.sameZoneOwner
                : AdmissionRefusalSource.activeOwner,
          );
          RuntimeDiagnostics.admission(
            facts.refusal,
            holderEntry: facts.entry,
            holderShortSql: facts.shortSql,
            holderDead: facts.dead,
          );
        } catch (_) {
          // Diagnosis cannot change the refusal or its result.
        }
        _refuse(
          AdmissionLeaseKind.personalSync,
          AdmissionHolderKind.accountChange,
          sameZone
              ? AdmissionTicketReason.busySameZone
              : AdmissionTicketReason.busyActiveOwner,
        );
        return busy;
      }
    }
    final owner = _SyncOwner.accountChange();
    _owner = owner;
    CommunityStore? store;
    Timer? heartbeat;
    AccountChangeGuard? guard;
    Object? failure;
    var acquired = false;
    int? ticket;
    var renewLost = false;
    try {
      await refreshScope();
      checkMemory();
      store = await (openStore?.call() ?? CommunityStore.open());
      owner.store = store;
      guard = AccountChangeGuard._(owner, refreshScope, checkMemory);
      // Acquire the token and pin its generation/context in one transaction.
      // Otherwise a cancellation between acquire and snapshot could be adopted.
      final opened = store;
      final acquisition = await _acquire(
        opened,
        owner,
        handoff: handoff,
        holderKind: AdmissionHolderKind.accountChange,
        pin: (tx) async {
          checkMemory();
          owner.generation = await opened.meta('work_generation', tx) ?? '0';
          final rows = await tx.query('context', where: 'id=1');
          guard!._context = rows.isEmpty ? null : Map.of(rows.single);
          guard._dataset = await opened.meta('local_dataset_id', tx) ?? '';
          checkMemory();
        },
      );
      acquired = acquisition.acquired;
      ticket = acquisition.ticket;
      if (!acquired) {
        _refuse(
          AdmissionLeaseKind.personalSync,
          AdmissionHolderKind.accountChange,
          AdmissionTicketReason.busyLease,
        );
        return busy;
      }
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
            renewLost = true;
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
        if (acquired) {
          await _release(store!, owner);
        }
      } catch (_) {
        if (failure == null) rethrow;
      } finally {
        if (identical(_owner, owner)) _owner = null;
        _ownerChanges.value++;
        _recordRelease(
          AdmissionHolderKind.accountChange,
          ticket,
          renewLost: renewLost,
          failure: failure,
          owner: owner,
        );
      }
    }
  }

  /// Shared admission normally protects one short local write. A legacy
  /// upload can hold it across network work and must use `shortSql: false`.
  static Future<T> run<T>(
    Future<T> Function() body,
    T busy, {
    Future<CommunityStore> Function()? openStore,
    bool Function()? stopRequested,
    Future<void> Function()? validateScope,
    void Function()? onProgress,
    bool shortSql = true,
    void Function(SyncAdmissionBusyFacts)? onBusy,
  }) => _run(
    body,
    busy,
    personalOnly: false,
    shortSql: shortSql,
    openStore: openStore,
    stopRequested: stopRequested,
    validateScope: validateScope,
    onProgress: onProgress,
    onBusy: onBusy,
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
    void Function(SyncAdmissionBusyFacts)? onBusy,
  }) => _run(
    body,
    busy,
    personalOnly: true,
    openStore: openStore,
    stopRequested: stopRequested,
    validateScope: validateScope,
    onProgress: onProgress,
    onBusy: onBusy,
  );

  static Future<T> _run<T>(
    Future<T> Function() body,
    T busy, {
    required bool personalOnly,
    bool shortSql = false,
    Future<CommunityStore> Function()? openStore,
    bool Function()? stopRequested,
    Future<void> Function()? validateScope,
    void Function()? onProgress,
    void Function(SyncAdmissionBusyFacts)? onBusy,
  }) async {
    void reportBusy(SyncAdmissionBusyFacts facts) {
      try {
        onBusy?.call(facts);
      } catch (_) {
        // Diagnosis cannot change the refusal or its result.
      }
    }

    final handoff = personalOnly ? Stopwatch() : null;
    final holderKind = personalOnly
        ? AdmissionHolderKind.collector
        : AdmissionHolderKind.sharedWork;
    while (_owner != null) {
      final holder = _owner!;
      if (identical(Zone.current[_ownerKey], holder)) {
        await checkOwnership();
        return body();
      }
      if (handoff == null || !await _awaitLocalSql(holder, handoff)) {
        reportBusy(_ownerBusyFacts(holder, AdmissionRefusalSource.activeOwner));
        _refuse(
          AdmissionLeaseKind.personalSync,
          holderKind,
          AdmissionTicketReason.busyActiveOwner,
        );
        return busy;
      }
    }
    final owner = _SyncOwner(shortSql: shortSql)
      ..validateScope = validateScope
      ..onProgress = onProgress
      ..personalOnly = personalOnly
      ..collectionZone = true;
    owner.stopRequested = () =>
        owner.ownershipStopRequested || stopRequested?.call() == true;
    _owner = owner;
    CommunityStore? store;
    Timer? heartbeat;
    var completionRegistered = false;
    var acquired = false;
    int? ticket;
    var renewLost = false;
    Object? failure;
    try {
      store = await (openStore?.call() ?? CommunityStore.open());
      owner.store = store;
      if (!personalOnly &&
          await store.meta('access_explicit_denial_v1') != null) {
        _refuse(
          AdmissionLeaseKind.personalSync,
          holderKind,
          AdmissionTicketReason.communityBlocked,
        );
        throw const SyncAdmissionDenied(SyncAdmissionReason.communityBlocked);
      }
      // D220: 소유권 보류는 공유 입장(run)만 거절한다. 개인 입장(runPersonal)은
      // 통과한다(수동·자동·전체 다시 불러오기 허용). 원 queue·ACK·receipt·로컬
      // 삭제/이관 없음, 운영자 해제 뒤 공유 재개는 그대로.
      if (!personalOnly && await _ownershipBlocked(store)) {
        _refuse(
          AdmissionLeaseKind.personalSync,
          holderKind,
          AdmissionTicketReason.ownershipBlocked,
        );
        throw const SyncAdmissionDenied(SyncAdmissionReason.ownershipBlocked);
      }
      if (shortSql) {
        completionRegistered = IsolateNameServer.registerPortWithName(
          _sqlCompletions.sendPort,
          _completionPort(owner.leaseId),
        );
        if (!completionRegistered) {
          throw StateError('sync_completion_port_in_use');
        }
      }
      final ownedStore = store;
      final acquisition = await _acquire(
        ownedStore,
        owner,
        handoff: handoff,
        holderKind: holderKind,
        pin: (tx) async {
          owner.generation =
              await ownedStore.meta('work_generation', tx) ?? '0';
          owner.accessRevision =
              await ownedStore.meta('access_denial_revision_v1', tx) ?? '0';
          owner.context = await ownedStore.activeContext(tx);
        },
      );
      acquired = acquisition.acquired;
      ticket = acquisition.ticket;
      if (!acquired) {
        reportBusy(await _leaseBusyFacts(ownedStore));
        _refuse(
          AdmissionLeaseKind.personalSync,
          holderKind,
          AdmissionTicketReason.busyLease,
        );
        return busy;
      }
      heartbeat = Timer.periodic(const Duration(minutes: 1), (_) async {
        try {
          if (!await ownedStore.renewLease(
            'personal_sync',
            owner.leaseId,
            leaseDuration,
          )) {
            owner.lost = true;
            renewLost = true;
          }
        } catch (_) {
          owner.lost = true;
        }
      });
      return await runZoned(body, zoneValues: {_ownerKey: owner});
    } catch (e) {
      failure = e;
      rethrow;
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
        if (acquired) {
          await _release(store!, owner);
        }
      } finally {
        if (identical(_owner, owner)) _owner = null;
        _ownerChanges.value++;
        owner.done.complete();
        if (completionRegistered) {
          IsolateNameServer.removePortNameMapping(
            _completionPort(owner.leaseId),
          );
          for (final waiter in owner.completionWaiters) {
            waiter.send(true);
          }
        }
        _recordRelease(
          holderKind,
          ticket,
          renewLost: renewLost,
          failure: failure,
          owner: owner,
        );
      }
    }
  }

  /// Independent V3 short write admission (issue 63, S4): holds memory
  /// mutual exclusion in this isolate and acquires/releases the `personal_sync`
  /// SQLite lease strictly inside the caller's single exclusive write
  /// transaction via [onTxEnter]/[onTxExit], eliminating the two extra
  /// lease-commit transactions, heartbeat timer and completion port per write.
  ///
  /// Pre-transaction denials (`access_explicit_denial_v1`, `_ownershipBlocked`)
  /// remain outside SQLite because `_ownershipBlocked` reads secure storage.
  /// Inside the transaction, `onTxEnter` pins generation/revision/context for
  /// `AccountOpFence.requireInTx`; actual drift protection across the attempt
  /// continues to be enforced by `_NormalOperation.requireCurrent` before/after.
  /// `collectionZone` stays false so a short independent write never issues a
  /// collector SQL participation permit.
  static Future<T> runShortIndependentWrite<T>(
    Future<T> Function({
      required Future<void> Function(Transaction tx) onTxEnter,
      required Future<void> Function(Transaction tx) onTxExit,
    })
    body,
    T busy, {
    required CommunityStore store,
    void Function(SyncAdmissionBusyFacts)? onBusy,
  }) async {
    void reportBusy(SyncAdmissionBusyFacts facts) {
      try {
        onBusy?.call(facts);
      } catch (_) {
        // Diagnosis cannot change the refusal or its result.
      }
    }

    final existing = _owner;
    if (existing != null) {
      final sameZone = identical(Zone.current[_ownerKey], existing);
      reportBusy(
        _ownerBusyFacts(
          existing,
          sameZone
              ? AdmissionRefusalSource.sameZoneOwner
              : AdmissionRefusalSource.activeOwner,
        ),
      );
      // S4 normal writes stay silent (issue 100 E2): only refusals are logged
      // so per-write log volume does not grow on production devices.
      _refuse(
        AdmissionLeaseKind.personalSync,
        AdmissionHolderKind.shortIndependent,
        sameZone
            ? AdmissionTicketReason.busySameZone
            : AdmissionTicketReason.busyActiveOwner,
      );
      return busy;
    }

    final owner = _SyncOwner(shortSql: true)
      ..personalOnly = false
      ..collectionZone = false
      ..store = store;
    owner.stopRequested = () => owner.ownershipStopRequested;
    _owner = owner;
    SyncAdmissionBusyFacts? inTxBusyFacts;
    try {
      if (await store.meta('access_explicit_denial_v1') != null) {
        _refuse(
          AdmissionLeaseKind.personalSync,
          AdmissionHolderKind.shortIndependent,
          AdmissionTicketReason.communityBlocked,
        );
        throw const SyncAdmissionDenied(SyncAdmissionReason.communityBlocked);
      }
      if (await _ownershipBlocked(store)) {
        _refuse(
          AdmissionLeaseKind.personalSync,
          AdmissionHolderKind.shortIndependent,
          AdmissionTicketReason.ownershipBlocked,
        );
        throw const SyncAdmissionDenied(SyncAdmissionReason.ownershipBlocked);
      }
      Future<void> onTxEnter(Transaction tx) async {
        if (!await store.acquireLease(
          'personal_sync',
          owner.leaseId,
          leaseDuration,
          executor: tx,
        )) {
          inTxBusyFacts = await _leaseBusyFactsInTx(store, tx);
          debugInTxBusyCount++;
          _refuse(
            AdmissionLeaseKind.personalSync,
            AdmissionHolderKind.shortIndependent,
            AdmissionTicketReason.busyLeaseInTx,
          );
          throw const _ShortIndependentWriteBusy();
        }
        owner.generation = await store.meta('work_generation', tx) ?? '0';
        owner.accessRevision =
            await store.meta('access_denial_revision_v1', tx) ?? '0';
        owner.context = await store.activeContext(tx);
      }

      Future<void> onTxExit(Transaction tx) =>
          store.releaseLease('personal_sync', owner.leaseId, tx);

      try {
        return await runZoned(
          () => body(onTxEnter: onTxEnter, onTxExit: onTxExit),
          zoneValues: {_ownerKey: owner},
        );
      } on _ShortIndependentWriteBusy {
        reportBusy(
          inTxBusyFacts ??
              const SyncAdmissionBusyFacts(
                refusal: AdmissionRefusalSource.personalSyncLeaseInTx,
                entry: AdmissionWorkEntry.unknown,
              ),
        );
        return busy;
      }
    } finally {
      owner.sealed = true;
      if (identical(_owner, owner)) _owner = null;
      _ownerChanges.value++;
      owner.done.complete();
    }
  }

  /// 현재 normal 수집 owner만 SQL 참가권을 발급한다. 계정 변경 가드·다른
  /// isolate·소멸한 owner·봉쇄된 owner에게는 발급하지 않는다.
  /// lease 읽기만으로 합류권을 추정하지 않는다.
  ///
  /// 참가권은 개인 수집 owner의 SQL 범위일 뿐 공유 허가가 아니다 —
  /// 공유 쓰기 허가(소유 보류 포함)는 공유 쓰기 권한 장치
  /// (CONTROL `NormalProductAuthority`)가 판정한다 (D220).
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
      ++_participationSequence,
    );
  }

  static int _participationSequence = 0;

  /// 진단 전용. 발급이 거절된 이유를 기존 판정 조건 그대로 돌려준다.
  static ParticipationIssueRefusal? participationIssueRefusal() {
    final owner = Zone.current[_ownerKey] as _SyncOwner?;
    if (owner == null) return ParticipationIssueRefusal.noOwner;
    if (!identical(_owner, owner)) {
      return ParticipationIssueRefusal.replacedOwner;
    }
    if (owner.lost) return ParticipationIssueRefusal.endedOwner;
    if (owner.sealed) return ParticipationIssueRefusal.sealedOwner;
    if (!owner.collectionZone) return ParticipationIssueRefusal.notCollector;
    if (owner.store == null) {
      return ParticipationIssueRefusal.storeUnavailable;
    }
    return null;
  }

  /// 진단 전용. 현재 소유자의 종류·모드·생존만 돌려준다(식별값 없음).
  static SyncAdmissionBusyFacts? diagnosticActiveOwner({
    AdmissionRefusalSource source = AdmissionRefusalSource.activeOwner,
  }) {
    final owner = _owner;
    return owner == null ? null : _ownerBusyFacts(owner, source);
  }

  static SyncAdmissionBusyFacts _ownerBusyFacts(
    _SyncOwner owner,
    AdmissionRefusalSource source,
  ) => SyncAdmissionBusyFacts(
    refusal: source,
    entry: owner.accountChange
        ? AdmissionWorkEntry.accountChange
        : owner.personalOnly
        ? AdmissionWorkEntry.collection
        : AdmissionWorkEntry.sharedWork,
    shortSql: owner.shortSql,
  );

  /// 진단 전용. 공용 SQLite 임대 행의 기존 값으로 상대를 설명한다.
  static SyncAdmissionBusyFacts leaseBusyFacts(
    CommunityStore store,
    String leaseOwner, {
    AdmissionRefusalSource refusal = AdmissionRefusalSource.personalSyncLease,
  }) => SyncAdmissionBusyFacts(
    refusal: refusal,
    entry: AdmissionWorkEntry.unknown,
    shortSql: leaseOwner.endsWith('-sql'),
    dead: store.isLeaseOwnerDead(leaseOwner),
  );

  /// 진단 전용. 임대 획득 실패 뒤의 상대를 읽는다(실패 경로에서만 읽는다).
  static Future<SyncAdmissionBusyFacts> _leaseBusyFacts(
    CommunityStore store,
  ) async {
    try {
      final holder = (await store.leaseRow('personal_sync'))?['owner'];
      if (holder is! String) {
        return const SyncAdmissionBusyFacts(
          refusal: AdmissionRefusalSource.unknown,
          entry: AdmissionWorkEntry.unknown,
        );
      }
      return leaseBusyFacts(store, holder);
    } catch (_) {
      return const SyncAdmissionBusyFacts(
        refusal: AdmissionRefusalSource.unknown,
        entry: AdmissionWorkEntry.unknown,
      );
    }
  }

  /// 진단 전용. 트랜잭션 안 임대 획득 실패 뒤의 상대를 같은 트랜잭션에서 읽는다.
  static Future<SyncAdmissionBusyFacts> _leaseBusyFactsInTx(
    CommunityStore store,
    Transaction tx,
  ) async {
    try {
      final holder = (await store.leaseRow('personal_sync', tx))?['owner'];
      if (holder is! String) {
        return const SyncAdmissionBusyFacts(
          refusal: AdmissionRefusalSource.personalSyncLeaseInTx,
          entry: AdmissionWorkEntry.unknown,
        );
      }
      return leaseBusyFacts(
        store,
        holder,
        refusal: AdmissionRefusalSource.personalSyncLeaseInTx,
      );
    } catch (_) {
      return const SyncAdmissionBusyFacts(
        refusal: AdmissionRefusalSource.personalSyncLeaseInTx,
        entry: AdmissionWorkEntry.unknown,
      );
    }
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
    final leases = await FenceFacts.leasesOwnedUntilAfter(
      db,
      'personal_sync',
      participation._leaseId,
      isoUtc(DateTime.now()),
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
      final ctx = await FenceFacts.activeContextRows(db);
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

class _ShortIndependentWriteBusy implements Exception {
  const _ShortIndependentWriteBusy();
}

/// Tracks admission ownership without introducing another auth generation.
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

  /// [requireInTx] for a read-only fence transaction (no AuthWriteContext).
  Future<void> requireInRead(Transaction tx) async {
    if (!identical(Zone.current[SyncOperationAdmission._ownerKey], _owner) ||
        !identical(SyncOperationAdmission._owner, _owner) ||
        _owner.lost ||
        !identical(tx.database, auth.store.db)) {
      throw const AuthFenceWait('account_ownership_lost');
    }
    await SyncOperationAdmission.checkOwnership(executor: tx);
    await auth.requireAuthInRead(tx, ticket);
  }
}
