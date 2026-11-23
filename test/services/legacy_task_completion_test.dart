// ENGINE-ORPHAN 6: a legacy WorkManager task hands its engine back ONLY after the owned control cleanup
// actually completed — for the true, false and exception (Exception and Error) dispatch results alike —
// and a blocked/unconfirmed cleanup keeps the task (no false/exception that would let the plugin destroy
// the engine). Values are asserted, not just that a Future completed.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/legacy_task_completion.dart';

void main() {
  late List<String> order;
  late Completer<bool> cleanup;
  setUp(() {
    order = [];
    cleanup = Completer<bool>();
  });
  Future<bool> disposal() {
    order.add('disposal_started');
    return cleanup.future.then((v) {
      order.add('disposal_done');
      return v;
    });
  }

  Future<void> expectHeldUntilCleanup(Future<Object?> task) async {
    var returned = false;
    unawaited(
      task.then((_) => returned = true, onError: (_) => returned = true),
    );
    await pumpEventQueue();
    expect(returned, isFalse, reason: 'engine not handed back before cleanup');
    expect(order.last, 'disposal_started');
  }

  test('dispatch executed → true, only after cleanup completed', () async {
    final task = completeLegacyTask(
      dispatch: () async => 'executed',
      disposalDone: disposal,
    );
    await expectHeldUntilCleanup(task);
    cleanup.complete(true);
    expect(await task, isTrue);
    expect(order, ['disposal_started', 'disposal_done']);
  });

  test(
    'dispatch bootstrap_failed → false (retry), only after cleanup completed',
    () async {
      final task = completeLegacyTask(
        dispatch: () async => 'bootstrap_failed',
        disposalDone: disposal,
      );
      await expectHeldUntilCleanup(task);
      cleanup.complete(true);
      expect(await task, isFalse);
    },
  );

  test(
    'dispatch Exception → recorded, false, only after cleanup completed',
    () async {
      final seen = <Object>[];
      final task = completeLegacyTask(
        dispatch: () async => throw const FormatException('upload'),
        disposalDone: disposal,
        onDispatchError: seen.add,
      );
      await expectHeldUntilCleanup(task);
      cleanup.complete(true);
      expect(await task, isFalse);
      expect(seen.single, isA<FormatException>());
    },
  );

  test(
    'dispatch Error → rethrown with the original error, only after cleanup completed',
    () async {
      final task = completeLegacyTask(
        dispatch: () async => throw StateError('bug'),
        disposalDone: disposal,
      );
      await expectHeldUntilCleanup(task);
      cleanup.complete(true);
      await expectLater(
        task,
        throwsA(isA<StateError>().having((e) => e.message, 'message', 'bug')),
      );
    },
  );

  test(
    'blocked cleanup: the task never returns (no false that would destroy the engine)',
    () async {
      final task = completeLegacyTask(
        dispatch: () async => 'executed',
        disposalDone: disposal,
      );
      var returned = false;
      unawaited(
        task.then((_) => returned = true, onError: (_) => returned = true),
      );
      await pumpEventQueue(times: 100);
      expect(returned, isFalse);
    },
  );

  test('stop handler waits for the same actual completion', () async {
    var stopped = false;
    final stop = stopLegacyTask(
      disposalDone: disposal,
    ).then((_) => stopped = true);
    await pumpEventQueue();
    expect(stopped, isFalse);
    cleanup.complete(true);
    await stop;
    expect(stopped, isTrue);
  });
}
