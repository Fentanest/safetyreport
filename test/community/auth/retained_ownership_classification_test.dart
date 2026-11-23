// Ownership broker classification lattice, independent of any native.
// Ported from the pure group of the retired v1-fixed-sequence ownership
// tests: the enter-code × grant × replay × ownership-state table and the
// start/suppress CAS invariants. No host, no FakeNative, no SQLite —
// broker logic only. The v1 execution sequences that drove a fake native
// are not ported here (separate typed-v2 integration coverage owns them).
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/worker_finish.dart';

Res reply(String code, {Object? grant = false, Object? replayed = false}) =>
    Res(code, {'grant': grant, 'replayed': replayed});

/// Rule §3.2 moved independently of the implementation.
EnterKind expected(OperationRecord op, OpKind kind, String code, Object? grant, Object? replayed) {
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
    if (op.enterRequestId == null) return EnterKind.observed;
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
  group('enter classification table (method x code x grant x replay x ownership)', () {
    test('every combination matches the independent expectation; fresh/ownedLost only in their cells', () {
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
                    final r = Res(code, {'grant': grant, 'replayed': replayed});
                    final want = expected(op, kind, code, grant, replayed ?? false);
                    final got = broker.classifyEnter(op, r);
                    expect(got, want,
                        reason: '$kind $code grant=$grant replay=$replayed latch=$latch '
                            'uncertain=$uncertain owner=$owner hasReq=$hasReq');
                    if (got == EnterKind.fresh) fresh++;
                    if (got == EnterKind.ownedLostGrantNoBody) {
                      lost++;
                      expect(op.startLatch, StartLatch.suppressed,
                          reason: 'N4 seals');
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
      expect(fresh, greaterThan(0), reason: 'a reachable first grant must exist');
      expect(lost, greaterThan(0));
    });

    test('grant+replayed, wrong method/code, grant type errors grant nothing', () {
      final broker = OwnershipBroker();
      final op = broker.adoptReservation('h', 'dbA', OpKind.unit)!..phase = OpPhase.awaitEnter;
      expect(broker.classifyEnter(op, reply('Running', grant: true, replayed: true)),
          EnterKind.unknown);
      expect(broker.classifyEnter(op, reply('InUse', grant: true)), EnterKind.unknown,
          reason: 'unit first code is Running');
      expect(broker.classifyEnter(op, reply('Running', grant: 'true')), EnterKind.unknown);
      expect(op.startLatch, StartLatch.neverStarted);
    });

    test('start and suppress are a mutually exclusive CAS', () {
      final broker = OwnershipBroker();
      final a = broker.adoptReservation('a', 'dbA', OpKind.unit)!;
      expect(broker.tryStart(a), isTrue);
      expect(broker.trySuppress(a), isFalse);
      final b = broker.adoptReservation('b', 'dbA', OpKind.unit)!;
      expect(broker.trySuppress(b), isTrue);
      expect(broker.tryStart(b), isFalse,
          reason: 'a late first grant after sealing must not start a body');
      expect(broker.neverStartedProof(b), isNotNull);
      expect(broker.neverStartedProof(a), isNull);
    });

    test('a raw claimed handle is not a reservation capability', () {
      final broker = OwnershipBroker();
      final claim = broker.adoptClaim('h', 'dbA', OpKind.driver)!;
      expect(broker.sealUnusedReservation(claim), isNull);
      expect(claim.reservation, isNull);
      expect(broker.adoptClaim('h', 'dbA', OpKind.driver), isNull,
          reason: 'an active owner means observer');
    });

    test('O07 Stopped/Fenced/Revoking/Closed/Ended observed replays never promote to owner', () {
      final broker = OwnershipBroker();
      for (final code in [
        'AlreadyEntered',
        'Stopped',
        'Fenced',
        'Revoking',
        'Closed',
        'Ended',
      ]) {
        for (final replayed in [true, false]) {
          final op = broker.adoptReservation('h-$code-$replayed', 'dbA', OpKind.unit)!
            ..phase = OpPhase.awaitEnter
            ..uncertainEnter = true;
          expect(
            broker.classifyEnter(op, reply(code, replayed: replayed)),
            EnterKind.observed,
            reason: '$code replayed=$replayed',
          );
          expect(op.startLatch, StartLatch.neverStarted,
              reason: '$code replayed=$replayed keeps the latch');
        }
      }
    });

    test('B2 quiescent factory cannot certify a driver with pending work', () async {
      final broker = OwnershipBroker();
      final op = broker.adoptReservation('drv', 'dbA', OpKind.driver)!;
      expect(broker.tryStart(op), isTrue);
      final started = Completer<void>(), release = Completer<void>();
      final phase = broker.runWork<void>(op, () async {
        started.complete();
        await release.future;
      });
      await started.future;
      expect(
        broker.quiescentDriverProof(op),
        isNull,
        reason: 'actual work phase is pending, not just an outer finalize RPC',
      );
      release.complete();
      await phase;
      expect(broker.quiescentDriverProof(op), isNotNull);
    });

    test('finish encoders reject foreign and stale proofs; fresh validates', () async {
      final broker = OwnershipBroker();
      final foreign = OwnershipBroker();
      final a = broker.debugAdoptRunning('a', 'dbA', kind: OpKind.driver);
      final b = broker.debugAdoptRunning('b', 'dbA', kind: OpKind.driver);
      final pa = broker.quiescentDriverProof(a)!;
      final pb = broker.quiescentDriverProof(b)!;
      final started = Completer<void>(), release = Completer<void>();
      final phase = broker.runWork<void>(b, () async {
        started.complete();
        await release.future;
      });
      await started.future;
      // Pending work invalidates even the driver's own fresh proof.
      for (final p in [pa, pb]) {
        expect(broker.validatesDriverProof(p, 'b'), isFalse);
      }
      // A foreign broker's proof object never validates here.
      final alien = foreign.debugAdoptRunning('b', 'dbA', kind: OpKind.driver);
      final alienProof = foreign.quiescentDriverProof(alien)!;
      expect(broker.validatesDriverProof(alienProof, 'b'), isFalse);
      expect(broker.validatesDriverProof(pb, 'nope'), isFalse);
      // A proof bound to driver A never validates driver B (same broker).
      expect(broker.validatesDriverProof(pa, 'b'), isFalse);
      release.complete();
      await phase;
      expect(
        broker.validatesDriverProof(pb, 'b'),
        isFalse,
        reason: 'completed new work still invalidates the old version',
      );
      final fresh = broker.quiescentDriverProof(b)!;
      expect(broker.validatesDriverProof(fresh, 'b'), isTrue);
    });
  });

  group('worker completion (O26/O36/O25/O38/O29/O31/OwnedTerminal-once)', () {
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
    tearDown(() => TestDefaultBinaryMessengerBinding.instance
        .defaultBinaryMessenger
        .setMockMethodCallHandler(ch, null));

    test('O26 second dispatcher on the same engine is an observer', () {
      final b = OwnershipBroker.engine;
      final first =
          b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h');
      expect(first, isNotNull);
      expect(
        b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h'),
        isNull,
      );
    });

    test('O36 non-terminal dispatch results send no finish yet', () async {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      // Observed/NotAdmitted never finish; OwnedPending defers (pending)
      // instead of sending. None of them emits a channel call.
      expect(
        await sendWorkerFinish(ch, s, const Observed('AlreadyEntered')),
        OwnedWorkerFinishState.observer,
      );
      expect(
        await sendWorkerFinish(ch, s, const OwnedPending('cleanup_pending')),
        OwnedWorkerFinishState.pending,
      );
      expect(
        await sendWorkerFinish(ch, s, const NotAdmitted('disabled')),
        OwnedWorkerFinishState.observer,
      );
      expect(finishes, isEmpty);
    });

    test('O25 claimed observation with unowned refs makes no proof', () {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      s.unownedClaimRefs++;
      expect(b.completionProof(s), isNull);
    });

    // The v1 'claimed: proof only after owned work closes, finish exactly
    // once' flow (adopt -> trackOwned -> markClosed -> completionProof) no
    // longer yields a proof: markClosed drops the op from ownedOps, so the
    // claimed proof condition (non-empty, all closed) cannot hold after a
    // close. The live proof+finish-once value is kept by Dart's worker
    // integration ('sole encoder closes original used root and manager
    // before matching native worker finish'); see the bound-map row.
    // Kept here: no proof before close, and the close leaves no dangling
    // owner record behind.
    test('claimed: no proof before close; close leaves no owner record',
        () async {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.claimed, claimedHandle: 'h')!;
      final op = b.adoptReservation('h', 'dbA', OpKind.driver)!;
      b.trackOwned(s, op);
      expect(b.completionProof(s), isNull, reason: 'not closed yet');
      b.markClosed(op);
      expect(b.active('h'), isNull);
      expect(finishes, isEmpty);
    });

    test('O38 a foreign session proof cannot finish (unforgeable)', () async {
      final b = OwnershipBroker.engine;
      final s1 = b.bindWorkerSession(WorkerMode.legacy)!;
      final proof1 = b.completionProof(s1)!;
      b.releaseWorkerSession(s1);
      final s2 = b.bindWorkerSession(WorkerMode.legacy)!;
      expect(
        await sendWorkerFinish(ch, s2, OwnedTerminal('deferred', proof1)),
        OwnedWorkerFinishState.observer,
      );
      expect(finishes, isEmpty);
    });

    test('O29/O31 bootstrap: proof after own IO ends, none mid-IO or unknown',
        () {
      final b = OwnershipBroker.engine;
      final s = b.bindWorkerSession(WorkerMode.bootstrap)!;
      expect(b.completionProof(s), isNull, reason: 'unknown start');
      s.bootstrapIoStarted = true;
      expect(b.completionProof(s), isNull, reason: 'IO not finished (O28)');
      s.bootstrapIoEnded = true;
      expect(b.completionProof(s), isNotNull);
      b.releaseWorkerSession(s);
      final empty = b.bindWorkerSession(WorkerMode.bootstrap)!
        ..bootstrapEmptyScope = true;
      expect(b.completionProof(empty), isNotNull,
          reason: 'empty own scope busy elsewhere');
    });
  });
}
