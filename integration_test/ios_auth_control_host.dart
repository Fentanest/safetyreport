import 'package:safetyreport/services/official_portal_auth_transport.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
// XCTest and external boundary harness only. Not imported by the product app.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'package:ffi/ffi.dart';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/app_storage_scope.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import '../test/support/native_campaign_contract.dart';
import 'ios_auth_keychain_test.dart' show verifyIosKeychainLifecycle;

const _control = MethodChannel(campaignControlChannelName);
const _session = AuthSessionWriterLatch.channel;
// Same native launch-variable path as the S1 external-kill fixture. iOS's
// dart:io environment map omits host-injected variables. Test entrypoint only.
String? _boundaryMode() {
  final getenv = DynamicLibrary.process()
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Utf8>),
        Pointer<Utf8> Function(Pointer<Utf8>)
      >('getenv');
  final key = 'S2_KILL_BOUNDARY'.toNativeUtf8();
  try {
    final value = getenv(key);
    return value == nullptr ? null : value.toDartString();
  } finally {
    malloc.free(key);
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Text('IOS-S2 native contract host')),
    ),
  );
  final mode = _boundaryMode();
  if (mode != null) await _boundary(mode);
}

@pragma('vm:entry-point')
void iosAuthEngineMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  const host = MethodChannel('sr.auth.engine-test');
  Completer<void>? writerGate;
  Future<void>? writer;
  host.setMethodCallHandler((call) async {
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? {};
    switch (call.method) {
      case 'control':
        return _control.invokeMethod<Object?>(
          a['method']! as String,
          a['args'],
        );
      case 'latchAcquire':
        return _session.invokeMethod<bool>('authLockSessionAcquire', {
          'lease_id': a['id'],
        });
      case 'latchRelease':
        return _session.invokeMethod<Object?>('authLockSessionRelease', {
          'lease_id': a['id'],
        });
      case 'holdWriter':
        final started = Completer<void>(), gate = Completer<void>();
        writerGate = gate;
        writer = AuthSessionWriterLatch().run(() async {
          const storage = FlutterSecureStorage(
            iOptions: appIosSecureStorageOptions,
          );
          await storage.write(
            key: 'ios_s2_actual_callback_probe',
            value: 'synthetic',
          );
          started.complete();
          await gate.future;
          await storage.delete(key: 'ios_s2_actual_callback_probe');
        });
        unawaited(
          writer!.catchError((Object error, StackTrace stack) {
            if (!started.isCompleted) {
              started.completeError(error, stack);
            }
          }),
        );
        await started.future;
        return true;
      case 'releaseWriter':
        writerGate!.complete();
        await writer;
        return true;
      case 'cleanupWriterProbe':
        const storage = FlutterSecureStorage(
          iOptions: appIosSecureStorageOptions,
        );
        await storage.delete(key: 'ios_s2_actual_callback_probe');
        return true;
      case 'contract':
        await runNativeCampaignContract(
          (method, args) =>
              _control.invokeMapMethod<Object?, Object?>(method, args),
          '22222222-2222-4222-8222-222222222222',
        );
        return true;
      case 'connectionUnavailable':
        try {
          await OfficialIosTransport.prepare();
          return 'unexpected_connection';
        } on OfficialIosTransportException catch (error) {
          return error.code;
        }
      case 'deleteAllCredentials':
        const storage = FlutterSecureStorage(
          iOptions: appIosSecureStorageOptions,
        );
        await storage.deleteAll();
        return true;
      case 'portalCookieFixture':
        final transport = IosOfficialPortalAuthTransport();
        try {
          final reply = await transport.get(
            Uri.parse('https://127.0.0.1:18443/cookies'),
            {'User-Agent': 'WKWebView-fixture', 'Cookie': 'WMONID=selected'},
          );
          return {
            'names': reply.cookies.map((c) => c.name).toList(),
            'access_fresh': reply.cookies.any(
              (c) => c.name == 'safepeople.accessToken' && c.value == 'fresh',
            ),
            'refresh_deleted': reply.cookies.any(
              (c) => c.name == 'safepeople.refreshToken' && c.maxAge == 0,
            ),
          };
        } finally {
          await transport.closeAndWait();
        }
      case 'keychain':
        await verifyIosKeychainLifecycle();
        return true;
      default:
        throw UnsupportedError(call.method);
    }
  });
  await host.invokeMethod<void>('ready');
}

Future<void> _boundary(String mode) async {
  final dir = await getApplicationSupportDirectory();
  final marker = File('${dir.path}/s2-boundary.json');
  final status = (await _control.invokeMapMethod<String, Object?>('status', {
    'protocol': 1,
  }))!;
  var sequence = 1;
  String id() =>
      '00000000-0000-4000-8000-${(sequence++).toString().padLeft(12, '0')}';
  Future<Map<String, Object?>> call(
    String method,
    Map<String, Object?> a,
  ) async => (await _control.invokeMapMethod<String, Object?>(method, {
    'protocol': 1,
    'requestId': id(),
    if (method != 'beginBootstrap') ...{
      'ledgerEpoch': status['ledgerEpoch'],
      'processEpoch': status['processEpoch'],
    },
    ...a,
  }))!;
  if (mode == 'recover') {
    final acquired = await _session.invokeMethod<bool>(
      'authLockSessionAcquire',
      {'lease_id': '33333333-3333-4333-8333-333333333333'},
    );
    if (acquired != true) {
      throw StateError('process death did not release writer');
    }
    await _session.invokeMethod<void>('authLockSessionRelease', {
      'lease_id': '33333333-3333-4333-8333-333333333333',
    });
    await marker.writeAsString(jsonEncode({'mode': mode, 'status': status}));
    return;
  }
  if (mode == 'latch') {
    final acquired = await _session.invokeMethod<bool>(
      'authLockSessionAcquire',
      {'lease_id': '11111111-1111-4111-8111-111111111111'},
    );
    if (acquired != true) throw StateError('latch unavailable');
  } else {
    if (status['code'] == 'Recovering') {
      final b = await call('beginBootstrap', {});
      await call('bootstrapDbVerified', {
        'capability': b['capability'],
        'dbUuid': '22222222-2222-4222-8222-222222222222',
      });
    }
    final b = await call('acquireStop', {
      'ownerId': 'external-boundary',
      'ttlMs': 30000,
    });
    final p = await call('beginProtected', {
      'barrierId': b['barrierId'],
      'ownerId': 'external-boundary',
      'generation': b['generation'],
      'dbUuid': '22222222-2222-4222-8222-222222222222',
      'kind': 'personal_destructive',
    });
    if (mode == 'protected') {
      final r = await call('enterProtected', {'permitId': p['permitId']});
      if (r['grant'] != true) throw StateError('protection unavailable');
    }
  }
  await marker.writeAsString(
    jsonEncode({
      'mode': mode,
      'held': true,
      'processEpoch': status['processEpoch'],
    }),
  );
  await Completer<void>().future;
}
