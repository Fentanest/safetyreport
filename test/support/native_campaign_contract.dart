// One portable public-channel scenario, executed on Mac Swift and iOS.
// Android MethodChannel/device execution is NOT_RUN; not the Kotlin JUnit suite.
import 'package:flutter/services.dart';

// Runs from XCTest's root isolate as well as flutter_test: no test-zone state.
void _expect(Object? actual, Object? expected) {
  if (actual != expected) {
    throw StateError('native contract: expected $expected, got $actual');
  }
}

typedef NativeControlCall =
    Future<Map<Object?, Object?>?> Function(
      String method,
      Map<String, Object?> args,
    );
Future<void> runNativeCampaignContract(
  NativeControlCall invoke,
  String dbUuid,
) async {
  var serial = 100;
  String request() =>
      'eeeeeeee-eeee-4eee-8eee-${(serial++).toString().padLeft(12, '0')}';
  final status = (await invoke('status', {'protocol': 1}))!;
  Map<String, Object?> args(
    Map<String, Object?> fields, {
    bool bootstrap = false,
  }) => {
    'protocol': 1,
    'requestId': request(),
    if (!bootstrap) ...{
      'ledgerEpoch': status['ledgerEpoch'],
      'processEpoch': status['processEpoch'],
    },
    ...fields,
  };
  Future<Map<Object?, Object?>> call(
    String method,
    Map<String, Object?> fields,
  ) async => (await invoke(method, args(fields)))!;
  if (status['code'] == 'Recovering') {
    final boot = (await invoke('beginBootstrap', args({}, bootstrap: true)))!;
    _expect(boot['grant'], true);
    _expect(
      (await call('bootstrapDbVerified', {
        'capability': boot['capability'],
        'dbUuid': dbUuid,
      }))['code'],
      'Ready',
    );
  } else {
    _expect(status['boundDbUuid'], dbUuid);
  }
  final h = (await call('enterOrCoalesceDriver', {'dbUuid': dbUuid}))['handle'];
  final enter = args({'handle': h});
  _expect((await invoke('enterUnit', enter))!['grant'], true);
  final replay = (await invoke('enterUnit', enter))!;
  _expect(replay['grant'], false);
  _expect(replay['replayed'], true);
  final u = (await call('reserveUnit', {
    'dbUuid': dbUuid,
    'parentHandle': h,
    'unit': 'U-R',
    'covered': true,
  }))['handle'];
  _expect((await call('enterUnit', {'handle': u}))['grant'], true);
  final w = (await call('beginWrite', {
    'handle': u,
    'dbUuid': dbUuid,
  }))['permitId'];
  _expect((await call('enterWrite', {'permitId': w}))['grant'], true);
  final stop = await call('acquireStop', {
    'ownerId': 'common-contract',
    'ttlMs': 1000,
  });
  Map<String, Object?> barrier(Map<Object?, Object?> stop) => {
    'barrierId': stop['barrierId'],
    'ownerId': 'common-contract',
    'generation': stop['generation'],
  };
  _expect((await call('drain', barrier(stop)))['code'], 'Timeout');
  _expect((await call('actualTxnEnd', {'permitId': w}))['code'], 'Closed');
  _expect((await call('drain', barrier(stop)))['code'], 'DrainedFenced');
  _expect(
    (await call('beginProtected', {
      ...barrier(stop),
      'dbUuid': dbUuid,
      'kind': 'personal_destructive',
    }))['code'],
    'Busy',
  );
  final p = (await call('beginProtected', {
    ...barrier(stop),
    'dbUuid': dbUuid,
    'kind': 'community_prepare',
  }))['permitId'];
  _expect((await call('enterProtected', {'permitId': p}))['grant'], true);
  await Future<void>.delayed(const Duration(milliseconds: 1100));
  _expect(
    (await call('acquireStop', {
      'ownerId': 'other-controller',
      'ttlMs': 30000,
    }))['code'],
    'Busy',
  );
  _expect((await call('releaseStop', barrier(stop)))['code'], 'Busy');
  _expect((await call('closeProtected', {'permitId': p}))['code'], 'Closed');
  await call('end', {'handle': u});
  await call('end', {'handle': h});
  final next = await call('acquireStop', {
    'ownerId': 'common-contract',
    'ttlMs': 30000,
  });
  _expect((next['generation'] as int) > (stop['generation'] as int), true);
  _expect((await call('drain', barrier(next)))['code'], 'Drained');
  final destructive = (await call('beginProtected', {
    ...barrier(next),
    'dbUuid': dbUuid,
    'kind': 'personal_destructive',
  }))['permitId'];
  _expect(
    (await call('enterProtected', {'permitId': destructive}))['grant'],
    true,
  );
  _expect(
    (await call('closeProtected', {'permitId': destructive}))['code'],
    'Closed',
  );
  _expect((await call('releaseStop', barrier(next)))['code'], 'Released');
  try {
    await invoke('status', {'protocol': 2});
    throw StateError('invalid protocol accepted');
  } on PlatformException catch (e) {
    _expect(e.code, 'Invalid');
  }
}
