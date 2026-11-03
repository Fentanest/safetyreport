// Astra 소유·관찰 규칙(reports/m1f-ownership-rule-astra.md) §11 고정 수열·열거 시험.
import 'dart:async';

import 'package:flutter/services.dart' show MethodCall, MethodChannel, PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/background_login_check.dart' show sendWorkerFinish;

import 'control_harness.dart';
import 'fake_native.dart';

Res reply(String code, {Object? grant = false, Object? replayed = false}) =>
    Res(code, {'grant': grant, 'replayed': replayed});

/// 규칙 §3.2를 구현과 독립으로 옮긴 기대값.
EnterKind expected(OperationRecord op, OpKind kind, String code, Object? grant, Object? replayed) {
  // 규칙 N5a: 자기 원 request 기록(enterRequestId)이 없으면 replay는 Observer.
  if (grant is! bool || replayed is! bool) return EnterKind.unknown;
  if (grant && replayed) return EnterKind.unknown;
  if (!OwnershipBroker.knownCodes.contains(code)) return EnterKind.unknown;
  final first = (kind == OpKind.unit || kind == OpKind.driver) ? 'Running' : 'InUse';
  if (code != first) return grant ? EnterKind.unknown : EnterKind.observed;
  if (grant && !replayed) {
    return op.isOwner && op.phase == OpPhase.awaitEnter && op.startLatch == StartLatch.neverStarted
        ? EnterKind.fresh
        : EnterKind.unknown;
  }
  if (!grant && replayed) {
    if (op.enterRequestId == null) return EnterKind.observed; // N5a
    if (op.startLatch == StartLatch.started) return EnterKind.joinOriginal;
    if (!op.uncertainEnter) return EnterKind.unknown;
    return op.startLatch == StartLatch.neverStarted
        ? EnterKind.ownedLostGrantNoBody
        : EnterKind.joinOriginal;
  }
  return EnterKind.unknown;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('열거: method × code × grant × replay × 소유 상태 (§11 마지막 문단)', () {
    test('모든 조합이 독립 기대값과 같고, fresh/ownedLost는 정확히 정해진 칸에서만 나온다', () {
      var n = 0;
      var fresh = 0, lost = 0;
      final codes = [...OwnershipBroker.knownCodes, 'Bogus'];
      for (final kind in [OpKind.unit, OpKind.driver, OpKind.write, OpKind.protected]) {
        for (final code in codes) {
          for (final grant in <Object?>[true, false, 'yes']) {
            for (final replayed in <Object?>[true, false, null]) {
              for (final latch in StartLatch.values) {
                for (final uncertain in [true, false]) {
                  for (final hasReq in [true, false]) {
                  for (final owner in [true, false]) {
                    final broker = OwnershipBroker();
                    final op = owner
                        ? broker.adoptReservation('res-$n', 'dbA', kind)!
                        : broker.adoptClaim('res-$n', 'dbA', kind)!;
                    op.phase = OpPhase.awaitEnter;
                    op.startLatch = latch;
                    op.uncertainEnter = uncertain;
                    op.enterRequestId = hasReq ? 'req-$n' : null;
                    final r = Res(code, {'grant': grant, 'replayed': ?replayed});
                    final want = expected(op, kind, code, grant, replayed ?? false);
                    final got = broker.classifyEnter(op, r);
                    expect(got, want,
                        reason: '$kind $code grant=$grant replay=$replayed latch=$latch '
                            'uncertain=$uncertain owner=$owner hasReq=$hasReq');
                    if (got == EnterKind.fresh) fresh++;
                    if (got == EnterKind.ownedLostGrantNoBody) {
                      lost++;
                      expect(op.startLatch, StartLatch.suppressed, reason: 'N4는 봉인한다');
                    }
                    n++;
                  }
                  }
                }
              }
            }
          }
        }
      }
      expect(n, greaterThan(5000));
      expect(fresh, greaterThan(0), reason: '모두 거절해서 안전한 구현을 배제: 정상 최초 grant는 도달한다');
      expect(lost, greaterThan(0));
    });

    test('O33 grant=true+replayed=true, 잘못된 method/code, grant 타입 오류는 실행·정리 0', () {
      final broker = OwnershipBroker();
      final op = broker.adoptReservation('h', 'dbA', OpKind.unit)!..phase = OpPhase.awaitEnter;
      expect(broker.classifyEnter(op, reply('Running', grant: true, replayed: true)),
          EnterKind.unknown);
      expect(broker.classifyEnter(op, reply('InUse', grant: true)), EnterKind.unknown,
          reason: 'unit의 최초 code는 Running');
      expect(broker.classifyEnter(op, reply('Running', grant: 'true')), EnterKind.unknown);
      expect(op.startLatch, StartLatch.neverStarted);
    });

    test('O12 start와 suppress는 상호 배타 CAS', () {
      final broker = OwnershipBroker();
      final a = broker.adoptReservation('a', 'dbA', OpKind.unit)!;
      expect(broker.tryStart(a), isTrue);
      expect(broker.trySuppress(a), isFalse);
      final b = broker.adoptReservation('b', 'dbA', OpKind.unit)!;
      expect(broker.trySuppress(b), isTrue);
      expect(broker.tryStart(b), isFalse, reason: '봉인 뒤 늦은 최초 grant도 body를 시작하지 못한다');
      expect(broker.neverStartedProof(b), isNotNull);
      expect(broker.neverStartedProof(a), isNull);
    });

    test('raw claimed handle은 예약 capability가 아니다 (sealUnusedReservation 불가)', () {
      final broker = OwnershipBroker();
      final claim = broker.adoptClaim('h', 'dbA', OpKind.driver)!;
      expect(broker.sealUnusedReservation(claim), isNull);
      expect(claim.reservation, isNull);
      expect(broker.adoptClaim('h', 'dbA', OpKind.driver), isNull, reason: '활성 owner가 있으면 관찰자');
    });
  });

  group('실행기 고정 수열 (FakeNative + 실제 참조 원장)', () {
    late CH h;
    late FakeNative native;
    setUp(() async {
      OwnershipBroker.resetEngineForTest();
      h = await CH.create();
      native = FakeNative(h);
    });
    tearDown(() async => h.dispose());

    CampaignControlClient client([Future<Map<Object?, Object?>?> Function(String, Map<String, Object?>)? inv]) =>
        CampaignControlClient(inv ?? native.invoke, newRequestId: h.req);

    test('O01 정상: body 1회, child join 뒤에만 End', () async {
      final c = client();
      await c.status();
      final ex = ControlExecutor(control: c, newRequestId: h.req);
      final parent = await startDriver(c, h.req);
      OwnershipBroker.engine.debugAdoptRunning(parent, 'dbA', kind: OpKind.driver);
      var bodyRuns = 0;
      final childGate = Completer<void>();
      final bodyEntered = Completer<void>();
      final fut = ex.withUnit<int>(
        unit: 'U-M2', dbUuid: 'dbA', scope: null, parent: parent,
        body: (f, children) async {
          bodyRuns++;
          bodyEntered.complete();
          children.add(childGate.future);
          return 1;
        },
      );
      try {
        await bodyEntered.future.timeout(const Duration(seconds: 30),
          onTimeout: () => throw StateError('O01 body entry was not observed'));
        expect(await h.count('participant', where: "state='running' AND handle!='$parent'"), 1,
            reason: 'child가 끝나기 전에는 End하지 않는다 (O20)');
      } finally {
        childGate.complete();
        await fut; // actual owner cleanup is joined even on entry timeout
      }
      expect((await fut).value, 1);
      expect(bodyRuns, 1);
      expect(await h.count('participant', where: "state!='ended' AND handle!='$parent'"), 0);
    });

    test('O06 AlreadyEntered를 **처리한 뒤** 응답 유실 → 같은 요청 replayed: ReplayedObservation, End 0', () async {
      // 첫 호출자(다른 broker = 다른 engine)가 claimed driver를 실제 실행 중이다.
      final b0 = OwnershipBroker();
      final c0 = CampaignControlClient(native.invoke, newRequestId: h.req, broker: b0);
      await c0.status();
      final handle = (await c0.enterOrCoalesceDriver('dbA')).data['handle'] as String;
      final ex0 = ControlExecutor(control: c0, newRequestId: h.req, broker: b0);
      final gate = Completer<void>();
      final started = Completer<void>();
      final first = ex0.withReservedUnit<int>(
        handle: handle, dbUuid: 'dbA', scope: null, isDriver: true,
        body: (f, ch) async {
          started.complete();
          await gate.future;
          return 1;
        },
      );
      await started.future;
      // 두 번째 호출: 새 enter 요청이 native에서 AlreadyEntered로 처리되고 그 응답만 유실된다.
      var lose = true;
      final c2 = client((m, a) async {
        final r = await native.invoke(m, a);
        if (m == 'enterUnit' && lose) {
          lose = false;
          throw PlatformException(code: 'Unavailable', message: 'reply lost');
        }
        return r;
      });
      await c2.status();
      final ex2 = ControlExecutor(control: c2, newRequestId: h.req, broker: OwnershipBroker());
      var body2 = 0;
      final out = await ex2.withReservedUnit<int>(
        handle: handle, dbUuid: 'dbA', scope: null, isDriver: true,
        body: (f, ch) async => ++body2,
      );
      expect(out.didRun, isFalse);
      expect(out.grant, isNot('EnterLost'), reason: 'AlreadyEntered replay는 N4로 가지 않는다');
      expect(body2, 0);
      expect(gate.isCompleted, isFalse);
      expect(await h.pstate(handle), 'running', reason: '원 실행을 End하지 않는다');
      final stop = await c0.acquireStop(ownerId: 'acct', ttlMs: 5000);
      final d = await c0.drain(
          barrierId: stop.data['barrierId'] as String,
          ownerId: 'acct',
          generation: stop.data['generation'] as int);
      expect(d.code, isNot('Drained'));
      gate.complete();
      await first;
    });

    test('O07 Stopped/Fenced/Revoking/Closed/Ended 관찰 응답의 재생은 owner로 승격하지 않는다', () {
      final broker = OwnershipBroker();
      for (final code in ['AlreadyEntered', 'Stopped', 'Fenced', 'Revoking', 'Closed', 'Ended']) {
        for (final replayed in [true, false]) {
          final op = broker.adoptReservation('h-$code-$replayed', 'dbA', OpKind.unit)!
            ..phase = OpPhase.awaitEnter
            ..uncertainEnter = true;
          expect(broker.classifyEnter(op, reply(code, replayed: replayed)), EnterKind.observed);
          expect(op.startLatch, StartLatch.neverStarted);
        }
      }
    });

    test('O13 직접 만든 예약 + 처리 전 일회 오류 → 동일 enter 재시도: 정상 최초 grant, body 1', () async {
      var fail = true;
      final c = client((m, a) async {
        if (m == 'enterUnit' && fail) {
          fail = false;
          throw PlatformException(code: 'Unavailable', message: 'before processing');
        }
        return native.invoke(m, a);
      });
      await c.status();
      final ex = ControlExecutor(control: c, newRequestId: h.req);
      final pc = client();
      await pc.status();
      final parent = await startDriver(pc, h.req);
      OwnershipBroker.engine.debugAdoptRunning(parent, 'dbA', kind: OpKind.driver);
      var runs = 0;
      final out = await ex.withUnit<int>(
          unit: 'U-M2', dbUuid: 'dbA', scope: null, parent: parent, body: (f, ch) async => ++runs);
      expect(out.didRun, isTrue);
      expect(runs, 1);
    });

    test('O14 직접 만든 예약 + 결과 불명 지속: 자기 예약 정리. raw claimed handle은 정리 금지', () async {
      final c = client((m, a) async {
        if (m == 'enterUnit') throw PlatformException(code: 'Unavailable');
        return native.invoke(m, a);
      });
      await c.status();
      final ex = ControlExecutor(control: c, newRequestId: h.req);
      final pc = client();
      await pc.status();
      final parent = await startDriver(pc, h.req);
      OwnershipBroker.engine.debugAdoptRunning(parent, 'dbA', kind: OpKind.driver);
      await expectLater(
        ex.withUnit<int>(
            unit: 'U-M2', dbUuid: 'dbA', scope: null, parent: parent, body: (f, ch) async => 1),
        throwsA(isA<ControlError>()),
      );
      expect(await h.count('participant', where: "state!='ended' AND handle!='$parent'"), 0,
          reason: '자기 독점 예약은 봉인 후 정리 (claimed handle은 정리하지 않는다: slice_r2 R3 시험)');
    });

    test('O15 Granted write의 abandon은 Closed, InUse의 abandon 실패는 actualTxnEnd로 넘어가지 않는다', () async {
      final c = client();
      await c.status();
      final parent = await startDriver(c, h.req);
      final unit = (await c.reserveUnit(
          requestId: h.req(), unit: 'U-M2', dbUuid: 'dbA', parentHandle: parent)).data['handle'] as String;
      await c.enterUnit(unit, h.req());
      final b = await c.beginWrite(unit, h.req());
      final permit = b.data['permitId'] as String;
      expect((await c.abandonWrite(permit, h.req())).status, 'Closed');
      final b2 = await c.beginWrite(unit, h.req());
      final permit2 = b2.data['permitId'] as String;
      await c.enterWrite(permit2, h.req()); // InUse
      await expectLater(c.abandonWrite(permit2, h.req()), throwsA(isA<ControlError>()));
      expect(await h.count('permit', where: "state='inUse'"), 1, reason: 'InUse는 유지');
    });

    test('O21 end Busy/지속 Busy: 자기 종료만 재시도, 지속이면 Pending', () async {
      var busy = 3;
      final c = client((m, a) async {
        if (m == 'end' && busy > 0) {
          busy--;
          return {'protocol': 1, 'code': 'Busy', 'grant': false, 'replayed': false};
        }
        return native.invoke(m, a);
      });
      await c.status();
      final ex = ControlExecutor(control: c, newRequestId: h.req);
      final pc = client();
      await pc.status();
      final parent = await startDriver(pc, h.req);
      OwnershipBroker.engine.debugAdoptRunning(parent, 'dbA', kind: OpKind.driver);
      await expectLater(
        ex.withUnit<int>(
            unit: 'U-M2', dbUuid: 'dbA', scope: null, parent: parent, body: (f, ch) async => 1),
        throwsA(isA<UnitCleanupPending>()),
      );
      expect(OwnershipBroker.engine.pendingCleanups, isNotEmpty, reason: '의무는 broker에 보존');
      await OwnershipBroker.engine.retryPendingCleanups(); // 소유자가 다시 시도하면 확인된다
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
    });

    test('O22 publishPlan Published / status Ready / heartbeat Ended는 종료 확인이 아니다', () {
      expect(confirmEnded(reply('Published')), isFalse);
      expect(confirmEnded(reply('Ready')), isFalse);
      expect(confirmEnded(reply('AlreadyFinished')), isFalse);
      expect(confirmClosed(reply('Ended')), isFalse);
      expect(confirmEnded(reply('Ended')), isTrue);
      expect(confirmClosed(reply('Closed')), isTrue);
    });

    test('O24 ScheduleWait는 ended:true+capacityWait:true일 때만 driver 종료 확인', () {
      Res sw(Map<String, Object?> d) => Res('ScheduleWait', {'grant': false, 'replayed': false, ...d});
      expect(confirmPlanFinish(sw({'ended': true, 'capacityWait': true})), isTrue);
      expect(confirmPlanFinish(sw({})), isFalse);
      expect(confirmPlanFinish(sw({'ended': true})), isFalse);
      expect(confirmPlanFinish(reply('Published')), isTrue);
      expect(confirmPlanFinish(reply('RetryPlan')), isFalse);
      expect(confirmPlanFinish(reply('Busy')), isFalse);
    });
  });

  group('Worker 완료 (§7, O25/O26/O29/O31/O36/O38)', () {
    const ch = MethodChannel('com.fentanest.mysafetyreport/community_work');
    final finishes = <Map<Object?, Object?>>[];
    setUp(() {
      OwnershipBroker.resetEngineForTest();
      finishes.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, (MethodCall c) async {
        if (c.method == 'finish') finishes.add(Map.of(c.arguments as Map));
        return null;
      });
    });
    tearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));

    test('O26 같은 engine의 두 번째 dispatcher는 observer: session 없음, finish 0', () {
      final b = OwnershipBroker.engine;
      final first = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h');
      expect(first, isNotNull);
      expect(b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h'), isNull);
    });

    test('O36 Observed/OwnedPending/NotAdmitted는 resourcesEnded:true를 보내지 않는다', () async {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      for (final r in <DispatchResult>[
        const Observed('AlreadyEntered'),
        const OwnedPending('cleanup_pending'),
        const NotAdmitted('disabled'),
      ]) {
        await sendWorkerFinish(ch, s, r);
      }
      expect(finishes, isEmpty);
    });

    test('O25 claimed 관찰(unownedClaimRef)은 proof를 만들 수 없다', () {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      s.unownedClaimRefs++;
      expect(b.completionProof(s), isNull);
    });

    test('claimed: 소유 연산이 모두 닫혔을 때만 proof, finish는 정확히 한 번', () async {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      final op = b.adoptReservation('h', 'dbA', OpKind.driver)!;
      b.trackOwned(s, op);
      expect(b.completionProof(s), isNull, reason: '아직 닫히지 않았다');
      b.markClosed(op);
      final proof = b.completionProof(s)!;
      await sendWorkerFinish(ch, s, OwnedTerminal('executed', proof));
      await sendWorkerFinish(ch, s, OwnedTerminal('executed', proof));
      expect(finishes, hasLength(1));
      expect(finishes.single, {'outcome': 'executed', 'resourcesEnded': true});
    });

    test('O38 다른 session의 proof로는 finish할 수 없다 (위조 불가)', () async {
      final b = OwnershipBroker.engine;
      final s1 = b.bindWorkerSession(WorkerMode.legacy)!;
      final proof1 = b.completionProof(s1)!;
      b.releaseWorkerSession(s1);
      final s2 = b.bindWorkerSession(WorkerMode.legacy)!;
      await sendWorkerFinish(ch, s2, OwnedTerminal('deferred', proof1));
      expect(finishes, isEmpty);
    });

    test('O29/O31 bootstrap: 자기 I/O 종료 뒤 proof / 시작한 I/O가 안 끝났으면 proof 없음 / 빈 scope proof', () {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.bootstrap)!;
      expect(b.completionProof(s), isNull, reason: '시작 여부 불명이면 proof 없음');
      s.bootstrapIoStarted = true;
      expect(b.completionProof(s), isNull, reason: 'I/O가 아직 끝나지 않았다 (O28)');
      s.bootstrapIoEnded = true;
      expect(b.completionProof(s), isNotNull);
      b.releaseWorkerSession(s);
      final empty = b.bindWorkerSession(WorkerMode.bootstrap)!..bootstrapEmptyScope = true;
      expect(b.completionProof(empty), isNotNull, reason: '다른 engine 때문에 Busy인 빈 자기 scope');
    });
  });
}
