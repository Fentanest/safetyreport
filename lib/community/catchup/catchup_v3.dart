// M2 재동의 v3 branch 엔진: G0~G15 게이트, X1~X5 스테이지.
//
// 설계 근거: .team/status/sonnet-m2.md (v4→v1). 이 파일은 v2 handoff
// (`rawV2Ready`/`SyncEngine`/`outbox`/`report_latest`/HTTP)를 호출하지 않는다.
// 모든 변경 tx는 tx 안에서 ctx·local·lease·Job 예약·Pass `ver`를 확인한다.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart'
    show ConflictAlgorithm, DatabaseException, DatabaseExecutor, Transaction;

import '../campaign/campaign_coordinator.dart' show CampaignCoordinator;
import '../campaign/campaign_store.dart';
import '../campaign/manifest.dart';
import '../campaign/run_key.dart';
import '../capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState, loadStoredRawSnapshot;
import '../community_store.dart';
import '../consent_catchup.dart' show ConsentCatchup;
import '../v3/persistence.dart' show campaignHeadNamespace, v3StateScope;
import '../v3/wire.dart' show v3SourceKey;
import '../campaign/control/control_types.dart' show OwnerDue;
import 'auth_fence_port.dart';
import '../auth/auth_commit_fence.dart' as core;
import 'campaign_board_builder.dart';
import 'catchup_model.dart';

const _lineageHold = 'lineage_complete_conflict';

const _rebindableBlocked = [
  null,
  '',
  'consent_unknown',
  'consent_denied',
  'no_active_context',
];

/// rate limit 판정 (D53): 최소 간격(minGap)만 시간 하한이다. run당 상한은
/// [catchupRollsExhausted]가 따로 판정한다(총괄 결정 — 24시간 창 아님).
/// 순수 함수 — 저장 기록과 주입 시계로 매번 재계산한다. null = 즉시 허용.
DateTime? catchupEarliestRoll(
  DateTime now,
  List<DateTime> rolls,
  CatchupTuning t,
) {
  if (rolls.isEmpty) return null;
  final last = rolls.reduce((a, b) => a.isAfter(b) ? a : b);
  final at = last.add(t.minGap);
  return now.isBefore(at) ? at : null;
}

/// run당 content_change/stale_target roll 상한 (D53 Q-A3: run당 16회).
bool catchupRollsExhausted(List<DateTime> rolls, CatchupTuning t) =>
    rolls.length >= t.maxRollsPerRun;

class _Run {
  _Run({
    required this.ctx,
    required this.binding,
    required this.token,
    required this.jobKey,
    required this.auth,
  });

  /// G4에서 한 번 고정한 공통 인증 ticket (owner+login_instance+generation). 모든 tx가 소비한다.
  final AuthTicket auth;
  final Map<String, Object?> ctx;
  final CatchupBinding binding;
  final String token;
  final String jobKey;
}

class CatchupEngine {
  CatchupEngine({
    required this.store,
    required this.fence,
    required this.sessionReader,
    this.tuning = const CatchupTuning(),
    DateTime Function()? clock,
    Future<RawSnapshotLoad> Function(String)? loadRaw,
    this.afterBatchForTest,
  }) : clock = clock ?? DateTime.now,
       loadRaw = loadRaw ?? loadStoredRawSnapshot,
       campaign = CampaignStore(store.db);

  final CommunityStore store;

  /// 공통 인증 세대 fence (auth-fence-astra.md). 외부 세션은 tx 밖에서 [sessionReader]로 한 번 읽는다.
  final AuthFencePort fence;
  final AuthSessionReader sessionReader;

  final CatchupTuning tuning;
  final DateTime Function() clock;
  final Future<RawSnapshotLoad> Function(String) loadRaw;
  final CampaignStore campaign;

  /// M1f: 설정되면 모든 업무 DB 쓰기 tx가 이 실행기(withWrite)를 지난다.
  /// 거절([WriteDenied])이면 쓰기를 시작하지 않는다 (T37).
  WriteRunner? _write;
  List<String> _trace = [];

  /// M1f 실행 identity: native bound DB. 설정되면 모든 업무 tx 안에서 실제 DB incarnation을
  /// 다시 읽어 같지 않으면 쓰기 전에 거절한다 (R2-P2-E).
  String? _expectedDb;

  /// M1f가 slice 입구에서 한 번 고정해 넘긴 ticket. 있으면 G4에서 새로 잡지 않는다.
  AuthTicket? _pinned;
  core.AuthExecutionContext? _execution;

  Future<T> _wtx<T>(
    AuthTicket ticket,
    Future<T> Function(Transaction tx) body,
  ) {
    final writer = _write;
    if (writer == null || _execution == null || _expectedDb == null) {
      throw const AuthUnavailable('auth_fence_unavailable');
    }
    if (ticket.dbUuid != _expectedDb) throw DbIdentityDenied(ticket.dbUuid);
    return writer<T>(ticket, (tx, wc) async {
      await fence.checkInTx(tx, ticket, wc);
      final actual = await store.meta('db_incarnation', tx);
      if (actual != _expectedDb) throw DbIdentityDenied(actual);
      final value = await body(tx);
      await fence.checkInTx(tx, ticket, wc);
      return value;
    });
  }

  Future<bool> _boolWtx(
    AuthTicket ticket,
    Future<bool> Function(Transaction) body,
  ) async {
    try {
      return await _wtx<bool>(ticket, body);
    } on AuthBusinessWriteDeclined {
      return false;
    } // rollback and Close already settled
  }

  /// 시험용: 각 변경 tx 직후 호출(kill/reopen 삽입점).
  final Future<void> Function(String stage)? afterBatchForTest;

  CampaignBoardBuilder get board =>
      CampaignBoardBuilder(db: store.db, campaign: campaign, loadRaw: loadRaw);

  // -- 저장 키 --------------------------------------------------------------
  static String overlayKey(String jobKey) => 'ccjobx:${shortHash(jobKey)}';
  static String _passKey(String id) => 'ccpass:$id';
  static String _pointerKey(String base) => 'ccpassk:$base';
  static String _jobPassesKey(String jobKey) => 'ccjobp:${shortHash(jobKey)}';
  static String rateKey(CampaignRunKey k) => 'ccrate:${k.stableId}';

  // -- Pass 저장 ---------------------------------------------------------------
  Future<CatchupPass?> _readPass(
    String id,
    DatabaseExecutor ex, {
    void Function()? onUnsupported,
    void Function()? onCorrupt,
  }) async {
    final text = await store.meta(_passKey(id), ex);
    if (text == null) return null;
    var unsupported = false;
    final pass = CatchupPass.decode(
      id,
      text,
      onUnsupported: () {
        unsupported = true;
        onUnsupported?.call();
      },
    );
    if (pass == null && !unsupported) onCorrupt?.call();
    return pass;
  }

  /// 현재 binding의 가장 최근 Pass (없으면 null). 손상은 [quarantine]에 사유 기록.
  Future<CatchupPass?> _currentPass(
    CatchupBinding b,
    DatabaseExecutor ex,
    List<String> quarantine,
  ) async {
    final pointer = await store.meta(_pointerKey(b.base), ex);
    if (pointer == null) return null;
    final k = int.tryParse(pointer);
    if (k == null || k < 1) {
      quarantine.add('corrupt');
      return null;
    }
    final id = '${b.base}#$k';
    final pass = await _readPass(
      id,
      ex,
      onUnsupported: () => quarantine.add('unsupported_version'),
      onCorrupt: () => quarantine.add('corrupt'),
    );
    if (pass == null) {
      if (quarantine.isEmpty) quarantine.add('corrupt');
      return null;
    }
    if (pass.binding.base != b.base) {
      quarantine.add('corrupt'); // 무결성: 저장 binding 해시 != passId
      return null;
    }
    return pass;
  }

  Future<void> _writePass(CatchupPass pass, DatabaseExecutor tx) =>
      store.setMeta(_passKey(pass.id), pass.encode(), tx);

  // -- 소유 due (영속 상태에서만 도출, 읽기 전용) -----------------------------------
  /// M1f 계획 합성용 소유 due. 어댑터 메모리(last)가 아니라 현재 Job/Pass/run과 영속 rate
  /// 기록에서 매번 도출한다 (재생성된 어댑터·reopen·backoff로 이번 body를 건너뛰어도 같은 값).
  /// - 할 일 없음/대기: noWake. 남은 일(Pass 미완료, directive 있음): `RunnableAt(sampleNow)`.
  /// - 후속 판 rate 대기가 영속돼 있으면 그 시각.
  Future<OwnerDue> ownerDue({
    required CatchupDirective? directive,
    required int sampleNowMs,
  }) async {
    try {
      final ctx = await store.activeContext();
      final local = await store.localDatasetId();
      if (ctx == null || local.isEmpty) return const OwnerDue.noWake();
      final jobKey = ConsentCatchup.jobKey(ctx);
      final rawJob = await store.meta(jobKey);
      if (rawJob == null) return const OwnerDue.noWake();
      final job = JobView.parse(rawJob);
      if (job.kind == JobKind.corrupt || job.kind == JobKind.unsupported) {
        return const OwnerDue.noWake();
      }
      if (await store.meta(overlayKey(jobKey)) != null) {
        return const OwnerDue.noWake();
      }
      if (directive == null ||
          CampaignCoordinator.evaluateCampaignStatus(directive.status) !=
              'allowed') {
        return const OwnerDue.noWake(); // WaitStatus: 재개 원인은 별도로 유지
      }
      final ids = await _jobPassIds(jobKey, store.db);
      CatchupPass? pass;
      if (ids.isNotEmpty) pass = await _readPass(ids.last, store.db);
      if (pass == null || pass.phase == PassPhases.superseded) {
        return OwnerDue.runnableAt(sampleNowMs); // Pass를 새로 만들 일
      }
      if (pass.phase == PassPhases.done) return const OwnerDue.noWake();
      if (pass.phase == PassPhases.rebinding ||
          pass.phase == PassPhases.rebound) {
        return OwnerDue.runnableAt(sampleNowMs); // rebind/Link 남음
      }
      // handed: 후속 판 요구가 rate로 대기 중이면 그 시각(저장된 값은 힌트, 재계산은 run이 한다)
      final rateText = pass.run == null
          ? null
          : await store.meta(rateKey(pass.run!));
      if (rateText != null) {
        final due = (jsonDecode(rateText) as Map)['due'];
        if (due is int) return OwnerDue.runnableAt(due);
      }
      return const OwnerDue.noWake();
    } catch (_) {
      rethrow; // 조회 실패는 empty가 아니다: 호출 쪽이 재평가를 남긴다
    }
  }

  // -- 진입점 ------------------------------------------------------------------
  /// 저장 실패(DatabaseException)는 typed wait다: 성공 계수 0, 부분 전이 0
  /// (각 변경은 단일 tx이므로 실패한 tx는 통째로 롤백된다).
  Future<CatchupResult> run({
    required CatchupProtocol protocol,
    required CatchupDirective? directive,
    required Future<bool> Function() verify,
    required core.AuthExecutionContext execution,
    required WriteRunner write,
    AuthTicket? ticket,
    required String expectedDbUuid,
  }) async {
    _write = write;
    _trace = [];
    _pinned = ticket;
    _expectedDb = expectedDbUuid;
    _execution = execution;
    try {
      final r = await _run(
        protocol: protocol,
        directive: directive,
        verify: verify,
      );
      return r;
    } on WriteDenied catch (e) {
      return CatchupResult(
        CatchupOutcome.wait,
        'write_denied',
        List.of(_trace),
        detail: e is DbIdentityDenied
            ? 'db_mismatch|${e.observed ?? ''}'
            : e.reason,
      );
    } on AuthStale catch (e) {
      if (e.reason == 'db_replaced' || e.reason == 'db_mismatch') {
        final observed = await store.meta(
          'db_incarnation',
        ); // post-rollback read, never a write fallback
        return CatchupResult(
          CatchupOutcome.wait,
          'write_denied',
          List.of(_trace),
          detail: 'db_mismatch|${observed ?? ''}',
        );
      }
      return CatchupResult(CatchupOutcome.wait, 'stale_auth', List.of(_trace));
    } on AuthUnavailable catch (e) {
      return CatchupResult(CatchupOutcome.wait, e.reason, List.of(_trace));
    } on core.AuthStorageWait catch (e) {
      return CatchupResult(
        CatchupOutcome.wait,
        'storage',
        List.of(_trace),
        detail: e.toString(),
      );
    } on core.AuthFenceWait catch (e) {
      if (const {
        'write_not_granted',
        'write_observation_only',
        'execution_unavailable',
        'stale_execution',
        'native_execution_unavailable',
      }.contains(e.code)) {
        return CatchupResult(
          CatchupOutcome.wait,
          'write_denied',
          List.of(_trace),
          detail: e.code,
        );
      }
      rethrow; // unknown cleanup/ownership failure cannot become a successful unit end
    } on DatabaseException catch (e) {
      return CatchupResult(
        CatchupOutcome.wait,
        'storage',
        List.of(_trace),
        detail: e.toString(),
      );
    } finally {
      _write = null;
      _execution = null;
      _pinned = null;
      _expectedDb = null;
    }
  }

  Future<CatchupResult> _run({
    required CatchupProtocol protocol,
    required CatchupDirective? directive,
    required Future<bool> Function() verify,
  }) async {
    final trace = <String>[];
    _trace = trace;
    CatchupResult res(CatchupOutcome o, String reason, [DateTime? due]) =>
        CatchupResult(o, reason, trace, nextEligibleAt: due);

    // G1
    trace.add('G1');
    final ctx = await store.activeContext();
    const need = [
      'consent_grant_id',
      'dataset_key',
      'contributor_fingerprint',
      'connection_id',
      'writer_epoch',
    ];
    final local = await store.localDatasetId();
    if (ctx == null || local.isEmpty || need.any((k) => ctx[k] == null)) {
      return res(CatchupOutcome.ignore, 'ctx');
    }
    // G2
    trace.add('G2');
    final jobKey = ConsentCatchup.jobKey(ctx);
    final rawJob = await store.meta(jobKey);
    if (rawJob == null) return res(CatchupOutcome.ignore, 'no_job');
    // G0 (Job)
    trace.add('G0');
    final job = JobView.parse(rawJob);
    if (job.kind == JobKind.corrupt) {
      return res(CatchupOutcome.quarantine, 'corrupt');
    }
    if (job.kind == JobKind.unsupported) {
      return res(CatchupOutcome.quarantine, 'unsupported_version');
    }
    // G3
    trace.add('G3');
    if (protocol == CatchupProtocol.undetermined) {
      return res(CatchupOutcome.wait, 'protocol');
    }
    if (protocol == CatchupProtocol.v2) {
      return res(CatchupOutcome.legacy, 'v2');
    }
    // G3a (overlay)
    trace.add('G3a');
    if (await store.meta(overlayKey(jobKey)) != null) {
      return res(CatchupOutcome.skip, 'superseded_by_grant');
    }
    // G4: owner+login_instance+scope를 한 번에 고정한 ticket (tx 밖 단일 snapshot).
    // binding은 **ticket.scope에서만** 만든다 (capture 전 ctx/local을 섞지 않는다).
    trace.add('G4');
    final requested = _scopeOf(ctx, local);
    final AuthTicket ticket;
    final pinned = _pinned;
    if (pinned != null) {
      // slice가 고정한 ticket을 그대로 쓴다: 실행 도중 새 세대를 다시 잡아 끼우지 않는다.
      if (_expectedDb != null && pinned.dbUuid != _expectedDb) {
        throw DbIdentityDenied(pinned.dbUuid);
      }
      ticket = pinned;
    } else {
      try {
        ticket = await fence.captureTicket(
          sessionReader,
          execution: _execution!,
          scope: requested,
        );
      } on AuthUnavailable catch (e) {
        return res(CatchupOutcome.wait, e.reason);
      }
    }
    final binding = _bindingOf(ticket);
    if (binding == null || !_sameScope(ticket.scope, requested)) {
      // capture 중 scope가 바뀌었거나 공급자가 다른 scope를 돌려줬다: 이번 호출은 아무것도 쓰지 않는다.
      return res(CatchupOutcome.wait, 'stale_auth');
    }
    // 스키마 준비도 쓰기다: ticket 검증 tx 안에서만.
    if (!await _initCampaign(ticket)) {
      return res(CatchupOutcome.wait, 'stale_auth');
    }
    final quarantine = <String>[];
    var pass = await _currentPass(binding, store.db, quarantine);
    if (quarantine.isNotEmpty) {
      return res(CatchupOutcome.quarantine, quarantine.first);
    }
    // G5
    trace.add('G5');
    final newer = await _newerGrantJob(ctx, jobKey, job);
    if (newer == 'unknown') {
      return res(CatchupOutcome.wait, 'grant_order_unknown');
    }
    if (newer == 'newer') {
      if (!await _supersedeJob(ctx, jobKey, job, ticket)) {
        return res(CatchupOutcome.wait, 'stale_auth');
      }
      return res(CatchupOutcome.superseded, 'newer_grant');
    }
    // G6 재발견 (D·lease·HTTP 불필요)
    trace.add('G6');
    if (pass != null && pass.phase == PassPhases.handed && pass.run != null) {
      final run = await campaign.loadRun(pass.run!);
      if (run != null &&
          run.state == CampaignStates.complete &&
          run.key.accountId == binding.ownerId &&
          run.key.datasetKey == binding.dataset &&
          run.key.localDatasetId == binding.local) {
        if (await _markPassDone(
          binding,
          pass.ver,
          'campaign_certified',
          evidenceRun: pass.run,
          ticket: ticket,
        )) {
          return res(CatchupOutcome.done, 'campaign_certified');
        }
        return res(CatchupOutcome.wait, 'stale_version');
      }
    }
    // G7
    trace.add('G7');
    if (pass != null && pass.phase == PassPhases.done) {
      return res(CatchupOutcome.skip, 'done');
    }
    // G8
    trace.add('G8');
    if (!await verify()) return res(CatchupOutcome.wait, 'gate');
    // G9
    trace.add('G9');
    if (directive == null ||
        CampaignCoordinator.evaluateCampaignStatus(directive.status) !=
            'allowed' ||
        directive.key.generation < 1) {
      return res(CatchupOutcome.wait, 'campaign');
    }
    // G10 (prospective binding; Pass 부재만으로 wait 하지 않는다)
    trace.add('G10');
    final dk = directive.key;
    if (dk.accountId != binding.ownerId ||
        dk.datasetKey != binding.dataset ||
        dk.localDatasetId != binding.local) {
      return res(CatchupOutcome.wait, 'scope');
    }
    // G12/G13/G14
    trace.add('G12');
    final existing = await campaign.loadRun(dk);
    if (existing != null && existing.state == CampaignStates.superseded) {
      final siblings = await campaign.listScopeRuns(
        dk.accountId,
        dk.datasetKey,
        dk.localDatasetId,
      );
      final higher = siblings.any((r) => r.key.generation > dk.generation);
      return res(
        CatchupOutcome.wait,
        higher ? 'stale_directive' : 'run_superseded_orphan',
      );
    }
    trace.add('G14');
    if (existing != null && existing.state == CampaignStates.complete) {
      if (job.lineageChanged) {
        return res(CatchupOutcome.hold, _lineageHold);
      }
      final ok = pass == null
          ? true
          : await _markPassDone(
              binding,
              pass.ver,
              'campaign_already_complete',
              evidenceRun: dk,
              ticket: ticket,
            );
      if (pass == null) {
        // Pass가 아직 없으면 만들지 않는다(전송·rebind 0). 다음 호출에서도 같다.
        return res(CatchupOutcome.skip, 'campaign_already_complete');
      }
      return ok
          ? res(CatchupOutcome.done, 'campaign_already_complete')
          : res(CatchupOutcome.wait, 'stale_version');
    }
    // G15 lease
    trace.add('G15');
    final token = newUuidV4();
    final leased = await _acquireLease(token, ticket);
    if (leased == 'stale_auth') return res(CatchupOutcome.wait, 'stale_auth');
    if (leased != null) return res(CatchupOutcome.wait, 'lease');
    final run = _Run(
      ctx: ctx,
      binding: binding,
      token: token,
      jobKey: jobKey,
      auth: ticket,
    );
    try {
      return await _stages(run, directive, trace);
    } finally {
      // Preserve M2's original-ticket validation. A lost native admission may
      // prevent cleanup; then leave this lease to expiry, never raw-release it.
      try {
        await _releaseLease(token, ticket);
      } on WriteDenied {
        // Native execution authority was revoked; no business transaction.
      }
    }
  }

  // -- ticket scope -------------------------------------------------------------
  /// ticket에 고정하는 M2 scope. fence 공급자가 현재 DB와 대조하고 tx마다 다시 검증한다.
  Future<Map<String, Object?>> requestedAuthScope() async {
    final ctx = await store.activeContext();
    final local = await store.localDatasetId();
    const need = [
      'contributor_fingerprint',
      'dataset_key',
      'connection_id',
      'writer_epoch',
      'consent_grant_id',
    ];
    if (ctx == null || local.isEmpty || need.any((k) => ctx[k] == null)) {
      throw const AuthUnavailable('owner_unknown');
    }
    return Map.unmodifiable(_scopeOf(ctx, local));
  }

  static Map<String, Object?> _scopeOf(
    Map<String, Object?> ctx,
    String local,
  ) => {
    'fingerprint': ctx['contributor_fingerprint'] as String,
    'dataset': ctx['dataset_key'] as String,
    'local': local,
    'connection': ctx['connection_id'] as String,
    'epoch': ctx['writer_epoch'],
    'grant': ctx['consent_grant_id'] as String,
  };

  static const _scopeKeys = [
    'fingerprint',
    'dataset',
    'local',
    'connection',
    'epoch',
    'grant',
  ];

  static bool _sameScope(Map<String, Object?> a, Map<String, Object?> b) =>
      a.length == 6 &&
      b.length == 6 &&
      _scopeKeys.every(
        (k) => k == 'epoch'
            ? a[k] is int && b[k] is int && a[k] == b[k]
            : a[k] is String &&
                  (a[k] as String).isNotEmpty &&
                  b[k] is String &&
                  a[k] == b[k],
      );

  CatchupBinding? _bindingOf(AuthTicket t) {
    final sc = t.scope;
    if (sc.length != 6 ||
        _scopeKeys.any(
          (k) => k == 'epoch'
              ? sc[k] is! int || (sc[k] as int) < 1
              : sc[k] is! String || (sc[k] as String).isEmpty,
        )) {
      return null;
    }
    return CatchupBinding(
      ownerId: t.ownerId,
      fingerprint: sc['fingerprint'] as String,
      dataset: sc['dataset'] as String,
      local: sc['local'] as String,
      connection: sc['connection'] as String,
      epoch: sc['epoch'] as int,
      grant: sc['grant'] as String,
    );
  }

  /// 캠페인 스키마 준비(DDL·orphan 보충)도 ticket 검증 tx 안에서만 쓴다.
  Future<bool> _initCampaign(AuthTicket ticket) =>
      _wtx<bool>(ticket, (tx) async {
        await campaign.init(tx);
        return true;
      });

  /// 해제도 쓰기다: **G4의 원 ticket(scope 포함) 그대로** checkInTx 안에서 검증한다 (새 ticket 모양 금지).
  /// 인증·scope를 잃었으면 raw release를 하지 않는다 — lease는 만료로 정리된다(정본 §5.1).
  /// 저장 오류(DatabaseException)는 삼키지 않고 전파한다 (run()이 typed `wait(storage)`로 분류).
  Future<void> _releaseLease(String token, AuthTicket ticket) =>
      _wtx<void>(ticket, (tx) async {
        await tx.delete(
          'leases',
          where: 'name=? AND owner=?',
          whereArgs: ['consent-catchup', token],
        );
      });

  /// store.acquireLease 와 같은 규칙이지만 주입 시계를 쓴다 (시험의 시계 이동과 일치).
  /// null = 획득, 'lease' = 다른 소유, 'stale_auth' = ticket 검증 실패(쓰기 0).
  Future<String?> _acquireLease(String token, AuthTicket ticket) =>
      _wtx<String?>(ticket, (tx) async {
        final now = clock();
        final rows = await tx.rawQuery(
          'SELECT owner, until FROM leases WHERE name=?',
          ['consent-catchup'],
        );
        if (rows.isNotEmpty &&
            rows.first['owner'] != token &&
            (rows.first['until'] as String).compareTo(isoUtc(now)) > 0) {
          return 'lease';
        }
        await tx.insert('leases', {
          'name': 'consent-catchup',
          'owner': token,
          'until': isoUtc(now.add(tuning.leaseTtl)),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return null;
      });

  // -- G5 ----------------------------------------------------------------------
  /// 같은 (fp,dataset)의 다른 grant Job과 시각을 비교한다.
  /// 'newer' = 더 새 grant가 있음, 'unknown' = 시각 동률, 'none' = 해당 없음.
  Future<String> _newerGrantJob(
    Map<String, Object?> ctx,
    String jobKey,
    JobView mine, [
    DatabaseExecutor? ex,
  ]) async {
    final fp = ctx['contributor_fingerprint'];
    final dataset = ctx['dataset_key'];
    final rows = await (ex ?? store.db).rawQuery(
      "SELECT key, value FROM meta WHERE key LIKE 'consent_catchup:%'",
    );
    final mineAt = mine.at;
    for (final row in rows) {
      final key = row['key'] as String;
      if (key == jobKey) continue;
      final parts = key.split(':');
      if (parts.length != 4 || parts[1] != '$fp' || parts[3] != '$dataset') {
        continue;
      }
      if (await store.meta(overlayKey(key), ex) != null) continue;
      final other = JobView.parse(row['value'] as String);
      if (other.kind == JobKind.corrupt || other.kind == JobKind.unsupported) {
        continue;
      }
      final otherAt = other.at;
      // 순서를 비교할 근거가 없으면 추측 supersede도, 추측 진행도 하지 않는다:
      // 쓰기 전에 Wait(grant_order_unknown) (설계 v3 §J).
      if (otherAt == null || mineAt == null) return 'unknown';
      if (otherAt.isAfter(mineAt)) return 'newer';
      if (otherAt.isAtSameMomentAs(mineAt)) return 'unknown';
    }
    return 'none';
  }

  /// G5 변경. 근거(더 새 grant 예약의 존재)와 owner를 **tx 안에서** 다시 확인한다.
  Future<bool> _supersedeJob(
    Map<String, Object?> ctx,
    String jobKey,
    JobView job,
    AuthTicket ticket,
  ) async {
    return _boolWtx(ticket, (tx) async {
      final cur = await tx.query('context', where: "id=1 AND state='active'");
      if (cur.isEmpty ||
          cur.first['contributor_fingerprint'] !=
              ctx['contributor_fingerprint'] ||
          cur.first['consent_grant_id'] != ctx['consent_grant_id'] ||
          cur.first['dataset_key'] != ctx['dataset_key']) {
        return false;
      }
      if (await _newerGrantJob(ctx, jobKey, job, tx) != 'newer') return false;
      final key = overlayKey(jobKey);
      if (await store.meta(key, tx) == null) {
        await store.setMeta(
          key,
          jsonEncode({
            'v': 3,
            'ver': 1,
            'state': 'superseded_by_grant',
            'by': 'newer_grant',
            'at': isoUtc(clock()),
          }),
          tx,
        );
      }
      // 이 Job의 비종결 Pass는 superseded (내용·표식·ACK 불변)
      final ids = await _jobPassIds(jobKey, tx);
      for (final id in ids) {
        final p = await _readPass(id, tx);
        if (p != null && !p.terminal) {
          await _writePass(
            p.copyWith(ver: p.ver + 1, phase: PassPhases.superseded),
            tx,
          );
        }
      }
      return true;
    });
  }

  Future<List<String>> _jobPassIds(String jobKey, DatabaseExecutor ex) async {
    final text = await store.meta(_jobPassesKey(jobKey), ex);
    if (text == null) return [];
    try {
      return (jsonDecode(text) as List).cast<String>();
    } catch (_) {
      return [];
    }
  }

  // -- tx 가드 -----------------------------------------------------------------
  /// tx 안에서 확인한다. 어긋나면 사유 코드, 통과하면 null.
  Future<String?> _fence(
    DatabaseExecutor tx,
    _Run r, {
    bool lease = true,
    int? expectedVer,
    String? passId,
  }) async {
    // 공통 인증 세대: SQL만으로 ticket 검증 (외부 await 0). 실패는 tx 전체 rollback 사유.
    final wc = core.AuthWriteContext.current;
    if (wc == null) {
      AuthSqlInvocation.deny(const AuthStale('write_context_required'));
    }
    await fence.checkInTx(tx, r.auth, wc);
    final rows = await tx.query('context', where: "id=1 AND state='active'");
    if (rows.isEmpty) return 'ctx';
    final c = rows.first;
    for (final k in [
      'contributor_fingerprint',
      'consent_grant_id',
      'dataset_key',
      'connection_id',
      'writer_epoch',
    ]) {
      if (c[k] != r.ctx[k]) return 'ctx';
    }
    if (await store.meta('local_dataset_id', tx) != r.binding.local) {
      return 'ctx';
    }
    if (lease) {
      final row = await store.leaseRow('consent-catchup', tx);
      if (row == null ||
          row['owner'] != r.token ||
          (row['until'] as String).compareTo(isoUtc(clock())) <= 0) {
        return 'stale_owner';
      }
    }
    // Job 예약: 값이 있고 overlay가 없어야 한다 (reservation).
    if (await store.meta(r.jobKey, tx) == null ||
        await store.meta(overlayKey(r.jobKey), tx) != null) {
      return 'job_closed';
    }
    if (passId != null) {
      final p = await _readPass(passId, tx);
      if (p == null) return 'stale_version';
      if (p.terminal) return 'pass_terminal';
      if (expectedVer != null && p.ver != expectedVer) return 'stale_version';
    }
    return null;
  }

  Future<void> _extendLease(DatabaseExecutor tx, _Run r) async {
    await tx.update(
      'leases',
      {'until': isoUtc(clock().add(tuning.leaseTtl))},
      where: 'name=? AND owner=?',
      whereArgs: ['consent-catchup', r.token],
    );
  }

  /// lease 없이 Pass를 done으로 (G6/G14). ver CAS + 근거 재읽기는 호출자가 했다.
  Future<bool> _markPassDone(
    CatchupBinding b,
    int expectedVer,
    String handoff, {
    CampaignRunKey? evidenceRun,
    required AuthTicket ticket,
  }) async {
    return _boolWtx(ticket, (tx) async {
      final pointer = await store.meta(_pointerKey(b.base), tx);
      if (pointer == null) return false;
      final p = await _readPass('${b.base}#$pointer', tx);
      if (p == null || p.ver != expectedVer || p.terminal) return false;
      // 근거(완료 run)를 tx 안에서 다시 읽는다.
      if (evidenceRun != null) {
        final run = await campaign.loadRun(evidenceRun, tx);
        if (run == null || run.state != CampaignStates.complete) return false;
      }
      await _writePass(
        p.copyWith(ver: p.ver + 1, phase: PassPhases.done, handoff: handoff),
        tx,
      );
      return true;
    });
  }

  // -- 스테이지 ------------------------------------------------------------------
  Future<CatchupResult> _stages(
    _Run r,
    CatchupDirective directive,
    List<String> trace,
  ) async {
    CatchupResult res(CatchupOutcome o, String reason, [DateTime? due]) =>
        CatchupResult(o, reason, trace, nextEligibleAt: due);
    final started = clock();
    final dk = directive.key;
    final quarantine = <String>[];
    var pass = await _currentPass(r.binding, store.db, quarantine);

    // X1
    if (pass == null || pass.phase == PassPhases.superseded) {
      trace.add('X1');
      final created = await _ensurePass(r, pass);
      if (created == null) return res(CatchupOutcome.wait, 'stale_version');
      if (created == 'closed') return res(CatchupOutcome.skip, 'job_closed');
      pass = await _currentPass(r.binding, store.db, quarantine);
      if (pass == null) return res(CatchupOutcome.wait, 'stale_version');
    }
    if (pass.phase == PassPhases.done) {
      return res(CatchupOutcome.skip, 'done');
    }

    // X2 rebind
    var batches = 0;
    while (!pass!.rebindDone) {
      if (batches >= tuning.maxBatches ||
          clock().difference(started) >= tuning.budget) {
        return res(CatchupOutcome.yielded, 'budget');
      }
      trace.add('X2');
      batches++;
      final step = await _rebindBatch(r, pass);
      if (step == null) return res(CatchupOutcome.wait, 'stale_version');
      pass = step.pass;
      await afterBatchForTest?.call('X2');
    }

    var linkedThisCall = false;
    // X3 Link
    if (pass.run == null ||
        pass.run!.stableId != dk.stableId ||
        pass.attemptSeq == null ||
        pass.phase != PassPhases.handed) {
      trace.add('X3');
      final link = await _link(r, pass, directive);
      if (link.reason != null) {
        return res(CatchupOutcome.wait, link.reason!);
      }
      linkedThisCall = link.changedAttempt;
      pass = (await _currentPass(r.binding, store.db, quarantine))!;
      await afterBatchForTest?.call('X3');
    } else {
      // L-d: 이미 연결됐는지 현재 open attempt와 대조
      trace.add('X3');
      final a = await campaign.openAttempt(dk);
      final runRow = await campaign.loadRun(dk);
      if (runRow == null) {
        // G11 Repair(resignal): run 부재를 Link 분류보다 먼저 처리한다.
        final link = await _link(r, pass, directive);
        if (link.reason != null) return res(CatchupOutcome.wait, link.reason!);
        linkedThisCall = link.changedAttempt;
        pass = (await _currentPass(r.binding, store.db, quarantine))!;
      } else if (a == null) {
        return res(CatchupOutcome.wait, 'no_open_attempt');
      } else if (pass.attemptSeq != a.seq ||
          !sameCampaignBinding(a.binding, r.binding.campaignBinding)) {
        final link = await _link(r, pass, directive);
        if (link.reason != null) return res(CatchupOutcome.wait, link.reason!);
        linkedThisCall = link.changedAttempt;
        pass = (await _currentPass(r.binding, store.db, quarantine))!;
      }
    }

    // X5 (현재 attempt 미동결)
    final reRevResult = await _reRevIfUnfrozen(r, pass, dk, trace, started);
    if (reRevResult != null) return reRevResult;

    // X4
    if (!linkedThisCall) {
      final demand = await _demandRoll(r, pass, dk, trace);
      if (demand != null) {
        if (demand.outcome == CatchupOutcome.progressed) {
          pass = (await _currentPass(r.binding, store.db, quarantine))!;
          final again = await _reRevIfUnfrozen(r, pass, dk, trace, started);
          if (again != null) return again;
        }
        return demand;
      }
    }
    trace.add('Y');
    return res(CatchupOutcome.yielded, 'handed');
  }

  // X1
  Future<String?> _ensurePass(_Run r, CatchupPass? old) async {
    final job = JobView.parse((await store.meta(r.jobKey)) ?? '{}');
    if (job.kind == JobKind.corrupt || job.kind == JobKind.unsupported) {
      return 'closed';
    }
    return _wtx<String?>(r.auth, (tx) async {
      final f = await _fence(tx, r);
      if (f == 'job_closed') return 'closed';
      if (f != null) return null;
      final pointer =
          int.tryParse(
            await store.meta(_pointerKey(r.binding.base), tx) ?? '0',
          ) ??
          0;
      if (pointer > 0) {
        final cur = await _readPass('${r.binding.base}#$pointer', tx);
        if (cur != null && !cur.terminal) return 'exists';
        if (cur != null && cur.phase == PassPhases.done) return 'exists';
      }
      final k = pointer + 1;
      final id = '${r.binding.base}#$k';
      // 같은 Job의 다른 binding Pass는 각자의 ver CAS로 superseded.
      final ids = await _jobPassIds(r.jobKey, tx);
      for (final other in ids) {
        final p = await _readPass(other, tx);
        if (p != null && !p.terminal) {
          await _writePass(
            p.copyWith(ver: p.ver + 1, phase: PassPhases.superseded),
            tx,
          );
        }
      }
      final pass = CatchupPass(
        id: id,
        ver: 1,
        binding: r.binding,
        job: r.jobKey,
        phase: PassPhases.rebinding,
        cursor: '',
        count: 0,
        rebindDone: false,
        createdAt: isoUtc(clock()),
      );
      await _writePass(pass, tx);
      await store.setMeta(_pointerKey(r.binding.base), '$k', tx);
      final list = [...ids, id];
      await store.setMeta(
        _jobPassesKey(r.jobKey),
        jsonEncode(list.length > 32 ? list.sublist(list.length - 32) : list),
        tx,
      );
      await _extendLease(tx, r);
      return 'created';
    });
  }

  // X2
  /// 한 배치. [sweep]이면 Pass 진행(cursor·phase·rebind_done)을 바꾸지 않고
  /// 현재 binding이 아닌 rebind 대상만 [from]부터 훑는다(늦게 생긴 옛 binding 행 회수).
  Future<({CatchupPass pass, int made, String cursor, bool empty})?>
  _rebindBatch(
    _Run r,
    CatchupPass pass, {
    bool sweep = false,
    String? from,
  }) async {
    final b = r.binding;
    final after = sweep ? (from ?? '') : pass.cursor;
    return _wtx<
      ({CatchupPass pass, int made, String cursor, bool empty})?
    >(r.auth, (tx) async {
      if (await _fence(tx, r, expectedVer: pass.ver, passId: pass.id) != null) {
        return null;
      }
      final rows = await tx.rawQuery(
        '''
SELECT j.* FROM source_journal j JOIN (
 SELECT source_report_id, MAX(source_revision) AS rev FROM source_journal
 WHERE local_dataset_id=? AND contributor_fingerprint=? AND dataset_key=?
 AND source_report_id>? GROUP BY source_report_id
 ORDER BY source_report_id
) r ON j.source_report_id=r.source_report_id AND j.source_revision=r.rev
WHERE j.local_dataset_id=? '''
        '${sweep ? "AND j.eligible=1 AND j.personal_save_state='saved' AND NOT (j.connection_id=? AND j.writer_epoch=? AND j.consent_grant_id=?) " : ''}'
        'ORDER BY j.source_report_id LIMIT ?',
        [
          b.local,
          b.fingerprint,
          b.dataset,
          after,
          b.local,
          if (sweep) ...[b.connection, b.epoch, b.grant],
          tuning.batchSize,
        ],
      );
      if (rows.isEmpty) {
        if (sweep) {
          return (pass: pass, made: 0, cursor: after, empty: true);
        }
        final next = pass.copyWith(
          ver: pass.ver + 1,
          phase: PassPhases.rebound,
          rebindDone: true,
        );
        await _writePass(next, tx);
        await _extendLease(tx, r);
        return (pass: next, made: 0, cursor: after, empty: true);
      }
      final floors = await _wireFloors(tx, b);
      var made = 0;
      var cursor = after;
      for (final row in rows) {
        final id = row['source_report_id'] as String;
        cursor = id;
        if (row['eligible'] != 1 ||
            row['personal_save_state'] != 'saved' ||
            !_rebindableBlocked.contains(row['blocked_reason'])) {
          continue;
        }
        if (row['connection_id'] == b.connection &&
            row['writer_epoch'] == b.epoch &&
            row['consent_grant_id'] == b.grant) {
          continue; // 이미 현재 binding
        }
        final marker = 'ccm:${pass.id}:$id:${row['payload_sha256']}';
        if (await store.meta(marker, tx) != null) continue;
        final floor = floors[id] ?? 0;
        final rev = await _allocRevision(
          tx,
          floor,
          (row['source_revision'] as num).toInt(),
        );
        final newId = newUuidV4();
        final cloned = Map<String, Object?>.from(row)
          ..addAll({
            'event_id': newId,
            'event_type': 'reshare',
            'capture_trigger': 'consent_catchup',
            'local_dataset_id': b.local,
            'source_revision': rev,
            'rebuild_run_id': null,
            'connection_id': b.connection,
            'writer_epoch': b.epoch,
            'consent_grant_id': b.grant,
            for (final k in [
              'ack_status',
              'receipt_id',
              'acked_at',
              'projection_status',
              'blocked_reason',
            ])
              k: null,
          });
        await tx.insert('source_journal', cloned);
        await store.setMeta(marker, newId, tx);
        made++;
      }
      var next = pass;
      if (!sweep) {
        next = pass.copyWith(
          ver: pass.ver + 1,
          cursor: cursor,
          count: pass.count + made,
        );
        await _writePass(next, tx);
      }
      await _extendLease(tx, r);
      return (pass: next, made: made, cursor: cursor, empty: false);
    });
  }

  /// 이미 rebind가 끝난 Pass에서 늦게 나타난 옛 binding 행을 회수한다(미동결 attempt에서만).
  /// 반환: null=stale, 그 밖에는 이번에 추가한 행 수.
  Future<int?> _sweepRebind(_Run r, CatchupPass pass, DateTime started) async {
    var total = 0;
    var cursor = '';
    for (var i = 0; i < tuning.maxBatches; i++) {
      if (clock().difference(started) >= tuning.budget) break;
      final step = await _rebindBatch(r, pass, sweep: true, from: cursor);
      if (step == null) return null;
      total += step.made;
      cursor = step.cursor;
      if (step.empty) break;
      if (step.made > 0) await afterBatchForTest?.call('X2');
    }
    return total;
  }

  /// `source_revision = max(nextRevision, floor+1, journalMax+1)` (§E).
  Future<int> _allocRevision(
    Transaction tx,
    int wireFloor,
    int journalMax,
  ) async {
    final counter = await store.nextRevision(tx);
    var rev = counter;
    // (local, source_revision)은 전역 UNIQUE라 카운터가 뒤처진 저장소에서도 안전하게.
    final globalMax =
        (await tx.rawQuery(
              'SELECT MAX(source_revision) AS m FROM source_journal',
            )).first['m']
            as int? ??
        0;
    final floorMax = wireFloor > journalMax ? wireFloor : journalMax;
    final need = (floorMax > globalMax ? floorMax : globalMax) + 1;
    if (need > rev) {
      rev = need;
      await store.setMeta('next_revision', '${rev + 1}', tx);
    }
    return rev;
  }

  /// v3 wire floor: source별 `rev:`·normal head·모든 campaign head revision의 최댓값.
  Future<Map<String, int>> _wireFloors(
    DatabaseExecutor ex,
    CatchupBinding b,
  ) async {
    final out = <String, int>{};
    try {
      final scope = v3StateScope(
        owner: b.ownerId,
        dataset: b.dataset,
        local: b.local,
      );
      final rows = await ex.query(
        'v3_client_state',
        columns: ['key', 'value'],
        where: "scope=? AND (key LIKE 'rev:%' OR key LIKE 'head:%')",
        whereArgs: [scope],
      );
      final campaignHead = RegExp(r'^head:campaign:[^:]*:(?:a\d+:)?(.+)$');
      for (final row in rows) {
        final key = row['key'] as String;
        String? id;
        int? value;
        try {
          final map = jsonDecode(row['value'] as String) as Map;
          if (key.startsWith('rev:')) {
            id = key.substring(4);
            value = map['max'] as int?;
          } else {
            final m = campaignHead.firstMatch(key);
            id = m != null ? m.group(1) : key.substring(5);
            value = map['revision'] as int?;
          }
        } catch (_) {
          continue;
        }
        if (id == null || value == null) continue;
        if (value > (out[id] ?? 0)) out[id] = value;
      }
    } on DatabaseException catch (e) {
      // v3_client_state 표가 없으면 floor 0과 같다. 그 밖의 저장 오류는 숨기지 않는다.
      if (!e.toString().contains('no such table')) rethrow;
    }
    return out;
  }

  // X3
  Future<({String? reason, bool changedAttempt})> _link(
    _Run r,
    CatchupPass pass,
    CatchupDirective d,
  ) async {
    final dk = d.key;
    final bmap = r.binding.campaignBinding;
    return _wtx<({String? reason, bool changedAttempt})>(r.auth, (tx) async {
      final f = await _fence(tx, r, expectedVer: pass.ver, passId: pass.id);
      if (f != null) return (reason: f, changedAttempt: false);
      final run = await campaign.loadRun(dk, tx);
      int seq;
      var changed = false;
      if (run == null && await campaign.hasRunHistory(dk, tx)) {
        // G11: run 행만 소실. orphan attempt/동결 이력은 지우지도 PK 충돌로 다시 넣지도
        // 않고 같은 run key로 run 행을 복구한다 (안정 run_id는 v3_client_state에 있다).
        final rec = await campaign.recoverMissingRun(
          dk,
          now: clock(),
          binding: bmap,
          executor: tx,
        );
        if (rec == null) {
          return (reason: 'stale_directive', changedAttempt: false);
        }
        seq = rec;
        changed = true;
      } else if (run == null) {
        // L-a
        final outcome = await campaign.observeSignal(
          dk,
          now: clock(),
          binding: bmap,
          executor: tx,
        );
        if (outcome == CampaignSignalOutcome.staleIgnored ||
            outcome == CampaignSignalOutcome.duplicateIgnored) {
          return (reason: 'stale_directive', changedAttempt: false);
        }
        seq = 1;
        changed = true;
      } else {
        if (run.state == CampaignStates.complete ||
            run.state == CampaignStates.superseded) {
          return (reason: 'run_terminal', changedAttempt: false);
        }
        final a = await campaign.openAttempt(dk, tx);
        if (a == null) {
          return (reason: 'no_open_attempt', changedAttempt: false);
        }
        if (sameCampaignBinding(a.binding, bmap)) {
          // L-b / L-d: 신호·새 attempt 0
          seq = a.seq;
        } else {
          // L-c rollover: commit·demand와 무관, rate limit 비적용
          final out = await campaign.rollAttempt(
            dk,
            reason: CampaignAttemptReasons.rollover,
            expectedSeq: a.seq,
            now: clock(),
            binding: bmap,
            executor: tx,
          );
          if (out != CampaignRollOutcome.rolled) {
            return (reason: 'stale_attempt', changedAttempt: false);
          }
          seq = a.seq + 1;
          changed = true;
        }
      }
      await _writePass(
        pass.copyWith(
          ver: pass.ver + 1,
          phase: PassPhases.handed,
          run: dk,
          attemptSeq: seq,
        ),
        tx,
      );
      await _extendLease(tx, r);
      return (reason: null, changedAttempt: changed);
    });
  }

  // X5 ReRev
  Future<CatchupResult?> _reRevIfUnfrozen(
    _Run r,
    CatchupPass pass,
    CampaignRunKey dk,
    List<String> trace,
    DateTime started,
  ) async {
    var rounds = 0;
    while (true) {
      final run = await campaign.loadRun(dk);
      if (run == null ||
          run.state == CampaignStates.complete ||
          run.checkpoint['manifest_sha256'] is String) {
        return null; // 동결됨: I10, 건드리지 않는다
      }
      if (rounds >= tuning.maxBatches ||
          clock().difference(started) >= tuning.budget) {
        return CatchupResult(CatchupOutcome.yielded, 'budget', trace);
      }
      rounds++;
      final swept = await _sweepRebind(r, pass, started);
      if (swept == null) {
        return CatchupResult(CatchupOutcome.wait, 'stale_version', trace);
      }
      if (swept > 0) trace.add('X2s');
      final made = await _reRevBatch(r, pass, dk, run.attemptSeq);
      if (made == null) {
        return CatchupResult(CatchupOutcome.wait, 'stale_version', trace);
      }
      if (made == 0 && swept == 0) return null;
      if (made == 0) continue;
      trace.add('X5');
      await afterBatchForTest?.call('X5');
    }
  }

  Future<int?> _reRevBatch(
    _Run r,
    CatchupPass pass,
    CampaignRunKey dk,
    int attemptSeq,
  ) async {
    final b = r.binding;
    // 현재 저장 raw 정체성은 tx 밖에서 읽는다 (K8).
    final preview = await store.db.rawQuery(
      '''
SELECT j.source_report_id, j.source_revision FROM source_journal j JOIN (
 SELECT source_report_id, MAX(source_revision) AS rev FROM source_journal
 WHERE local_dataset_id=? AND contributor_fingerprint=? AND dataset_key=?
 AND connection_id=? AND writer_epoch=? AND consent_grant_id=?
 GROUP BY source_report_id
) r ON j.source_report_id=r.source_report_id AND j.source_revision=r.rev
WHERE j.local_dataset_id=? AND j.eligible=1 AND j.personal_save_state='saved'
 AND (j.blocked_reason IS NULL OR j.blocked_reason IN ('','consent_unknown','consent_denied','no_active_context'))
''',
      [
        b.local,
        b.fingerprint,
        b.dataset,
        b.connection,
        b.epoch,
        b.grant,
        b.local,
      ],
    );
    final floors = await _wireFloors(store.db, b);
    final indexRows = await store.db.query(
      'campaign_attempt_source',
      where: 'run_key=? AND attempt_seq<?',
      whereArgs: [dk.stableId, attemptSeq],
    );
    final byKey = <String, List<Map<String, Object?>>>{};
    for (final row in indexRows) {
      (byKey[row['source_key'] as String] ??= []).add(row);
    }
    final targets = <String, int>{}; // source -> floor to exceed
    for (final row in preview) {
      final id = row['source_report_id'] as String;
      final rev = (row['source_revision'] as num).toInt();
      final floor = floors[id] ?? 0;
      var need = rev < floor;
      if (!need) {
        final hist = byKey[v3SourceKey(id)];
        if (hist != null && hist.any((h) => h['content_revision'] == rev)) {
          // (b) 같은 revision을 다른 내용에 재사용하지 않는다.
          final loaded = await loadRaw(id).catchError(
            (_) => const RawSnapshotLoad(RawSnapshotState.unavailable),
          );
          if (loaded.state == RawSnapshotState.ready &&
              loaded.snapshot != null) {
            final snap = loaded.snapshot!;
            final raw = snap['raw'];
            final rawSha = raw is Map ? raw['sha256'] : null;
            final supp = snap['supplement_sha256'];
            need = hist.any(
              (h) =>
                  h['content_revision'] == rev &&
                  (h['raw_sha'] != rawSha || h['supp_sha'] != supp),
            );
          }
        }
      }
      if (need && targets.length < tuning.batchSize) {
        targets[id] = floor;
      }
    }
    if (targets.isEmpty) return 0;
    final headNs = campaignHeadNamespace(dk.generation, attemptSeq);
    return _wtx<int?>(r.auth, (tx) async {
      if (await _fence(tx, r, expectedVer: pass.ver, passId: pass.id) != null) {
        return null;
      }
      final run = await campaign.loadRun(dk, tx);
      if (run == null ||
          run.attemptSeq != attemptSeq ||
          run.checkpoint['manifest_sha256'] is String) {
        return 0; // 이미 동결·전환됨
      }
      // 현재 attempt namespace에 이미 고정된 source는 건드리지 않는다 (I10).
      final fixedHeads = await _currentHeads(tx, b, headNs);
      var made = 0;
      for (final entry in targets.entries) {
        final id = entry.key;
        if (fixedHeads.contains(id)) continue;
        // 복제 원행은 **현재 binding(fp·dataset·connection·epoch·grant)의 최신 행**이다.
        // 다른 fingerprint/binding 행은 복제하지 않고 floor 계산에만 쓴다 (K3).
        final mineRows = await tx.rawQuery(
          'SELECT * FROM source_journal WHERE local_dataset_id=? AND source_report_id=? '
          'AND contributor_fingerprint=? AND dataset_key=? AND connection_id=? '
          'AND writer_epoch=? AND consent_grant_id=? ORDER BY source_revision DESC LIMIT 1',
          [
            b.local,
            id,
            b.fingerprint,
            b.dataset,
            b.connection,
            b.epoch,
            b.grant,
          ],
        );
        if (mineRows.isEmpty) continue;
        // 삭제·적격성은 그 계정/데이터셋의 **전체 최신 행**으로 tx 안에서 다시 확인한다:
        // 명시 삭제 표시나 불가 사유를 새 행으로 지우지 않는다.
        final overall = await tx.rawQuery(
          'SELECT eligible, personal_save_state, blocked_reason FROM source_journal '
          'WHERE local_dataset_id=? AND source_report_id=? AND contributor_fingerprint=? '
          'AND dataset_key=? ORDER BY source_revision DESC LIMIT 1',
          [b.local, id, b.fingerprint, b.dataset],
        );
        if (!_resendable(overall.first) || !_resendable(mineRows.first)) {
          continue;
        }
        final row = mineRows.first;
        final anyMax =
            (await tx.rawQuery(
                  'SELECT MAX(source_revision) m FROM source_journal '
                  'WHERE local_dataset_id=? AND source_report_id=?',
                  [b.local, id],
                )).first['m']
                as int? ??
            0;
        final maxFrozen = await _maxFrozenRevision(tx, dk, v3SourceKey(id));
        final base = maxFrozen > anyMax ? maxFrozen : anyMax;
        final rev = await _allocRevision(
          tx,
          entry.value > base ? entry.value : base,
          0,
        );
        final newId = newUuidV4();
        final cloned = Map<String, Object?>.from(row)
          ..addAll({
            'event_id': newId,
            'capture_trigger': 'consent_catchup',
            'source_revision': rev,
            'rebuild_run_id': null,
            for (final k in [
              'ack_status',
              'receipt_id',
              'acked_at',
              'projection_status',
              'blocked_reason',
            ])
              k: null,
          });
        await tx.insert('source_journal', cloned);
        await store.setMeta('ccm:${pass.id}:$id:rr$rev', newId, tx);
        made++;
      }
      await _extendLease(tx, r);
      return made;
    });
  }

  /// 재전송 후보가 될 수 있는 행인가 (rebind와 같은 적격성).
  static bool _resendable(Map<String, Object?> row) =>
      row['eligible'] == 1 &&
      row['personal_save_state'] == 'saved' &&
      _rebindableBlocked.contains(row['blocked_reason']);

  Future<Set<String>> _currentHeads(
    DatabaseExecutor tx,
    CatchupBinding b,
    String headNs,
  ) async {
    final out = <String>{};
    try {
      final scope = v3StateScope(
        owner: b.ownerId,
        dataset: b.dataset,
        local: b.local,
      );
      final prefix = 'head:$headNs';
      final rows = await tx.query(
        'v3_client_state',
        columns: ['key'],
        where: 'scope=? AND substr(key,1,?)=?',
        whereArgs: [scope, prefix.length, prefix],
      );
      for (final row in rows) {
        out.add((row['key'] as String).substring(prefix.length));
      }
    } on DatabaseException catch (e) {
      if (!e.toString().contains('no such table')) rethrow;
    }
    return out;
  }

  Future<int> _maxFrozenRevision(
    DatabaseExecutor tx,
    CampaignRunKey dk,
    String sourceKey,
  ) async {
    final rows = await tx.rawQuery(
      'SELECT MAX(content_revision) AS m FROM campaign_attempt_source '
      'WHERE run_key=? AND source_key=?',
      [dk.stableId, sourceKey],
    );
    return rows.isEmpty ? 0 : (rows.first['m'] as num?)?.toInt() ?? 0;
  }

  // X4
  Future<CatchupResult?> _demandRoll(
    _Run r,
    CatchupPass pass,
    CampaignRunKey dk,
    List<String> trace,
  ) async {
    final run = await campaign.loadRun(dk);
    if (run == null ||
        run.state == CampaignStates.complete ||
        run.state == CampaignStates.superseded ||
        run.checkpoint['commit_acked'] != true) {
      return null;
    }
    final frozenSha = run.checkpoint['manifest_sha256'];
    if (frozenSha is! String) return null;
    // D1: live board digest != frozen digest
    final live = await board.live(r.binding);
    String? reason;
    if (campaignManifestSha(live) != frozenSha) {
      reason = CampaignAttemptReasons.contentChange;
    } else {
      // D2: 동결 candidate 중 floor가 올라가 stale이 됐고 head가 없다.
      final floors = await _wireFloors(store.db, r.binding);
      final heads = await _currentHeads(
        store.db,
        r.binding,
        campaignHeadNamespace(dk.generation, run.attemptSeq),
      );
      final idx = await store.db.query(
        'campaign_attempt_source',
        where: 'run_key=? AND attempt_seq=? AND state=?',
        whereArgs: [dk.stableId, run.attemptSeq, 'candidate'],
      );
      final journalIds = await _sourceIdsByKey(r.binding);
      for (final row in idx) {
        final id = journalIds[row['source_key']];
        if (id == null) continue;
        if ((floors[id] ?? 0) > (row['content_revision'] as num).toInt() &&
            !heads.contains(id)) {
          reason = CampaignAttemptReasons.staleTarget;
          break;
        }
      }
    }
    if (reason == null) return null;
    trace.add('X4');
    // rate limit (§R): 저장 기록 + 시계로 매번 재계산
    return _wtx<CatchupResult?>(r.auth, (tx) async {
      if (await _fence(tx, r, expectedVer: pass.ver, passId: pass.id) != null) {
        return CatchupResult(CatchupOutcome.wait, 'stale_version', trace);
      }
      final now = clock();
      final rateText = await store.meta(rateKey(dk), tx);
      final rolls = <DateTime>[];
      if (rateText != null) {
        try {
          for (final ms in (jsonDecode(rateText) as Map)['rolls'] as List) {
            rolls.add(
              DateTime.fromMillisecondsSinceEpoch(ms as int, isUtc: true),
            );
          }
        } catch (_) {}
      }
      if (catchupRollsExhausted(rolls, tuning)) {
        // run당 상한(D53): 새 판을 더 열지 않는다. 현재 판의 전송·reconcile은 계속된다.
        return CatchupResult(CatchupOutcome.wait, 'attempt_budget', trace);
      }
      final earliest = catchupEarliestRoll(now, rolls, tuning);
      if (earliest != null) {
        await store.setMeta(
          rateKey(dk),
          jsonEncode({
            'rolls': [for (final t in rolls) t.millisecondsSinceEpoch],
            'due': earliest.millisecondsSinceEpoch,
          }),
          tx,
        );
        return CatchupResult(
          CatchupOutcome.wait,
          'attempt_rate',
          trace,
          nextEligibleAt: earliest,
        );
      }
      // 사전 판정의 근거(동결 판과 commit)를 tx 안에서 다시 확인한다.
      final cur = await campaign.loadRun(dk, tx);
      if (cur == null ||
          cur.attemptSeq != run.attemptSeq ||
          cur.state == CampaignStates.complete ||
          cur.state == CampaignStates.superseded ||
          cur.checkpoint['commit_acked'] != true ||
          cur.checkpoint['manifest_sha256'] != frozenSha) {
        return CatchupResult(CatchupOutcome.wait, 'stale_attempt', trace);
      }
      final out = await campaign.rollAttempt(
        dk,
        reason: reason!,
        expectedSeq: run.attemptSeq,
        now: now,
        binding: r.binding.campaignBinding,
        executor: tx,
      );
      if (out != CampaignRollOutcome.rolled) {
        return CatchupResult(CatchupOutcome.wait, 'stale_attempt', trace);
      }
      final kept = [...rolls, now];
      await store.setMeta(
        rateKey(dk),
        jsonEncode({
          'rolls': [for (final t in kept) t.millisecondsSinceEpoch],
        }),
        tx,
      );
      final p = await _readPass(pass.id, tx);
      await _writePass(
        p!.copyWith(ver: p.ver + 1, attemptSeq: run.attemptSeq + 1),
        tx,
      );
      await _extendLease(tx, r);
      return CatchupResult(CatchupOutcome.progressed, 'roll:$reason', trace);
    });
  }

  Future<Map<String, String>> _sourceIdsByKey(CatchupBinding b) async {
    final rows = await store.db.rawQuery(
      'SELECT DISTINCT source_report_id FROM source_journal '
      'WHERE local_dataset_id=? AND dataset_key=? AND contributor_fingerprint=?',
      [b.local, b.dataset, b.fingerprint],
    );
    return {
      for (final row in rows)
        v3SourceKey(row['source_report_id'] as String):
            row['source_report_id'] as String,
    };
  }
}
