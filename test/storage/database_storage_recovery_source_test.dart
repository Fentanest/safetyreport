import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// D221-O1 fail-first: `DatabaseStorage.readActivity(..., controlRecoverySource:)`
/// passes the source lease through `dbConnect` like `controlBootstrap`, and
/// refuses both arguments together before any I/O.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<MethodCall> calls;
  setUp(() {
    calls = [];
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
            case 'dbWrite':
              return 'write-1';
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
    DatabaseStorage.debugNativeBridge = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(DatabaseStorage.channel, null);
  });

  test('controlRecoverySource is forwarded on dbConnect, released after body', () async {
    const checkId = '123e4567-e89b-42d3-a456-426614174000';
    final result = await DatabaseStorage.readActivity<String>(
      '/data/data/pkg/databases/community.db',
      () async => 'ok',
      scopeHost: 'abcdef1234567890',
      scopeReservation: 7,
      controlRecoverySource: checkId,
    );
    expect(result, 'ok');
    final connect = calls.where((c) => c.method == 'dbConnect').single;
    final connectArgs = connect.arguments as Map;
    expect(connectArgs['controlRecoverySource'], checkId);
    expect(connectArgs.containsKey('controlBootstrap'), isFalse);
    expect(connectArgs['role'], 'activity');
    expect(connectArgs['scopeReservation'], 7);
    expect(
      calls.where((c) => c.method == 'dbRelease').length,
      greaterThanOrEqualTo(1),
    );
  });

  test('controlBootstrap and controlRecoverySource together are refused before I/O', () async {
    await expectLater(
      () => DatabaseStorage.readActivity<String>(
        '/data/data/pkg/databases/community.db',
        () async => 'ok',
        scopeHost: 'abcdef1234567890',
        scopeReservation: 7,
        controlBootstrap: '123e4567-e89b-42d3-a456-426614174001',
        controlRecoverySource: '123e4567-e89b-42d3-a456-426614174000',
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect(calls.where((c) => c.method == 'dbConnect'), isEmpty);
  });

  test('controlBootstrap-only path is unchanged', () async {
    const capability = '123e4567-e89b-42d3-a456-426614174001';
    await DatabaseStorage.readActivity<String>(
      '/data/data/pkg/databases/community.db',
      () async => 'ok',
      scopeHost: 'abcdef1234567890',
      scopeReservation: 7,
      controlBootstrap: capability,
    );
    final connect = calls.where((c) => c.method == 'dbConnect').single;
    final connectArgs = connect.arguments as Map;
    expect(connectArgs['controlBootstrap'], capability);
    expect(connectArgs.containsKey('controlRecoverySource'), isFalse);
  });
}
