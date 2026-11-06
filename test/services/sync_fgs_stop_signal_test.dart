import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/navigation/native_call_router.dart';
import 'package:safetyreport/services/sync_engine.dart';

const _channel = NativeCallRouter.channel;

Future<void> _stopped(String? owner, String reason) async {
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        _channel.name,
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('syncFgsStopped', {'owner': owner, 'reason': reason}),
        ),
        (_) {},
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<MethodCall> calls;
  late List<SyncEvent> events;
  late StreamSubscription<SyncEvent> subscription;
  Future<Object?> Function(MethodCall)? handler;

  String getOwner() =>
      (calls.lastWhere((c) => c.method == 'startSyncFgs').arguments
              as Map)['owner']
          as String;

  setUp(() {
    SyncEngine.beginOperation();
    calls = [];
    events = [];
    handler = null;
    subscription = SyncEngine.events.listen(events.add);
    NativeCallRouter.instance.install();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
          calls.add(call);
          if (handler != null) return handler!(call);
          if (call.method == 'stopSyncFgs') {
            // Android stopService -> onDestroy before the stop reply.
            await _stopped(
              (call.arguments as Map)['owner'] as String,
              'destroyed',
            );
          }
          return true;
        });
  });
  tearDown(() async {
    // Every test balances its references; an extra release must be a no-op.
    await SyncEngine.releaseFgs();
    expect(SyncEngine.runningListenable.value, isFalse);
    SyncEngine.beginOperation();
    await subscription.cancel();
    NativeCallRouter.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test(
    'requested destroy cannot log a failure or poison the next operation',
    () async {
      await SyncEngine.acquireFgs('fixture');
      final owner = getOwner();
      await SyncEngine.releaseFgs();
      await _stopped(owner, 'destroyed'); // delayed duplicate
      expect(SyncEngine.stopRequested, isFalse);
      expect(SyncEngine.fgsActive.value, isFalse);
      expect(SyncEngine.runningListenable.value, isFalse);
      expect(events, isEmpty);
      SyncEngine.beginOperation();
      await SyncEngine.acquireFgs('next');
      expect(getOwner(), isNot(owner));
      expect(SyncEngine.stopRequested, isFalse);
      expect(SyncEngine.fgsActive.value, isTrue);
      await SyncEngine.releaseFgs();
      final count = calls.length;
      await SyncEngine.releaseFgs();
      expect(calls, hasLength(count));
    },
  );

  for (final reason in ['timeout', 'destroyed']) {
    test(
      '$reason stops active work once and next operation can restart',
      () async {
        await SyncEngine.acquireFgs('outer');
        await SyncEngine.acquireFgs('inner');
        final owner = getOwner();
        await SyncEngine.releaseFgs();
        expect(calls.where((c) => c.method == 'stopSyncFgs'), isEmpty);
        expect(SyncEngine.fgsActive.value, isTrue);
        await _stopped(owner, reason);
        await _stopped(owner, 'destroyed');
        expect(SyncEngine.stopRequested, isTrue);
        expect(SyncEngine.fgsActive.value, isFalse);
        expect(events.single.message, contains('백그라운드에서 계속 실행되지 못해'));
        SyncEngine.beginOperation(); // live reference must preserve cancellation
        expect(SyncEngine.stopRequested, isTrue);
        await SyncEngine.releaseFgs();
        SyncEngine.beginOperation();
        await SyncEngine.acquireFgs('next');
        await _stopped(owner, 'destroyed');
        expect(SyncEngine.stopRequested, isFalse);
        expect(SyncEngine.fgsActive.value, isTrue);
        await SyncEngine.releaseFgs();
      },
    );
  }

  test('nested normal releases stop once, using the original owner', () async {
    await SyncEngine.acquireFgs('outer');
    final owner = getOwner();
    await SyncEngine.acquireFgs('inner');
    await SyncEngine.releaseFgs();
    expect(SyncEngine.runningListenable.value, isTrue);
    await SyncEngine.releaseFgs();
    expect(calls.map((c) => c.method), ['startSyncFgs', 'stopSyncFgs']);
    expect((calls.last.arguments as Map)['owner'], owner);
    expect(events, isEmpty);
    expect(SyncEngine.stopRequested, isFalse);
  });

  test(
    'old destroy while a new acquisition is active does not stop it',
    () async {
      final stopReply = Completer<Object?>();
      handler = (call) async =>
          call.method == 'stopSyncFgs' ? stopReply.future : true;
      await SyncEngine.acquireFgs('old');
      final oldOwner = getOwner();
      final releasing = SyncEngine.releaseFgs();
      await SyncEngine.acquireFgs('new');
      final newOwner = getOwner();
      expect(newOwner, isNot(oldOwner));
      await _stopped(oldOwner, 'destroyed');
      stopReply.complete(true);
      await releasing;
      expect(SyncEngine.stopRequested, isFalse);
      expect(SyncEngine.fgsActive.value, isTrue);
      await SyncEngine.updateFgsNotification(title: 'new', message: 'progress');
      expect((calls.last.arguments as Map)['owner'], newOwner);
      await SyncEngine.releaseFgs();
    },
  );

  test('failed stop reply still invalidates a delayed destroy', () async {
    handler = (call) async {
      if (call.method == 'stopSyncFgs') {
        throw PlatformException(code: 'STOP_FAILED');
      }
      return true;
    };
    await SyncEngine.acquireFgs('fixture');
    final owner = getOwner();
    await SyncEngine.releaseFgs();
    await _stopped(owner, 'destroyed');
    expect(SyncEngine.stopRequested, isFalse);
    expect(events, isEmpty);
  });

  test('timeout before start reply cannot resurrect the stopped FGS', () async {
    final startReply = Completer<Object?>();
    handler = (_) => startReply.future;
    final acquiring = SyncEngine.acquireFgs('fixture');
    // Let the mocked platform call receive its arguments.
    await Future<void>.delayed(Duration.zero);
    await _stopped(getOwner(), 'timeout');
    startReply.complete(true);
    await acquiring;
    expect(SyncEngine.fgsActive.value, isFalse);
    expect(SyncEngine.stopRequested, isTrue);
    expect(events, hasLength(1));
    await SyncEngine.releaseFgs();
  });

  test('unknown and missing owners cannot interrupt active work', () async {
    await SyncEngine.acquireFgs('fixture');
    await _stopped(null, 'timeout');
    await _stopped('unrelated', 'destroyed');
    expect(SyncEngine.fgsActive.value, isTrue);
    expect(SyncEngine.stopRequested, isFalse);
    expect(events, isEmpty);
    await SyncEngine.releaseFgs();
  });
}
