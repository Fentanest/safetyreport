// D221 RECOVERY-PLAN v2 §7.4 (D1): the production RecoverySourceIoScope runner admits the whole source body
// through the OWNER storage activity with `controlRecoverySource=<sourceCheckId>` (O1 40c89217), bound to the
// helper reservation, and never starts the body without the helper reservation.
import 'dart:isolate';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/recovery/recovery_source_io_scope.dart';

const _path = '/data/data/pkg/databases/community.db';
const _check = '66666666-6666-4666-8666-666666666661';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<MethodCall> calls;
  late List<Map> helperCalls;
  ReceivePort? helper;

  setUp(() {
    calls = [];
    helperCalls = [];
    RecoverySourceIoScope.debugAndroidFenced = true;
    DatabaseStorage.debugNativeBridge = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'dbResolve':
              final path = (call.arguments as Map)['path'] as String;
              return {'path': path, 'family': path};
            case 'dbConnect':
              return 'lease-1';
            case 'dbTag':
            case 'dbCheck':
            case 'dbRelease':
              return null;
            default:
              throw StateError('unexpected ${call.method}');
          }
        });
  });

  tearDown(() {
    helper?.close();
    helper = null;
    RecoverySourceIoScope.debugAndroidFenced = false;
    RecoverySourceIoScope.debugHelperPort = null;
    DatabaseStorage.debugNativeBridge = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
  });

  /// A helper isolate port that answers srOpenReserve with one reservation.
  SendPort fakeHelper() {
    final port = helper = ReceivePort();
    port.listen((message) {
      final map = message as Map;
      helperCalls.add(map);
      (map['sendPort'] as SendPort).send({
        'result': {'hostId': 'abcdef1234567890', 'reservation': 7},
      });
    });
    return port.sendPort;
  }

  test('the body runs inside the controlRecoverySource activity', () async {
    RecoverySourceIoScope.debugHelperPort = (_) async => fakeHelper();
    var ran = false;
    final result = await RecoverySourceIoScope.run<String>(
      _check,
      _path,
      () async {
        ran = true;
        expect(
          calls.where((c) => c.method == 'dbConnect'),
          hasLength(1),
          reason: 'admitted before the body starts',
        );
        return 'ok';
      },
    );
    expect((ran, result), (true, 'ok'));
    expect(helperCalls.single['method'], 'srOpenReserve');
    expect((helperCalls.single['arguments'] as Map)['path'], _path);
    final connect = calls.singleWhere((c) => c.method == 'dbConnect');
    final args = connect.arguments as Map;
    expect(args['controlRecoverySource'], _check);
    expect(args.containsKey('controlBootstrap'), isFalse);
    expect(args['scopeReservation'], 7);
    expect(calls.where((c) => c.method == 'dbRelease'), isNotEmpty);
  });

  test(
    'no helper: the body never starts and no storage call is made',
    () async {
      RecoverySourceIoScope.debugHelperPort = (_) async => null;
      var ran = false;
      await expectLater(
        RecoverySourceIoScope.run<void>(_check, _path, () async => ran = true),
        throwsA(
          isA<RecoverySourceIoUnregistered>().having(
            (e) => e.code,
            'code',
            'helper_missing',
          ),
        ),
      );
      expect(ran, isFalse);
      expect(calls, isEmpty);
    },
  );

  test('native refusing the lease stops the body before it starts', () async {
    RecoverySourceIoScope.debugHelperPort = (_) async => fakeHelper();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
          calls.add(call);
          if (call.method == 'dbResolve') {
            final path = (call.arguments as Map)['path'] as String;
            return {'path': path, 'family': path};
          }
          if (call.method == 'dbConnect') {
            throw PlatformException(code: 'database_bootstrap_unprovable');
          }
          return null;
        });
    var ran = false;
    await expectLater(
      RecoverySourceIoScope.run<void>(_check, _path, () async => ran = true),
      throwsA(anything),
    );
    expect(ran, isFalse);
  });
}
