// AuthCommitFence 공통 서비스(sol-m3a) 반입 게이트 ②: M1f가 공급하는 실제 어댑터.
//
// - [M1fAuthProtection]: stop/drain + begin/enterProtected + 실제 종료 뒤 closeProtected + releaseStop.
// - [M1fAuthBusinessUnits]: 실제 M1f driver/unit을 잡고 [AuthExecutionContext.run] 안에서 body를 돈다.
// - [M1fAuthWritePort]: beginWrite/enterWrite/actualTxnEnd를 native에 연결한다(auth 세대는 native에 복제하지 않는다).
// - [registerM1fAuthProduct]: `AuthCommitFenceBindings.productBootstrap`을 앱/Worker entry에서 등록한다.
//
// 모든 호출은 소유·관찰 규칙(ownership.dart)을 지킨다: 관찰 응답은 어떤 종료 권한도 만들지 않고, Close는
// 자기 actual 종료 뒤 자기 permit에만 보낸다. 설치는 업무 권한을 발급하지 않는다(권한 정본은 AuthCommitFence).
library;

import '../../diagnostics/runtime_diagnostics.dart';
import 'dart:async';

import 'package:flutter/services.dart' show MissingPluginException;

import '../../auth/auth_commit_fence.dart';
import '../../auth/authorized_sql.dart' as sql;
import '../../auth/product_auth_fence.dart';
import '../../consent_catchup.dart';
import 'campaign_activation.dart';
import 'product_slice_units.dart' show SliceProductIo;
import '../../community_store.dart';
import '../control/control_channel.dart';
import '../control/control_executor.dart';
import '../control/control_types.dart' show Res;
import '../control/ownership.dart';
import 'slice_runner.dart';
import 'slice_wiring.dart';

class M1fAuthWritePort implements AuthNativeWritePort {
  M1fAuthWritePort({
    required this.client,
    required this.broker,
    required this.identity,
    required this.parent,
  });
  final CampaignControlClient client;
  final OwnershipBroker broker;
  @override
  final AuthExecutionIdentity identity;
  final OperationRecord parent;

  @override
  Future<AuthPermitReservation> beginWrite(String requestId) async {
    final r = await client.beginWrite(identity.handle, requestId);
    final permit = (r.data['permit'] ?? r.data['permitId']) as String?;
    if (r.status != 'Granted' || r.data['grant'] == true || permit == null) {
      return AuthPermitReservation(
        permitId: permit ?? '',
        execution: identity,
        granted: false,
        replayed: r.data['replayed'] == true,
      );
    }
    final op = broker.adoptReservation(
      permit,
      identity.dbUuid,
      OpKind.write,
      parent: parent,
    );
    // 같은 permit의 활성 owner가 있으면 관찰 응답이다: 예약 소유가 아니다.
    return AuthPermitReservation(
      permitId: permit,
      execution: identity,
      granted: op != null,
      replayed: r.data['replayed'] == true,
    );
  }

  @override
  Future<AuthPermitEntry> enterWrite(String permitId, String requestId) async {
    final op = broker.active(permitId);
    if (op == null ||
        op.kind != OpKind.write ||
        !identical(op.parent, parent)) {
      // 이 연산이 만든 permit이 아니다: 입장 시도 자체를 하지 않는다(관찰자).
      return AuthPermitEntry(
        permitId: permitId,
        execution: identity,
        grant: AuthNativeGrant.observed,
      );
    }
    if (op.enterRequestId != null || op.startLatch != StartLatch.neverStarted) {
      return AuthPermitEntry(
        permitId: permitId,
        execution: identity,
        grant: AuthNativeGrant.observed,
        replayed: true,
      );
    }
    op.enterRequestId = requestId;
    op.phase = OpPhase.awaitEnter;
    Res? r;
    for (var i = 0; i < 3; i++) {
      try {
        r = await client.enterWrite(permitId, requestId);
        break;
      } catch (_) {
        op.uncertainEnter = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (r == null) {
      // 입장 결과 불명: 자기 미사용 예약이면 봉인 뒤 abandon만 시도한다(InUse일 수 있어 actualTxnEnd 금지).
      final proof = broker.sealUnusedReservation(op);
      if (proof != null) {
        final err = await retryConfirmed(
          () => client.abandonWrite(permitId, client.newRequestId()),
          confirmClosed,
          attempts: 2,
        );
        if (err == null) {
          broker.markClosed(op);
        } else {
          broker.markCleanupPending(op, err);
        }
      } else {
        broker.releaseObserver(op);
      }
      return AuthPermitEntry(
        permitId: permitId,
        execution: identity,
        grant: AuthNativeGrant.denied,
      );
    }
    switch (broker.classifyEnter(op, r)) {
      case EnterKind.fresh:
        if (!broker.tryStart(op)) {
          broker.releaseObserver(op);
          return AuthPermitEntry(
            permitId: permitId,
            execution: identity,
            grant: AuthNativeGrant.observed,
          );
        }
        return AuthPermitEntry(
          permitId: permitId,
          execution: identity,
          grant: AuthNativeGrant.firstExecution,
        );
      case EnterKind.ownedLostGrantNoBody:
        // 자기 최초 grant의 재생: body를 실행하지 않고, 봉인된 자기 permit만 닫는다.
        final err = await retryConfirmed(
          () => client.actualTxnEnd(permitId, client.newRequestId()),
          confirmClosed,
        );
        if (err == null) {
          broker.markClosed(op);
        } else {
          broker.markCleanupPending(op, err);
        }
        return AuthPermitEntry(
          permitId: permitId,
          execution: identity,
          grant: AuthNativeGrant.observed,
          replayed: true,
        );
      case EnterKind.joinOriginal:
      case EnterKind.observed:
      case EnterKind.unknown:
        broker.releaseObserver(op);
        return AuthPermitEntry(
          permitId: permitId,
          execution: identity,
          grant: r.status == 'Closed' || r.status == 'Stopped'
              ? AuthNativeGrant.denied
              : AuthNativeGrant.observed,
          replayed: r.data['replayed'] == true,
        );
    }
  }

  @override
  Future<void> actualTxnEnd(String permitId, String requestId) async {
    final op = broker.active(permitId);
    // 이 연산이 최초 grant로 시작한 permit만 닫는다. 관찰자/불명 permit은 닫지 않는다.
    if (op == null ||
        op.kind != OpKind.write ||
        op.startLatch != StartLatch.started) {
      throw const AuthFenceWait('permit_not_owned');
    }
    broker.quiescent(op); // AuthCommitFence가 actual Future settled 뒤에만 호출한다.
    Future<Res> close() => client.actualTxnEnd(permitId, requestId);
    final err = await retryConfirmed(close, confirmClosed);
    if (err != null) {
      op.cleanup = () async =>
          await retryConfirmed(close, confirmClosed) == null;
      broker.markCleanupPending(op, err);
      throw const AuthFenceWait('permit_close_unconfirmed');
    }
    broker.markClosed(op);
  }
}

class M1fAuthBusinessUnits implements AuthBusinessUnitProvider {
  M1fAuthBusinessUnits({
    required this.client,
    required this.newId,
    OwnershipBroker? broker,
  }) : broker = broker ?? OwnershipBroker.engine;
  final CampaignControlClient client;
  final String Function() newId;
  final OwnershipBroker broker;

  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => withNamedUnit('U-C.local', dbUuid, body);

  Future<T> withNamedUnit<T>(
    String unit,
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => RuntimeDiagnostics.scope(
    () => _withNamedUnit<T>(unit, dbUuid, body),
    caller: 'auth_business',
  );

  Future<T> _withNamedUnit<T>(
    String unit,
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    final executor = ControlExecutor(
      control: client,
      newRequestId: newId,
      broker: broker,
    );
    final st = await client.status();
    if (st.data['boundDbUuid'] != dbUuid) {
      throw const AuthFenceWait('db_replaced');
    }
    final entry = await client.enterOrCoalesceDriver(dbUuid);
    if (entry.code != 'Reserved') {
      // 다른 driver가 실행 중이거나 stop 중이다: 그 driver 아래로 끼어들지 않는다(typed Wait).
      throw AuthFenceWait('native_${entry.code}');
    }
    final driver = entry.data['handle'] as String;
    final driverOp = broker.adoptReservation(driver, dbUuid, OpKind.driver);
    if (driverOp == null) throw const AuthFenceWait('native_Observer');
    final out = await executor.withReservedUnit<T>(
      handle: driver,
      dbUuid: dbUuid,
      scope: null,
      isDriver: true,
      reserved: driverOp,
      body: (dfence, _) async {
        final child = await executor.withUnit<T>(
          unit: unit,
          dbUuid: dbUuid,
          scope: null,
          parent: dfence.handle,
          body: (fence, children) async {
            final unitOp = broker.active(fence.handle)!;
            final port = M1fAuthWritePort(
              client: client,
              broker: broker,
              identity: AuthExecutionIdentity(
                ledgerEpoch: client.ledgerEpoch ?? '',
                processEpoch: client.processEpoch ?? '',
                engineId: (st.data['engineId'] as String?) ?? '',
                handle: fence.handle,
                dbUuid: dbUuid,
              ),
              parent: unitOp,
            );
            return AuthExecutionContext.run(port, body);
          },
        );
        if (!child.didRun) throw AuthFenceWait('native_${child.grant}');
        return child.value as T;
      },
    );
    if (!out.didRun) throw AuthFenceWait('native_${out.grant}');
    return out.value as T;
  }
}

class M1fAuthProtection implements AuthTransitionProtectionPort {
  M1fAuthProtection({
    required this.client,
    this.ttlMs = 60000,
    this.drainTimeout = const Duration(seconds: 5),
    this.pollEvery = const Duration(milliseconds: 20),
    OwnershipBroker? broker,
  }) : broker = broker ?? OwnershipBroker.engine;
  final CampaignControlClient client;
  final int ttlMs;
  final Duration drainTimeout, pollEvery;
  final OwnershipBroker broker;

  String _kind(AuthProtectionKind k) => switch (k) {
    AuthProtectionKind.communityPrepare => 'community_prepare',
    AuthProtectionKind.personalDestructive => 'personal_destructive',
    AuthProtectionKind.dbReset => 'db_reset',
  };

  Future<void> _releaseOwn(String barrier, String owner, int gen) async {
    try {
      await client.releaseStop(
        barrierId: barrier,
        ownerId: owner,
        generation: gen,
      );
    } catch (_) {}
  }

  @override
  Future<AuthProtectedGrant> enterProtection(
    String dbUuid,
    AuthProtectionKind kind,
    String requestId,
  ) async {
    await client.status();
    final st = await client.status();
    if (st.data['boundDbUuid'] != dbUuid) {
      throw const AuthFenceWait('db_replaced');
    }
    final engineId = (st.data['engineId'] as String?) ?? '';
    // 한 논리 account operation에 결합한 고유 controller ownerId.
    final owner = 'auth-$requestId';
    final stop = await client.acquireStop(ownerId: owner, ttlMs: ttlMs);
    if (stop.code != 'Held') throw AuthFenceWait('protection_${stop.code}');
    final barrier = stop.data['barrierId'] as String;
    final gen = stop.data['generation'] as int;
    var released = false;
    Future<void> releaseNow() async {
      if (released) return;
      released = true;
      await _releaseOwn(barrier, owner, gen);
    }

    try {
      final deadline = DateTime.now().add(drainTimeout);
      String code = 'Timeout';
      while (true) {
        final d = await client.drain(
          barrierId: barrier,
          ownerId: owner,
          generation: gen,
        );
        code = d.code;
        if (code == 'Drained' || code == 'DrainedFenced' || code == 'NotHeld') {
          break;
        }
        if (!DateTime.now().isBefore(deadline)) break;
        await Future<void>.delayed(pollEvery);
      }
      final ok = kind == AuthProtectionKind.communityPrepare
          ? (code == 'Drained' || code == 'DrainedFenced')
          : code == 'Drained';
      if (!ok) throw AuthFenceWait('drain_$code');
      final p = await client.beginProtected(
        barrierId: barrier,
        ownerId: owner,
        generation: gen,
        dbUuid: dbUuid,
        kind: _kind(kind),
      );
      if (p.code != 'Granted') throw AuthFenceWait('protection_${p.code}');
      final permit = p.data['permitId'] as String;
      final op = broker.adoptReservation(permit, dbUuid, OpKind.protected);
      if (op == null) throw const AuthFenceWait('protection_Observer');
      final enterReq = client.newRequestId();
      op.enterRequestId = enterReq;
      op.phase = OpPhase.awaitEnter;
      ControlReply? e;
      for (var i = 0; i < 3; i++) {
        try {
          e = await client.enterProtected(permit, requestId: enterReq);
          break;
        } catch (_) {
          op.uncertainEnter = true;
          await Future<void>.delayed(pollEvery);
        }
      }
      if (e == null) {
        // 공개 abandonProtected가 없고 InUse일 수 있다: 닫지 않고 의무를 보존한다(native 만료 대기).
        broker.markCleanupPending(op, 'enter_unknown');
        throw const AuthFenceWait('protection_enter_unknown');
      }
      switch (broker.classifyEnter(op, e.toRes())) {
        case EnterKind.fresh:
          if (!broker.tryStart(op)) {
            broker.releaseObserver(op);
            throw const AuthFenceWait('protection_Observer');
          }
          return AuthProtectedGrant(
            permitId: permit,
            dbUuid: dbUuid,
            ledgerEpoch: client.ledgerEpoch ?? '',
            processEpoch: client.processEpoch ?? '',
            engineId: engineId,
            barrierId: barrier,
            ownerId: owner,
            barrierGeneration: gen,
            kind: kind,
            drain: code == 'Drained'
                ? AuthDrainEvidence.drained
                : AuthDrainEvidence.drainedFenced,
            grant: AuthNativeGrant.firstExecution,
          );
        case EnterKind.ownedLostGrantNoBody:
          final err = await retryConfirmed(
            () async => (await client.closeProtected(permit)).toRes(),
            confirmClosed,
          );
          if (err == null) {
            broker.markClosed(op);
          } else {
            broker.markCleanupPending(op, err);
          }
          throw const AuthFenceWait('protection_enter_lost');
        case EnterKind.joinOriginal:
        case EnterKind.observed:
        case EnterKind.unknown:
          broker.releaseObserver(op); // 관찰: 다른 실행의 보호 permit을 닫지 않는다
          throw AuthFenceWait('protection_${e.code}');
      }
    } catch (_) {
      // 입장 전 실패: 우리가 acquire한 barrier만 반납한다(native는 열린 보호 permit이 있으면 거절한다).
      await releaseNow();
      rethrow;
    }
  }

  @override
  Future<void> actualProtectedEnd(
    AuthProtectedGrant grant,
    String requestId,
  ) async {
    final op = broker.active(grant.permitId);
    if (op == null ||
        op.kind != OpKind.protected ||
        op.startLatch != StartLatch.started) {
      throw const AuthFenceWait('protected_not_owned');
    }
    broker.quiescent(op); // 호출자가 실제 보호 동작 Future가 settled된 뒤에만 부른다.
    Future<Res> close() async =>
        (await client.closeProtected(grant.permitId)).toRes();
    final err = await retryConfirmed(close, confirmClosed);
    if (err != null) {
      op.cleanup = () async =>
          await retryConfirmed(close, confirmClosed) == null;
      broker.markCleanupPending(op, err);
      throw const AuthFenceWait('protected_close_unconfirmed');
    }
    broker.markClosed(op);
  }

  @override
  Future<void> releaseBarrier(
    AuthProtectedGrant grant,
    String requestId,
  ) async {
    // 자기 permit이 아직 열려 있으면 반납하지 않는다(native도 거절한다).
    if (broker.active(grant.permitId) != null) {
      throw const AuthFenceWait('protected_open');
    }
    final r = await client.releaseStop(
      barrierId: grant.barrierId,
      ownerId: grant.ownerId,
      generation: grant.barrierGeneration,
    );
    if (r.code != 'Released') throw AuthFenceWait('release_${r.code}');
  }
}

/// 앱/Worker entry에서 항상 등록한다. campaign scheduling의 feature flag와 인증 보호 설치는 별개다.
/// 등록 자체는 DB를 열거나 권한을 발급하지 않는다.
///
/// 등록되는 [AuthProductResources]는 **같은** canonical `meta.db_incarnation`을 bootstrap/검증한 뒤에만
/// 만들어진다. Recovering이면 startup bootstrap(handshake)에서만 UUID를 만들고, 이미 bound면 로컬 UUID가
/// native bound와 같을 때만 통과한다. 어긋나면 typed Wait이며 새 UUID를 만들지 않는다.
void registerM1fAuthProduct({
  required Future<CommunityStore?> Function() openStore,
}) {
  AuthCommitFenceBindings.productBootstrap = () async {
    try {
      await OwnershipBroker.engine.retryPendingCleanups();
      // An unconfirmed native bootstrap end keeps its original obligation: no new bootstrap I/O, no business
      // admission, until a retry (same request, original identity) confirms it. UI shows 'preparing'.
      if (OwnershipBroker.engine.bootstrapCleanupPending) {
        throw const AuthFenceWait('bootstrap_cleanup_pending');
      }
      CommunityStore? store;
      Future<CommunityStore> open() async => store ??=
          await openStore() ?? (throw const AuthFenceWait('store_unavailable'));
      final client = CampaignControlClient(
        CampaignSliceWiring.invoker ?? methodChannelInvoker(),
        newRequestId: newUuidV4,
      );
      var st = await client.status();
      // A NEW native process is always Recovering until its startup bootstrap verifies the DB, even when it
      // keeps the previous bound DB (CampaignLedger init). Skipping the bootstrap there made the business
      // driver entry fail with StorageWait on every restart (U2 S20). So bootstrap whenever the native
      // status is Recovering; a Ready status / replay never opens the DB (runBootstrap's bootstrap_no_grant).
      final alreadyBound = st.data['boundDbUuid'] as String?;
      if (alreadyBound == null || st.code == 'Recovering') {
        final r = await CampaignSliceRunner(
          client: client,
          units: const [],
          dbUuid: () async => throw StateError('unused'),
          bootstrapDb: () async {
            if (alreadyBound == null) {
              // canonical UUID를 만들 수 있는 유일한 지점.
              return CampaignSliceWiring.ensureDbIncarnation(await open());
            }
            // Re-bootstrap of an already bound DB only CONFIRMS it: the local incarnation must be the very
            // UUID native keeps. A missing/different one is a typed Wait; nothing is created or re-bound.
            final local = await CampaignSliceWiring.readDbIncarnation(
              await open(),
            );
            if (local == null || local != alreadyBound) {
              throw const AuthFenceWait('db_unverified');
            }
            return local;
          },
          wallMs: () => DateTime.now().millisecondsSinceEpoch,
          newId: newUuidV4,
        ).runBootstrap(endCapabilityOnFailure: true);
        if (r.reason != 'BootstrapReady') {
          // cleanup_pending: the end of OUR failed bootstrap is not confirmed yet (typed, retried at the next entrance)
          throw AuthFenceWait('bootstrap_${r.reason}');
        }
        st = await client.status();
      }
      final bound = st.data['boundDbUuid'] as String?;
      if (bound == null) throw const AuthFenceWait('db_unverified');
      // Even opening/reading an already bound store is business I/O: acquire a real
      // driver + child Running admission before touching it, and join before End.
      final business = M1fAuthBusinessUnits(client: client, newId: newUuidV4);
      await RuntimeDiagnostics.scope(
        () => business.withUnit<void>(bound, (_) async {
          final local = await CampaignSliceWiring.readDbIncarnation(
            await open(),
          );
          if (local == null || local != bound) {
            throw const AuthFenceWait('db_unverified');
          }
        }),
        trigger: 'install',
      );
      return AuthProductResources(
        store: store!,
        dbUuid: bound,
        protection: M1fAuthProtection(client: client),
        businessUnits: business,
      );
    } on UnitCleanupPending catch (e) {
      throw _AuthInstallationWait('native_cleanup_pending', e);
    } on ControlError catch (e) {
      throw _AuthInstallationWait('native_${e.code}', e);
    } on MissingPluginException catch (e) {
      throw _AuthInstallationWait('native_Unavailable', e);
    }
  };
}

/// Installation availability only. The original owned cleanup remains in the
/// broker; UI startup completion is not native/business completion.
class _AuthInstallationWait extends AuthFenceWait {
  const _AuthInstallationWait(super.code, this.cause);
  final Object cause;
}

/// Lazy ordinary consumer registration, alongside credential bootstrap at each
/// app/Worker entry. No DB open/capture/native permission occurs during setup.
void registerAuthProductConsumers({
  sql.AuthSessionReader? sessionReader,
  CampaignStatusSource? campaignStatusSource,
  SliceProductIo? campaignIo,
}) {
  final reader = sessionReader ?? ProductAuthSessionReader();
  final activation = CampaignActivationPolicy(
    reader: reader,
    source: campaignStatusSource,
  );
  CampaignSliceWiring.activationPolicy = activation;
  CampaignSliceWiring.productIo = campaignIo;
  ConsentCatchup.protocolResolver = activation.protocol;
  ConsentCatchup.directiveProvider = activation.directive;
  ConsentCatchup.authFenceFactory = (store, uuid) =>
      activation.bind(store, ProductAuthFence(store, uuid));
  ConsentCatchup.authSessionReader = reader;
  ConsentCatchup.standaloneAuthEntry = <T>(store, body) async {
    if (AuthExecutionContext.current != null) {
      throw const sql.AuthUnavailable('nested_auth_unit');
    }
    try {
      await AuthProductLifecycle.ensureInstalled();
    } on _AuthInstallationWait catch (e) {
      // Ordinary standalone work retains the structured owned Pending outcome.
      if (e.cause is UnitCleanupPending) throw e.cause;
      rethrow;
    }
    final producer = AuthCommitFenceBindings.sessionTransitions;
    final units = AuthCommitFenceBindings.businessUnits;
    if (producer is! ControllerSessionTransitions ||
        units is! M1fAuthBusinessUnits) {
      throw const sql.AuthUnavailable('auth_fence_unavailable');
    }
    final bound = producer.controller.fence;
    if (!identical(bound.store.db, store.db)) {
      throw const sql.AuthUnavailable('db_replaced');
    }
    return RuntimeDiagnostics.scope(
      () => units.withNamedUnit<T>('U-M2', bound.dbUuid, body),
      trigger: 'auth_entry',
    );
  };
}
