// ENGINE-ORPHAN 4.1 W3 (optlink-4.8): logical waiter vs delivery attempts. No bootstrap state is
// polled; only the CURRENT attempt's answer counts; a lost reply is re-observed with the same ID.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/bootstrap_availability_wait.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';

class _Native implements Exception {
  _Native(this.code);
  final String code;
}

const _w1 = '7d3c1f62-5a0b-4f7e-9c11-2b8e4a6d0f01';
const _w2 = '7d3c1f62-5a0b-4f7e-9c11-2b8e4a6d0f02';
const _w = '7d3c1f62-5a0b-4f7e-9c11-2b8e4a6d0f03';

void main() {
  late List<(String, int)> sent;
  late List<Completer<Map<Object?, Object?>>> attempts;
  late List<Completer<void>> timers;
  // Each delivery attempt goes through the REAL transport method (its binding check included); only the
  // native answer is stubbed.
  Future<BootstrapAvailability> deliver(
    String id,
    int gen,
    Future<Map<Object?, Object?>> answer,
  ) => ControlV2Transport(
    (_, _) => answer,
    newNonce: () => throw StateError('no nonce for a wake'),
  ).awaitBootstrapAvailability(waiterId: id, generation: gen);
  BootstrapAvailabilityWait waiter() => BootstrapAvailabilityWait(
    (id, gen) {
      sent.add((id, gen));
      final c = Completer<Map<Object?, Object?>>();
      attempts.add(c);
      return deliver(id, gen, c.future);
    },
    delay: (d) {
      final t = Completer<void>();
      timers.add(t);
      return t.future;
    },
  );
  Map<Object?, Object?> ok(String id, int gen) => {
    'disposition': 'BootstrapAvailable',
    'grant': false,
    'waiterId': id,
    'generation': gen,
  };
  setUp(() {
    sent = [];
    attempts = [];
    timers = [];
    BootstrapAvailabilityWait.debugResetGeneration();
  });

  test('reply delivered to the current attempt ends the wait once', () async {
    var done = 0;
    final w = waiter().wait(waiterId: _w1, generation: 1).then((_) => done++);
    await pumpEventQueue();
    attempts.single.complete(ok(_w1, 1));
    await w;
    expect(done, 1);
    expect(sent, [(_w1, 1)]);
  });

  test(
    'lost/hanging reply: only the attempt expires, the SAME id/generation is re-observed, old late error ignored',
    () async {
      var done = false;
      final w = waiter()
          .wait(waiterId: _w1, generation: 3)
          .then((_) => done = true);
      await pumpEventQueue();
      timers[0].complete(); // first attempt hangs → expired
      await pumpEventQueue();
      expect(sent, [(_w1, 3), (_w1, 3)], reason: 'same waiter, no new one');
      // Native completes the replaced attempt with CompletionUnavailable: must not end the operation.
      attempts[0].completeError(_Native('CompletionUnavailable'));
      await pumpEventQueue();
      expect(done, isFalse);
      attempts[1].complete(ok(_w1, 3));
      await w;
      expect(done, isTrue);
    },
  );

  test(
    'backoff doubles and is capped (finite), never discards the wait',
    () async {
      final delays = <Duration>[];
      final w = BootstrapAvailabilityWait(
        (id, gen) => deliver(
          id,
          gen,
          Completer<Map<Object?, Object?>>().future,
        ), // never answers
        initialBackoff: const Duration(seconds: 30),
        maxBackoff: const Duration(minutes: 2),
        // Record the first five expiries, then hold the sixth forever (the test ends; nothing keeps looping).
        delay: (d) {
          delays.add(d);
          return delays.length < 6
              ? Future<void>.value()
              : Completer<void>().future;
        },
      );
      unawaited(w.wait(waiterId: _w, generation: 1));
      await pumpEventQueue(times: 50);
      expect(delays.take(5).toList(), [
        const Duration(seconds: 30),
        const Duration(minutes: 1),
        const Duration(minutes: 2),
        const Duration(minutes: 2),
        const Duration(minutes: 2),
      ]);
    },
  );

  test(
    'current attempt CompletionUnavailable (B session ended) ends the logical wait',
    () async {
      final w = waiter().wait(waiterId: _w1, generation: 1);
      await pumpEventQueue();
      attempts.single.completeError(_Native('CompletionUnavailable'));
      await expectLater(
        w,
        throwsA(
          isA<BootstrapAvailabilityEnded>().having(
            (e) => e.code,
            'code',
            'CompletionUnavailable',
          ),
        ),
      );
    },
  );

  test(
    'a reply naming another waiter/generation is not availability',
    () async {
      final w = waiter().wait(waiterId: _w2, generation: 2);
      await pumpEventQueue();
      attempts.single.complete(ok(_w1, 1));
      await expectLater(w, throwsA(isA<BootstrapAvailabilityEnded>()));
    },
  );

  test(
    'generation is monotone per engine session across gateway instances',
    () {
      expect(BootstrapAvailabilityWait.nextGeneration(), 1);
      expect(BootstrapAvailabilityWait.nextGeneration(), 2);
    },
  );
}
