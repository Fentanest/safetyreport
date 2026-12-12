import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:workmanager/workmanager.dart';

const _channelName = 'com.fentanest.mysafetyreport/attestation';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <Map<Object?, Object?>>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), (
          call,
        ) async {
          if (call.method != 'scheduleWork') return null;
          calls.add(call.arguments as Map<Object?, Object?>);
          return {'registered': true};
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel(_channelName), null);
  });

  test(
    'periodic registration forwards the requested existing work policy',
    () async {
      await const NativeWorkScheduler().registerPeriodicTask(
        'unique-update',
        'task-update',
        frequency: const Duration(hours: 1),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      );
      expect(calls.single['policy'], 'update');
    },
  );

  test('periodic registration defaults to keep', () async {
    await const NativeWorkScheduler().registerPeriodicTask(
      'unique-default',
      'task-default',
      frequency: const Duration(hours: 1),
    );
    await const NativeWorkScheduler().registerPeriodicTask(
      'unique-keep',
      'task-keep',
      frequency: const Duration(hours: 1),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
    expect(calls.map((call) => call['policy']), ['keep', 'keep']);
  });
}
