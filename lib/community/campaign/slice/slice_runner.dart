// M1f 앱 실행 주기 배선 (v7 Part A, 정본 Part B §7 의사코드).
//
// driver 하나가 여섯 유닛을 [M2, N, R, C.recv, C.local, G] 순서로 withUnit으로 실행하고,
// 실제 결과별 retry를 한 번만 저장한 뒤 소유자 due를 합성해 finishWithPlan으로 끝낸다.
// 유닛 본문(M1c lane·M1d reconcile/gc·M1e runDue/sweep·M2 run)은 소유 단위가 구현하며
// 이 파일은 SliceUnit 인터페이스로만 연결한다.
library;

import 'dart:async';

import '../../diagnostics/runtime_diagnostics.dart';

import '../../catchup/auth_fence_port.dart';
import '../../auth/authorized_sql.dart' as sql;
import '../../auth/auth_commit_fence.dart' as core;
import '../../auth/prepared_auth_unit.dart';
import 'auth_product_adapters.dart' show M1fAuthWritePort;
import 'slice_auth_services.dart';
import '../control/control_channel.dart';
import '../control/control_executor.dart';
import '../control/control_plan.dart';
import '../control/control_types.dart';
import '../control/ownership.dart';

/// 유닛 실행 결과(실제 slice 결과). 같은 outcomeId 재생은 카운터·시각을 올리지 않는다.
enum UnitResultKind {
  progress,
  yieldProgress,
  noProgress,
  waitExternal,
  blocked,
}

class UnitRunResult {
  const UnitRunResult(this.kind, {this.workIdentity = 'w0', this.outcomeId});
  final UnitResultKind kind;
  final String workIdentity;
  final String? outcomeId;
}

/// 공통 stop·scope 상실: 남은 유닛을 더 실행하지 않는다.
class StopOrLostScope implements Exception {
  const StopOrLostScope([this.reason = 'stop'])
    : dbIdentity = false,
      observedDb = null;
  const StopOrLostScope.dbIdentity({this.observedDb})
    : reason = 'db_mismatch',
      dbIdentity = true;
  final String reason;

  /// true면 업무 DB identity 불일치/소실이다: slice가 Running driver로 DbResetObserved를 통지한다.
  /// [observedDb]가 null이면 UUID 소실(파일 유실)이다.
  final bool dbIdentity;
  final String? observedDb;
}

class SliceContext {
  SliceContext({
    required this.dbUuid,
    required this.sampleNowMs,
    required this.scope,
    this.executor,
    this.auth,
    this.authSession,
    this.networkAllowed,
  });

  /// 업로드용 gate·필수 버전 잠금·UploadPause를 지연 평가한다. 네트워크 유닛만 부른다.
  final Future<bool> Function()? networkAllowed;

  /// 이 유닛의 요청 scope로 slice 입구에서 고정한 ticket. 실행·최종 due에서 같은 객체를 쓴다.
  final AuthTicket? auth;

  /// Authprod prepared-unit body binding. Product paths populate it in stage 2;
  /// registry consumers require it rather than falling back to a raw writer.
  final sql.UnitAuthSession? authSession;
  sql.UnitSqlRunner? get writeRunner => authSession?.write;
  core.AuthExecutionContext? get execution => authSession?.execution;

  /// 유닛이 업무 쓰기를 `executor.withWrite(fence, …)`로 감싸는 데 쓴다.
  final ControlExecutor? executor;
  final String dbUuid;
  final int sampleNowMs;
  final Object? scope;
}

/// 여섯 유닛의 공통 형태.
abstract class SliceUnit {
  /// U-M2 | U-N | U-R | U-C.recv | U-C.local | U-G
  String get name;

  /// 이전 게이트(v2 §V2-4.2 C0~C11 등) 평가. false면 이번 slice에서 실행하지 않는다.
  Future<bool> gateAllows(SliceContext c);

  /// Native Running driver 아래에서 요청 scope를 읽고, 어떤 gate/body보다 먼저 pin한다.
  /// 업무 scope가 있는 유닛은 override한다. DB identity는 별도로 native bound와 비교한다.
  Future<Map<String, Object?>> authScope(SliceContext c) async => const {};

  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence fence,
    List<Future<Object?>> children,
  );

  /// 읽기 전용 소유 due (같은 sampleNow). owner가 이미 적용한 하한을 낮추지 않는다.
  Future<OwnerDue> due(SliceContext c);

  /// 하한 키 `(db_uuid, unit, work_identity)`의 work_identity.
  String workIdentity(SliceContext c) => 'w0';
}

enum SliceStatus {
  ran,
  coalesced,
  waiting, // Recovering/Stopped/Suspended 등 typed wait
  unavailable,
}

class SliceResult {
  SliceResult(this.status, this.reason, this.trace, {this.plan});
  final SliceStatus status;
  final String reason;
  final List<String> trace; // 진입한 유닛 이름과 단계
  final PlanGoal? plan;

  /// Worker 완료 증거: broker가 소유 종료를 확인한 경우에만 설정된다 (resourcesEnded:true의 유일한 근거).
  WorkerCompletionProof? completion;
  @override
  String toString() => 'Slice($status,$reason,$trace)';
}

class _PreparedSlice extends SliceResult {
  _PreparedSlice(this.tickets, this.active, List<String> trace)
    : super(SliceStatus.ran, 'prepared', trace);
  final Map<SliceUnit, AuthTicket> tickets;
  final List<SliceUnit> active;
}

class CampaignSliceRunner {
  CampaignSliceRunner({
    required this.client,
    required this.units,
    required this.dbUuid,
    required this.wallMs,
    required this.newId,
    this.scope,
    this.constraintsDigest = 'c0',
    this.maxPlanTries = 3,
    this.authFence,
    this.sessionReader,
    this.networkAllowed,
    this.bootstrapDb,
    this.localDbUuid,
    this.unitsBuilder,
    this.authServicesBuilder,
  }) : executor = ControlExecutor(control: client, newRequestId: newId);

  final CampaignControlClient client;
  final List<SliceUnit> units;

  /// 지정되면 입장·DB 확인 **뒤에** 유닛 목록을 만든다(업무 store를 입장 전에 열지 않기 위함).
  final Future<List<SliceUnit>> Function()? unitsBuilder;
  final Future<String> Function() dbUuid;
  final int Function() wallMs;
  final String Function() newId;
  final Object? scope;
  final String constraintsDigest;
  final int maxPlanTries;
  final ControlExecutor executor;

  /// 공통 인증 세대(sol-m3a 서비스). 둘 다 주어지면 slice 입구에서 ticket을 고정한다.
  final AuthFencePort? authFence;
  final AuthSessionReader? sessionReader;
  final Future<SliceAuthServices> Function()? authServicesBuilder;
  final Future<bool> Function()? networkAllowed;

  /// bootstrap 전용([runBootstrap]): DB를 열어 검증하고 incarnation을 (없으면) 만든다. 정상 입장 경로에서는 부르지 않는다.
  final Future<String> Function()? bootstrapDb;

  /// 정상 경로의 읽기 전용 DB UUID. **입장(Running) 뒤에만** 부른다. null이면 아직 식별되지 않음(생성하지 않는다).
  final Future<String?> Function()? localDbUuid;

  static const order = ['U-M2', 'U-N', 'U-R', 'U-C.recv', 'U-C.local', 'U-G'];

  /// 최초 부팅 bootstrap 전용 경로 (R2-P2-A). body 권한이 없다: handshake가 끝나면 바로 돌아온다.
  /// - capability가 없으면(이미 Ready·replay·grant:false) DB를 열지 않는다.
  /// - capability가 있을 때만 [openAndVerifyDb]로 DB를 열어 UUID를 확인/생성하고, 그 Future가
  ///   실제로 끝난 뒤 BootstrapDbVerified를 보낸다. driver 입장·유닛·계획은 이 경로에 없다.
  Future<SliceResult> runBootstrap({
    WorkerSession? session,

    /// Foreground auth install: when OUR bootstrap I/O has finished without a verified DB, tell native to
    /// release our capability (bootstrapActualEnd) so a same-process retry is not stuck on Busy. The Worker
    /// path leaves this false: its bootstrap channel reports the actual end itself.
    bool endCapabilityOnFailure = false,
  }) async {
    final open = bootstrapDb;
    if (open == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_unavailable',
      );
      return SliceResult(SliceStatus.waiting, 'bootstrap_unavailable', []);
    }
    RuntimeDiagnostics.emit(RuntimeDiagEvent.bootstrap, RuntimeDiagStage.start);
    final trace = <String>[];
    final broker = executor.broker;
    final bootstrapOp = broker.beginBootstrapScope();
    if (bootstrapOp == null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_observed',
      );
      return SliceResult(SliceStatus.waiting, 'bootstrap_observed', trace);
    }
    final beginRequest = broker.prepareBootstrapRequest(bootstrapOp, newId());
    SliceResult done(SliceStatus st, String reason) {
      broker.endBootstrapScope(bootstrapOp);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: reason,
      );
      final r = SliceResult(st, reason, trace);
      if (session != null) r.completion = broker.completionProof(session);
      return r;
    }

    // Foreground end obligation (Astra 41e3c317): fixed on the bootstrap record when native Granted, kept
    // until native CONFIRMS that capability is gone. OwnedIoRunning -> WorkQuiescent -> EndInFlight ->
    // ClosedOwned, or CleanupPending (the scope stays registered: no new bootstrap I/O, no admission).
    BootstrapEnd? ownedEnd;
    Future<bool> sendOwnedEnd(BootstrapEnd end) async {
      try {
        final r = await client.bootstrapActualEnd(
          capability: end.capability,
          requestId: end.requestId,
          ledgerEpoch: end.ledgerEpoch,
          processEpoch: end.processEpoch,
        );
        // Only the method's own confirmation counts; ProtocolUnknown / wrong shape is NOT an end.
        return r.code == 'Ended';
      } on ControlError catch (e) {
        if (e.code != 'Stale') return false;
        // Native identity moved on: the old process (and with it the capability) is gone — but only a VALID
        // status proves that. A null / malformed / ProtocolUnknown status stays Pending; only a Ready/Recovering
        // status carrying well-formed epoch identifiers is compared with the ORIGINAL identity (never rewritten).
        try {
          final st = await client.status();
          final uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
          final process = st.data['processEpoch'], ledger = st.data['ledgerEpoch'];
          if ((st.code != 'Ready' && st.code != 'Recovering') ||
              process is! String ||
              ledger is! String ||
              !uuid.hasMatch(process) ||
              !uuid.hasMatch(ledger)) {
            return false;
          }
          return process != end.processEpoch || ledger != end.ledgerEpoch;
        } catch (_) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }

    // Only after our own bootstrap Future has settled (never while it can still touch the DB). True when no
    // obligation remains (nothing owned, or native confirmed the end); false leaves CleanupPending.
    Future<bool> releaseOwnedCapability() async {
      final end = ownedEnd;
      if (!endCapabilityOnFailure || end == null) return true;
      ownedEnd = null;
      broker.registerBootstrapEnd(bootstrapOp, end, () => sendOwnedEnd(end));
      for (var i = 0; i < 3; i++) {
        if (await broker.runBootstrapCleanup(bootstrapOp)) return true;
      }
      return false;
    }

    SliceResult pendingDone() {
      // The scope is NOT ended: the owner keeps the original end request until native confirms it.
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.result,
        code: 'bootstrap_cleanup_pending',
      );
      return SliceResult(SliceStatus.unavailable, 'cleanup_pending', trace);
    }

    Future<SliceResult> failDone(SliceStatus st, String reason) async =>
        await releaseOwnedCapability() ? done(st, reason) : pendingDone();

    try {
      final status = await client.status(); // native-only; no business I/O.
      if (status.code == 'Ready' && status.data['boundDbUuid'] != null) {
        broker.confirmRequest(
          beginRequest,
        ); // unsent request; no native allocation
        session?.bootstrapEmptyScope = true;
        return done(SliceStatus.waiting, 'bootstrap_no_grant');
      }
      final b = await client.beginBootstrap(requestId: beginRequest);
      final cap = b.data['capability'] as String?;
      final hasCap = cap != null && cap.isNotEmpty;
      if (!b.grant && hasCap) {
        // capability는 있는데 최초 grant가 아니다: 같은 engine의 다른 bootstrap 실행을 관찰했다.
        // 우리 I/O가 아니므로 완료 proof 없음(Observed).
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.observed,
          code: 'bootstrap_observed',
        );
        trace.add('bootstrap:observed');
        broker.endBootstrapScope(bootstrapOp);
        return SliceResult(SliceStatus.waiting, 'bootstrap_observed', trace);
      }
      if (!b.grant || !hasCap) {
        // 이미 Ready·다른 engine이 bootstrap 중(Busy): 이 dispatcher의 bootstrap scope는 비어 있다.
        trace.add('bootstrap:no_grant');
        session?.bootstrapEmptyScope = true;
        return done(SliceStatus.waiting, 'bootstrap_no_grant');
      }
      // 최초 capability: 자기 I/O를 시작한다. 이 Future가 실제로 끝날 때까지 완료 증거는 없다.
      session?.bootstrapIoStarted = true;
      if (endCapabilityOnFailure) {
        ownedEnd = BootstrapEnd(
          capability: cap,
          requestId: newId(),
          ledgerEpoch: client.ledgerEpoch ?? '',
          processEpoch: client.processEpoch ?? '',
        );
      }
      String uuid;
      try {
        uuid = await broker.runWork(bootstrapOp, open);
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.observed,
          code: 'db_local_verified',
          db: uuid,
        );
      } catch (e) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.bootstrap,
          RuntimeDiagStage.error,
          code: 'bootstrap_failed',
          error: e,
        );
        session?.bootstrapIoEnded = true; // 예외로 끝났다 = I/O가 끝났다
        return await failDone(SliceStatus.unavailable, 'bootstrap_failed');
      }
      session?.bootstrapIoEnded = true;
      final v = await client.bootstrapDbVerified(capability: cap, dbUuid: uuid);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.observed,
        code: v.code,
        db: uuid,
      );
      trace.add('bootstrap:${v.code == 'Ready' ? 'ready' : 'not_ready'}');
      if (v.code != 'Ready') {
        return await failDone(SliceStatus.waiting, 'Recovering');
      }
      return done(
        v.code == 'Ready' ? SliceStatus.ran : SliceStatus.waiting,
        v.code == 'Ready' ? 'BootstrapReady' : 'Recovering',
      );
    } on ControlError catch (e) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: e.code,
        error: e,
      );
      // 자기 I/O가 시작됐고 아직 끝나지 않았을 수는 없다(await 완료 후에만 여기 온다).
      return await failDone(SliceStatus.unavailable, e.code);
    } catch (e) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.error,
        code: 'bootstrap_failed',
        error: e,
      );
      return failDone(SliceStatus.unavailable, 'bootstrap_failed');
    }
  }

  /// [claimedHandle]: WM ticket을 native가 engine 생성 전에 claim해 이미 Reserved인 driver.
  /// 없으면 foreground/주기 trigger로 입장한다.
  ///
  /// 순서(R2-P2-A/B): native-only 상태(status) → 입장(native가 정한 bound DB 기준, 업무 DB 접근 0)
  /// → 입장 권한 아래에서만 업무 DB 확인·인증 ticket 고정 → 유닛. claim된 Reserved handle은
  /// 어떤 반환/예외에서도 소유 수명 안에서 입장 또는 종료(End)된다.
  Future<SliceResult> runSlice(
    String trigger, {
    String? claimedHandle,
    WorkerSession? session,
  }) async {
    final trace = <String>[];
    await executor.broker
        .retryPendingCleanups(); // 소유자가 남긴 종료 의무 재시도(관찰자 호출 아님)
    // epoch는 status가 확보한다. claimed handle의 종료는 유효 epoch가 필요하므로 status를 재시도한다.
    ControlReply? st;
    ControlError? statusError;
    for (var i = 0; i < (claimedHandle == null ? 1 : 3); i++) {
      try {
        st = await client.status();
        break;
      } on ControlError catch (e) {
        statusError = e;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (st == null) {
      if (claimedHandle != null) trace.add('cleanup_pending:$claimedHandle');
      return SliceResult(
        SliceStatus.unavailable,
        claimedHandle != null ? 'cleanup_pending' : statusError!.code,
        trace,
      );
    }
    final db = st.data['boundDbUuid'] as String?;
    if (db == null) {
      // Recovering: bootstrap은 runBootstrap()의 몫이다. 이 경로는 DB도 driver도 건드리지 않는다.
      // 받은 handle은 우리가 입장한 적이 없고 원 실행 여부도 알 수 없으므로 End하지 않는다.
      if (claimedHandle != null) trace.add('observation_only:$claimedHandle');
      return SliceResult(SliceStatus.waiting, 'Recovering', trace);
    }
    String driverHandle;
    OperationRecord? reservedOp;
    if (claimedHandle != null) {
      driverHandle = claimedHandle;
      // 받은 handle: 소유 증거 없음. 입장 시도만 하고, 관찰되면 unownedClaimRefs로 센다.
    } else {
      ControlReply entry;
      String driverReq;
      try {
        driverReq = executor.broker.registerAllocationRequest(newId());
        entry = await client.enterOrCoalesceDriver(db, requestId: driverReq);
      } on ControlError catch (e) {
        return SliceResult(SliceStatus.unavailable, e.code, trace);
      }
      if (entry.code == 'Coalesced') {
        return SliceResult(SliceStatus.coalesced, 'Coalesced', trace);
      }
      if (entry.code != 'Reserved') {
        return SliceResult(SliceStatus.waiting, entry.code, trace);
      }
      driverHandle = entry.data['handle'] as String;
      // 이 호출의 고유 allocation 요청이 만든 예약만 capability를 가진다.
      reservedOp =
          executor.broker.ownsAllocation(driverReq, replayed: entry.replayed)
          ? executor.broker.adoptReservation(driverHandle, db, OpKind.driver)
          : null;
      if (reservedOp == null) {
        return SliceResult(SliceStatus.waiting, 'Observer', trace);
      }
    }
    SliceResult? result;
    final UnitOutcome<SliceResult> out;
    try {
      out = await executor.withReservedUnit<SliceResult>(
        handle: driverHandle,
        dbUuid: db,
        scope: scope,
        isDriver: true,
        reserved: reservedOp,
        session: session,
        body: (fence, children) async {
          result = await _body(trigger, driverHandle, db, trace, children);
          return result!;
        },
        finalizeDriver: (prepared) async {
          if (prepared is! _PreparedSlice) return prepared;
          return _finishWithPlan(
            driverHandle,
            db,
            trace,
            prepared.tickets,
            prepared.active,
          );
        },
      );
    } on UnitCleanupPending catch (e) {
      // 입장 전 예외나 종료 호출 실패 뒤에도 handle을 끝내지 못했다: 종료 의무가 남았음을 알린다.
      trace.add('cleanup_pending:${e.handle}');
      return SliceResult(SliceStatus.unavailable, 'cleanup_pending', trace);
    } catch (_) {
      // withReservedUnit이 입장 전 예외는 handle을 끝낸 뒤, body 예외는 finally에서 종료를 마친 뒤
      // 여기로 온다. 결과는 위장하지 않는다.
      return SliceResult(SliceStatus.unavailable, 'slice_failed', trace);
    }
    if (!out.didRun) {
      // 입장 못한 모든 경우(AlreadyEntered·Stopped·Fenced·Ended 등)는 **관찰**이다. 같은 handle의 원
      // 실행(Running/Fenced이지만 Future가 아직 도는 경우 포함)이 없다는 증거가 아니므로 End하지 않는다.
      // 정말 미입장 Reserved였다면 native가 stop/거절 시 스스로 never_entered로 종료한다.
      if (claimedHandle != null) {
        trace.add('observation_only:$driverHandle');
        session?.unownedClaimRefs++;
      }
      return SliceResult(SliceStatus.waiting, out.grant, trace);
    }
    // 종료 뒤: control outbox 적용만 (업무 DB 접근 없음).
    try {
      await client.repairPendingDeliveries(limit: 5);
    } catch (_) {}
    final r = out.value!;
    // 소유한 모든 연산이 확인되어 닫혔을 때만 Worker 완료 증거를 붙인다.
    if (session != null) {
      r.completion = executor.broker.completionProof(session);
    }
    return r;
  }

  Future<SliceResult> _body(
    String trigger,
    String driverHandle,
    String db,
    List<String> trace,
    List<Future<Object?>> driverChildren,
  ) async {
    // 입장 권한(Running) 아래에서만 업무 DB와 인증 ticket을 확인한다 (R2-P2-A/E).
    final localFn = localDbUuid;
    if (localFn != null) {
      String? local;
      try {
        local = await localFn();
      } catch (_) {
        // 읽기 실패는 UUID 소실의 증거가 아니다(Unknown): Ready로 취급하지도, reset으로 단정하지도
        // 않는다. 업무 접근 없이 driver를 끝내고 다음 평가에 맡긴다.
        await _endWithoutPlan(driverHandle, 'failed');
        return SliceResult(SliceStatus.waiting, 'db_unreadable', trace);
      }
      // 정상 입장 시점에 bound된 DB의 UUID가 **없다**: 파일 소실/UUID 불명이다 (native r1:
      // observedDbUuid=null). 새 UUID를 만들거나 옛 handle을 옮기지 않고 reset 복구에 맡긴다.
      if (local == null) {
        return _dbMismatch(
          driverHandle,
          null,
          trace,
          reason: 'db_unidentified',
        );
      }
      if (local != db) return _dbMismatch(driverHandle, local, trace);
    }
    final sampleNow = wallMs();
    final List<SliceUnit> active = unitsBuilder != null
        ? await unitsBuilder!()
        : units;
    final services = await authServicesBuilder?.call();
    final authority =
        services?.authority ?? authFence ?? const UnavailableAuthFence();
    final reader =
        services?.sessionReader ??
        sessionReader ??
        const UnavailableAuthSessionReader();
    final tickets = <SliceUnit, AuthTicket>{};
    final group = PreparedAuthGroup<UnitRunResult>();
    final nativeHandles = <SliceUnit, String>{};
    final identities = <SliceUnit, String>{};
    final ranBodies = <SliceUnit>{};
    final byName = {for (final u in active) u.name: u};
    final ordered = [
      for (final name in order)
        if (byName[name] != null) byName[name]!,
    ];
    var stopped = false;
    StopOrLostScope? dbLost;
    AuthUnavailable? preparationFailure;
    SliceContext contextFor(SliceUnit u, {sql.UnitAuthSession? session}) =>
        SliceContext(
          dbUuid: db,
          sampleNowMs: sampleNow,
          scope: scope,
          executor: executor,
          auth: session?.ticket ?? tickets[u],
          authSession: session,
          networkAllowed: networkAllowed,
        );
    try {
      // Enter all exact child owners, capture in their zones, and hold the
      // ORIGINAL actual Futures open. No gate/body runs until every pin agrees.
      for (final unit in ordered) {
        UnitFence? nativeFence;
        final ticket = await group.prepare(
          () => PreparedAuthUnit.launch<UnitRunResult>(
            authority: authority,
            reader: reader,
            scope: () => unit.authScope(contextFor(unit)),
            track: driverChildren.add,
            enter: (body) async {
              final out = await executor.withUnit<UnitRunResult?>(
                unit: unit.name,
                dbUuid: db,
                scope: scope,
                parent: driverHandle,
                body: (fence, children) async {
                  nativeFence = fence;
                  nativeHandles[unit] = fence.handle;
                  RuntimeDiagnostics.emit(
                    RuntimeDiagEvent.unit,
                    RuntimeDiagStage.entered,
                    unit: unit.name,
                    db: db,
                    handle: fence.handle,
                    parent: driverHandle,
                  );
                  final owner = executor.broker.active(fence.handle);
                  if (owner == null || !owner.isOwner) {
                    throw const AuthUnavailable('unit_not_owned');
                  }
                  final port = M1fAuthWritePort(
                    client: client,
                    broker: executor.broker,
                    parent: owner,
                    identity: core.AuthExecutionIdentity(
                      ledgerEpoch: client.ledgerEpoch ?? '',
                      processEpoch: client.processEpoch ?? '',
                      engineId: client.engineId ?? '',
                      handle: fence.handle,
                      dbUuid: db,
                    ),
                  );
                  return core.AuthExecutionContext.run(
                    port,
                    (execution) => body(execution, children),
                  );
                },
              );
              if (!out.didRun) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.observed,
                  unit: unit.name,
                  db: db,
                  parent: driverHandle,
                  code: out.grant,
                );
                throw AuthUnavailable('native_${out.grant}');
              }
              RuntimeDiagnostics.emit(
                RuntimeDiagEvent.unit,
                RuntimeDiagStage.ended,
                unit: unit.name,
                db: db,
                parent: driverHandle,
                handle: out.handle,
                code: out.value?.kind.name ?? 'skipped',
              );
              return out.value;
            },
            body: (session) async {
              final ctx = contextFor(unit, session: session);
              bool allowed;
              try {
                allowed = await unit.gateAllows(ctx);
              } catch (_) {
                allowed = false;
              }
              if (!allowed) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.skipped,
                  unit: unit.name,
                  db: db,
                  parent: driverHandle,
                  handle: nativeHandles[unit],
                  code: 'gate_closed',
                );
                trace.add('gate:${unit.name}:closed');
                return const UnitRunResult(UnitResultKind.waitExternal);
              }
              final identity = unit.workIdentity(ctx);
              identities[unit] = identity;
              int? bound;
              try {
                bound = await _lowerBound(db, unit.name, identity);
              } on ControlError {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.skipped,
                  unit: unit.name,
                  db: db,
                  parent: driverHandle,
                  handle: nativeHandles[unit],
                  code: 'bound_unknown',
                );
                trace.add('gate:${unit.name}:bound_unknown');
                return const UnitRunResult(UnitResultKind.waitExternal);
              }
              if (bound != null && bound > sampleNow) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.skipped,
                  unit: unit.name,
                  db: db,
                  parent: driverHandle,
                  handle: nativeHandles[unit],
                  code: 'backoff',
                );
                trace.add('gate:${unit.name}:backoff');
                return const UnitRunResult(UnitResultKind.waitExternal);
              }
              RuntimeDiagnostics.emit(
                RuntimeDiagEvent.unit,
                RuntimeDiagStage.bodyStart,
                unit: unit.name,
                db: db,
                handle: nativeHandles[unit],
                parent: driverHandle,
              );
              trace.add('run:${unit.name}');
              ranBodies.add(unit);
              UnitRunResult result;
              try {
                result = await unit.run(ctx, nativeFence!, session.children);
              } on StopOrLostScope catch (e) {
                stopped = true;
                if (e.dbIdentity) dbLost = e;
                trace.add('stop:${unit.name}');
                result = const UnitRunResult(UnitResultKind.waitExternal);
              } on AuthStale {
                stopped = true;
                trace.add('stop:${unit.name}');
                result = const UnitRunResult(UnitResultKind.waitExternal);
              } on core.AuthFenceWait catch (e) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.error,
                  unit: unit.name,
                  db: db,
                  handle: nativeHandles[unit],
                  parent: driverHandle,
                  code: e.code,
                  error: e,
                );
                rethrow;
              } on UnitCleanupPending catch (e) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.cleanupPending,
                  unit: unit.name,
                  db: db,
                  handle: nativeHandles[unit],
                  parent: driverHandle,
                  error: e,
                );
                rethrow;
              } catch (e) {
                RuntimeDiagnostics.emit(
                  RuntimeDiagEvent.unit,
                  RuntimeDiagStage.error,
                  unit: unit.name,
                  db: db,
                  handle: nativeHandles[unit],
                  parent: driverHandle,
                  error: e,
                );
                trace.add('fail:${unit.name}');
                result = UnitRunResult(
                  UnitResultKind.noProgress,
                  workIdentity: identity,
                  outcomeId: newId(),
                );
              }
              RuntimeDiagnostics.emit(
                RuntimeDiagEvent.unit,
                RuntimeDiagStage.bodyResult,
                unit: unit.name,
                db: db,
                handle: nativeHandles[unit],
                parent: driverHandle,
                code: result.kind.name,
              );
              return result;
            },
          ),
        );
        tickets[unit] = ticket;
        if (ticket.dbUuid != db) {
          dbLost = StopOrLostScope.dbIdentity(observedDb: ticket.dbUuid);
          stopped = true;
          break;
        }
      }
      if (!stopped) {
        group.seal();
        for (final unit in ordered) {
          final result = await group.runNext(); // includes actual native End
          if (result == null) continue;
          if (!ranBodies.contains(unit)) continue;
          final identity = identities[unit]!;
          final kind = switch (result.kind) {
            UnitResultKind.progress => 'Progress',
            UnitResultKind.yieldProgress => 'Yield',
            UnitResultKind.noProgress => 'NoProgress',
            UnitResultKind.waitExternal => 'WaitExternal',
            UnitResultKind.blocked => 'Blocked',
          };
          // Parent/native outcome receipt is control metadata, never an ordinary
          // SQL write using the now-closed ticket/context.
          final handle = nativeHandles[unit];
          if (handle != null) {
            try {
              await client.recordUnitOutcome(
                handle: handle,
                workIdentity: identity,
                outcomeId: result.outcomeId ?? newId(),
                outcome: kind,
                nowMs: wallMs(),
              );
            } on ControlError catch (e) {
              trace.add('outcome_error:${unit.name}:${e.code}');
            }
          }
          if (stopped) break;
        }
      }
    } on AuthUnavailable catch (e) {
      preparationFailure = e;
    } on core.AuthStorageWait {
      preparationFailure = const AuthUnavailable('storage');
    } finally {
      try {
        await group.close();
      } on AuthUnavailable catch (e) {
        preparationFailure ??= e;
      } on core.AuthStorageWait {
        preparationFailure ??= const AuthUnavailable('storage');
      }
    }
    if (preparationFailure != null) {
      if (preparationFailure.reason == 'db_replaced' && localDbUuid != null) {
        final observed = await localDbUuid!();
        if (observed != db) return _dbMismatch(driverHandle, observed, trace);
      }
      return SliceResult(SliceStatus.waiting, preparationFailure.reason, trace);
    }
    final lost = dbLost;
    if (lost != null) {
      // 진행 중이던 tx는 이미 끝났다(withUnit이 settled 뒤 반환). 이제 Running handle로 통지한다.
      return _dbMismatch(driverHandle, lost.observedDb, trace);
    }
    return _PreparedSlice(Map.unmodifiable(tickets), active, trace);
  }

  /// 입장한 driver의 실제 DB가 bound와 다르다: 후속 업무 접근을 멈추고 이 Running handle로
  /// DbResetObserved를 통지한다 (native가 revoke로 취급, bound UUID는 바꾸지 않는다).
  Future<SliceResult> _dbMismatch(
    String driverHandle,
    String? observed,
    List<String> trace, {
    String reason = 'DbMismatch',
  }) async {
    trace.add(observed == null ? 'db_lost' : 'db_mismatch');
    try {
      await client.dbResetObserved(driverHandle, observed);
    } on ControlError catch (_) {
      // 통지 실패는 숨기지 않는다: 호출자는 이 slice가 reset 통지를 못 했음을 trace로 안다.
      trace.add('db_reset_notify_failed');
    }
    return SliceResult(SliceStatus.waiting, reason, trace);
  }

  /// 입구에서 driver를 계획 없이 끝낸다. 자기 업무 phase가 모두 닫혔다는 proof가 있을 때만 보낸다.
  Future<void> _endWithoutPlan(String driverHandle, String outcome) async {
    final op = executor.broker.active(driverHandle);
    final proof = op == null ? null : executor.broker.quiescentDriverProof(op);
    if (proof == null) return; // proof 없이는 종료를 선언하지 않는다(finally가 다시 시도)
    try {
      await client.finishDriverWithoutPlan(driverHandle, outcome, proof: proof);
    } on ControlError catch (_) {}
  }

  /// native가 고정한 retry 하한. **조회 실패는 하한 없음이 아니다**(Unknown): 예외를 그대로 던져
  /// 호출자가 해당 유닛을 이번 slice에서 실행하지 않거나 계획을 확정하지 않게 한다.
  Future<int?> _lowerBound(String db, String unit, String identity) async {
    final r = await client.unitRetry(
      dbUuid: db,
      unit: unit,
      workIdentity: identity,
    );
    return r.data['retryAtMs'] as int?;
  }

  Future<SliceResult> _finishWithPlan(
    String driverHandle,
    String db,
    List<String> trace,
    Map<SliceUnit, AuthTicket> tickets,
    List<SliceUnit> active,
  ) async {
    ControlReply plan;
    try {
      plan = await client.acquirePlanner(driverHandle);
    } on ControlError catch (e) {
      return SliceResult(SliceStatus.waiting, 'planner:${e.code}', trace);
    }
    // native r1: acquirePlanner는 Granted(grant:false, plannerHandle, sampleRevision). grant:false는 실패가 아니다.
    if (plan.code != 'Granted' && plan.code != 'Ready') {
      return SliceResult(SliceStatus.waiting, 'planner:${plan.code}', trace);
    }
    var plannerReleasedByTerminal = false;
    try {
      for (var attempt = 1; attempt <= maxPlanTries; attempt++) {
        final sample = plan.data['sampleRevision'] as int;
        final now0 = wallMs();
        // 최종 계획도 실행과 같은 gate·고정 ticket으로 평가한다 (R2-P2-C): gate가 없는 새 context 금지.
        final dop = executor.broker.active(driverHandle)!;
        final dues = await executor.broker.runWork(dop, () async {
          final dues = <OwnerDue>[];
          for (final u in active) {
            final ctx = SliceContext(
              dbUuid: db,
              sampleNowMs: now0,
              scope: scope,
              auth: tickets[u],
              networkAllowed: networkAllowed,
            );
            try {
              var d = await u.due(ctx);
              // owner 하한(unit_retry)을 입구와 같은 값으로 합성한다.
              final bound = await _lowerBound(db, u.name, u.workIdentity(ctx));
              if (d.kind == 'runnable' && bound != null && d.atMs! < bound) {
                d = OwnerDue.runnableAt(bound);
              }
              dues.add(d);
            } catch (_) {
              // 조회 실패는 empty가 아니다: 이 유닛 값 없이 확정하지 않고 재평가를 남긴다.
              return null;
            }
          }
          return dues;
        });
        if (dues == null) {
          await _endWithoutPlan(driverHandle, 'failed');
          return SliceResult(SliceStatus.waiting, 'due_unknown', trace);
        }
        final goal = aggregateOwnerDue(
          dues,
          now0,
          constraintsDigest: constraintsDigest,
        );
        // 종료 RPC 전에 driver 업무 phase(유닛·child)가 모두 닫혔다는 proof를 받는다. 없으면 보내지 않는다.
        final proof = executor.broker.quiescentDriverProof(dop);
        if (proof == null) {
          return SliceResult(SliceStatus.waiting, 'child_pending', trace);
        }
        final fin = await client.finishDriverWithPlan(
          handle: driverHandle,
          dbUuid: db,
          semantic: goal.semantic,
          absDueMs: goal.absDueMs,
          sampleNowMs: now0,
          sampleRevision: sample,
          proof: proof,
        );
        // driver 종료 확인: Published, 또는 r3 ScheduleWait(ended:true, capacityWait:true). 그 밖의
        // ScheduleWait·Busy·RetryPlan은 종료 확인이 아니다.
        if (confirmPlanFinish(fin.toRes())) {
          executor.broker.markPlanTerminal(driverHandle);
          // A terminal plan releases planner in the same native transaction.
          // A post-ACK release would address a resource already eligible for GC.
          plannerReleasedByTerminal = true;
          return SliceResult(SliceStatus.ran, 'Ended', trace, plan: goal);
        }
        if (fin.code == 'RetryPlan') {
          plan = await client.acquirePlanner(driverHandle);
          continue;
        }
        return SliceResult(SliceStatus.waiting, 'finish:${fin.code}', trace);
      }
      // 3회 소진: 실제 업무 오류로 세지 않고 고정 재평가 경로로 넘긴다.
      await _endWithoutPlan(driverHandle, 'yield');
      return SliceResult(SliceStatus.ran, 'plan_exhausted', trace);
    } finally {
      if (!plannerReleasedByTerminal) {
        try {
          await client.releasePlanner(driverHandle);
        } catch (_) {}
      }
    }
  }
}
