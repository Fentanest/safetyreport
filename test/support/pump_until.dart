import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

/// Advance widget timers while yielding to host I/O. Iterations are not a clock:
/// Fail by elapsed real time if the observable outcome never arrives.
Future<void> pumpUntil(
  WidgetTester tester,
  FutureOr<bool> Function() ready, {
  required String reason,
  Duration timeout = const Duration(seconds: 10),
  Duration step = const Duration(milliseconds: 100),
}) async {
  final realTime = Stopwatch()..start();
  while (true) {
    // Deliver post-frame work before observing its completion. A view that has
    // not started its reload yet can still show the previous loaded contents.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(step);
    if (realTime.elapsed >= timeout) {
      fail('Timed out waiting for $reason (${realTime.elapsedMilliseconds}ms)');
    }
    final remaining = timeout - realTime.elapsed;
    final done = await tester.runAsync(
      () => Future<bool>.sync(ready).timeout(remaining, onTimeout: () => false),
    );
    if (done == true) return;
  }
}
