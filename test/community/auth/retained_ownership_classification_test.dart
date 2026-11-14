// Ownership broker classification lattice, independent of any native.
// Ported from the pure group of the retired v1-fixed-sequence ownership
// tests: the enter-code × grant × replay × ownership-state table and the
// start/suppress CAS invariants. No host, no FakeNative, no SQLite —
// broker logic only. The v1 execution sequences that drove a fake native
// are not ported here (separate typed-v2 integration coverage owns them).
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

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
  });
}
