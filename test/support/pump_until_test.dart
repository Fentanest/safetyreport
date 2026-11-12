import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'pump_until.dart';

void main() {
  testWidgets(
    'host file completion survives a delay longer than the old iteration budget',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('pump-until-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/ready');
      var completed = false;
      final watch = Stopwatch()..start();
      late Future<void> work;
      await tester.runAsync(() async {
        work = () async {
          await Future<void>.delayed(const Duration(milliseconds: 650));
          await file.writeAsString('ready');
          completed = true;
        }();
      });
      await pumpUntil(tester, () => completed, reason: 'delayed host file');
      expect(file.readAsStringSync(), 'ready');
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 650)),
      );
      await tester.runAsync(() => work);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a missing observable completion fails within the real-time bound',
    (tester) async {
      await expectLater(
        pumpUntil(
          tester,
          () => false,
          reason: 'broken flow',
          timeout: const Duration(milliseconds: 80),
        ),
        throwsA(isA<TestFailure>()),
      );
    },
  );
}
