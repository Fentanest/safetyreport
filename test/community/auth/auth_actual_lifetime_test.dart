import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'auth_fence_fixture.dart';

void main() {
  test(
    'completion slot precedes rawStart and adds no native write permission',
    () async {
      final port = WritePort();
      final children = <Future<Object?>>[];
      await AuthExecutionContext.run(port, (execution) async {
        final value = await execution.runActual(() async {
          expect(
            children,
            hasLength(1),
            reason: 'enroll before synchronous raw reentry',
          );
          expect(identical(AuthExecutionContext.current, execution), isTrue);
          return 7;
        });
        expect(value, 7);
      }, actualChildren: children);
      expect(port.begin, 0);
      expect(port.enter, 0);
    },
  );

  test(
    'caller timeout cannot End unit before raw response AND stream settle',
    () async {
      final port = WritePort();
      final response = Completer<void>(), stream = Completer<void>();
      final callerTimedOut = Completer<void>();
      var ended = false;
      final actual =
          AuthExecutionContext.run(port, (execution) async {
            try {
              await execution
                  .runActual(() async {
                    await response.future;
                    await stream.future;
                  })
                  .timeout(Duration.zero);
            } on TimeoutException {
              callerTimedOut.complete();
            }
          }).whenComplete(() {
            ended = true;
          });
      await callerTimedOut.future;
      await Future<void>.delayed(Duration.zero);
      expect(ended, isFalse);
      response.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        ended,
        isFalse,
        reason: 'response arrival is not stream completion',
      );
      stream.complete();
      await actual;
      expect(ended, isTrue);
      expect(port.begin, 0);
    },
  );

  test(
    'late raw error after caller timeout is observed and pending outcome stays pending',
    () async {
      final raw = Completer<void>(), timeout = Completer<void>();
      var ended = false;
      final actual =
          AuthExecutionContext.run(WritePort(), (execution) async {
            try {
              await execution
                  .runActual(() => raw.future)
                  .timeout(Duration.zero);
            } on TimeoutException {
              timeout.complete();
            }
            return 'pending';
          }).whenComplete(() {
            ended = true;
          });
      await timeout.future;
      expect(ended, isFalse);
      raw.completeError(StateError('synthetic_raw_failure'));
      expect(await actual, 'pending');
      expect(ended, isTrue);
    },
  );

  test(
    'synchronous raw failure preserves the original error and closes its slot',
    () async {
      final original = StateError('synthetic_start_failure');
      await expectLater(
        AuthExecutionContext.run(
          WritePort(),
          (execution) => execution.runActual<void>(() => throw original),
        ),
        throwsA(same(original)),
      );
    },
  );

  test(
    'body failure still joins every raw child and blocks late enrollment',
    () async {
      final raw = Completer<void>(), returned = Completer<void>();
      final original = StateError('synthetic_body_failure');
      late AuthExecutionContext captured;
      var ended = false;
      final actual = AuthExecutionContext.run(WritePort(), (execution) async {
        captured = execution;
        execution.runActual(() => raw.future);
        returned.complete();
        throw original;
      });
      final checked = expectLater(actual, throwsA(same(original))).whenComplete(
        () {
          ended = true;
        },
      );
      await returned.future;
      await Future<void>.delayed(Duration.zero);
      expect(ended, isFalse);
      expect(
        () => captured.runActual(() async {}),
        throwsA(isA<AuthFenceWait>()),
      );
      raw.complete();
      await checked;
      expect(ended, isTrue);
    },
  );

  test(
    'current-null legal path invokes raw I/O without creating unit or ticket',
    () async {
      expect(AuthExecutionContext.current, isNull);
      var rawStarts = 0;
      Future<int> start() async {
        rawStarts++;
        return 9;
      }

      final context = AuthExecutionContext.current;
      final result = context == null
          ? await start()
          : await context.runActual(start);
      expect(result, 9);
      expect(rawStarts, 1);
      expect(AuthExecutionContext.current, isNull);
    },
  );
}
