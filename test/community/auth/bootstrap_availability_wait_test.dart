// ENGINE-ORPHAN 4.1 W3 (optlink-4.8): logical waiter vs delivery attempts. No bootstrap state is
// polled; only the CURRENT attempt's answer counts; a lost reply is re-observed with the same ID.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/bootstrap_availability_wait.dart';

class _Native implements Exception {
  _Native(this.code);
  final String code;
}

void main() {
  late List<(String, int)> sent;
  late List<Completer<Map<Object?, Object?>>> attempts;
  late List<Completer<void>> timers;
  BootstrapAvailabilityWait waiter() => BootstrapAvailabilityWait(
    (id, gen) {
      sent.add((id, gen));
      final c = Completer<Map<Object?, Object?>>();
      attempts.add(c);
      return c.future;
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
    final w = waiter().wait(waiterId: 'w1', generation: 1).then((_) => done++);
    await pumpEventQueue();
    attempts.single.complete(ok('w1', 1));
    await w;
    expect(done, 1);
    expect(sent, [('w1', 1)]);
  });

  test(
    'lost/hanging reply: only the attempt expires, the SAME id/generation is re-observed, old late error ignored',
    () async {
      var done = false;
      final w = waiter()
          .wait(waiterId: 'w1', generation: 3)
          .then((_) => done = true);
      await pumpEventQueue();
      timers[0].complete(); // first attempt hangs → expired
      await pumpEventQueue();
      expect(sent, [('w1', 3), ('w1', 3)], reason: 'same waiter, no new one');
      // Native completes the replaced attempt with CompletionUnavailable: must not end the operation.
      attempts[0].completeError(_Native('CompletionUnavailable'));
      await pumpEventQueue();
      expect(done, isFalse);
      attempts[1].complete(ok('w1', 3));
      await w;
      expect(done, isTrue);
    },
  );

  test(
    'backoff doubles and is capped (finite), never discards the wait',
    () async {
      final delays = <Duration>[];
      final w = BootstrapAvailabilityWait(
        (id, gen) => Completer<Map<Object?, Object?>>().future, // never answers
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
      unawaited(w.wait(waiterId: 'w', generation: 1));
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
      final w = waiter().wait(waiterId: 'w1', generation: 1);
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
      final w = waiter().wait(waiterId: 'w2', generation: 2);
      await pumpEventQueue();
      attempts.single.complete(ok('w1', 1));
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
