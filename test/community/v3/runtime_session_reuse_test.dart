import 'dart:convert';
import 'dart:io';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../attestation_handshake_test.dart' as fixture;
import '../upload_session_cache_test.dart' as cache_fixture;

class RuntimePeer extends V3Http {
  RuntimePeer()
    : super(
        origin: 'https://example.supabase.co',
        publicKey: 'synthetic',
        client: http.Client(),
        token: ({String? rejected}) async => 'synthetic',
        current: () async => true,
      );
  int nonces = 0, sessions = 0;
  bool limited = false;
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> body) async {
    nonces++;
    return {
      'protocol': 3,
      'challenge_id': '99999999-9999-4999-8999-999999999999',
      'key_id': cache_fixture.response(DateTime.now().toUtc())['key_id'],
      'request_hash': 'A' * 43,
      'key_fingerprint': (await _keyFingerprint()),
    };
  }

  Future<String> _keyFingerprint() async {
    // The production handshake checks this against the native key.
    return keyFingerprint;
  }

  late String keyFingerprint;
  Map<String, Object?>? binding;
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> body) async {
    sessions++;
    await Future<void>.delayed(const Duration(milliseconds: 25));
    if (limited) {
      throw const V3Failure('rate_limited', retryable: true, httpStatus: 429);
    }
    final result = cache_fixture.response(DateTime.now().toUtc());
    if (binding != null) {
      result['upload_scope'] = Map<String, Object?>.from(binding!);
      result['account_id'] = binding!['account_id'];
    }
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late CommunityAuthService auth;
  late RuntimePeer api;
  late Map<String, Object?> binding;
  late fixture.Provider provider;
  int tokens = 0;
  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({
      'secureStorageV11Initialized': true,
    });
    final payload = base64Url
        .encode(
          utf8.encode(
            jsonEncode({
              'iss': 'https://example.supabase.co/auth/v1',
              'session_id': '77777777-7777-4777-8777-777777777777',
            }),
          ),
        )
        .replaceAll('=', '');
    binding = Map<String, Object?>.from(
      cache_fixture.response(DateTime.now().toUtc())['upload_scope'] as Map,
    );
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'access_token': 'synthetic.$payload.signature',
        'refresh_token': 'synthetic',
        'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
        'user_id': binding['account_id'],
        'login_instance': 'login-1',
        'display_name': 'synthetic',
        'has_email': false,
        'connected_at': '2026-11-12T00:00:00Z',
        'state': 'active',
      }),
    });
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://example.supabase.co',
        key: 'synthetic',
      ),
    );
    dir = await Directory.systemTemp.createTemp('runtime-session-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'local-1');
    await store.setMeta('db_incarnation', 'db-1');
    api = RuntimePeer();
    provider = fixture.Provider();
    api.binding = binding;
    // Hash uses the same public, canonical key format as Android.
    api.keyFingerprint = v3Hash(provider.jwk);
    tokens = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, (
          MethodCall call,
        ) async {
          switch (call.method) {
            case 'key':
              return {'public_key_jwk': provider.jwk};
            case 'deviceInfo':
              return <String, Object?>{};
            case 'token':
              tokens++;
              return 'synthetic-integrity';
            default:
              throw StateError(call.method);
          }
        });
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, null);
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<Map<String, Object?>> supply() async {
    final identity = (await auth.workLogIdentity())!;
    final runtime = V3AppRuntime.forTesting(
      auth: auth,
      identity: identity,
      client: http.Client(),
      api: api,
      store: store,
    );
    return runtime.prove('upload', context: binding, sessionBinding: binding);
  }

  test(
    'production DB lease serializes concurrent runtimes and fresh runtime instances reuse',
    () async {
      final results = await Future.wait(List.generate(8, (_) => supply()));
      expect(results.map((r) => r['session_id']).toSet(), hasLength(1));
      for (var i = 0; i < 6; i++) {
        await supply();
      }
      expect([api.nonces, tokens, api.sessions], [1, 1, 1]);
      expect(await store.leaseRow('v3-attestation'), isNull);
    },
  );
  test(
    'production first-stage wait persists across runtimes and DB binding change',
    () async {
      api.limited = true;
      await expectLater(supply(), throwsA(isA<V3Failure>()));
      await store.setMeta('db_incarnation', 'db-2');
      for (var i = 0; i < 4; i++) {
        await expectLater(
          supply(),
          throwsA(
            isA<V3Failure>().having(
              (e) => e.retryAfter.inSeconds,
              'wait',
              greaterThan(80),
            ),
          ),
        );
      }
      expect([api.nonces, tokens, api.sessions], [1, 1, 1]);
    },
  );
  test(
    'actual JWT session id plus local login instance are stable across JWT refresh',
    () async {
      final before = await auth.uploadAttestationSessionIdentity();
      expect(before, isNotNull);
      const secure = FlutterSecureStorage();
      final raw =
          jsonDecode((await secure.read(key: CommunityAuthService.sessionKey))!)
              as Map;
      final oldToken = raw['access_token'] as String;
      raw['access_token'] = oldToken.replaceFirst('signature', 'new-signature');
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(raw),
      );
      expect(await auth.uploadAttestationSessionIdentity(), before);
      raw['login_instance'] = 'login-2';
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(raw),
      );
      expect(await auth.uploadAttestationSessionIdentity(), isNot(before));
    },
  );
  test(
    'actual key, complete binding and DB identity changes require fresh sessions',
    () async {
      await supply();
      var expected = 1;
      for (final field in [
        'dataset_key',
        'connection_id',
        'consent_grant_id',
        'consent_epoch',
        'writer_epoch',
        'policy_version',
      ]) {
        binding[field] = switch (field) {
          'dataset_key' => 'b' * 64,
          'connection_id' => '88888888-8888-4888-8888-888888888888',
          'consent_grant_id' => '99999999-9999-4999-8999-999999999999',
          'consent_epoch' => 4,
          'writer_epoch' => 8,
          _ => 'new-policy',
        };
        await supply();
        expect(api.sessions, ++expected, reason: field);
      }
      provider.jwk['x'] = 'C' * 43;
      api.keyFingerprint = v3Hash(provider.jwk);
      await supply();
      expect(api.sessions, ++expected);
      await store.setMeta('local_dataset_id', 'local-2');
      await supply();
      expect(api.sessions, ++expected);
      await store.setMeta('db_incarnation', 'db-2');
      await supply();
      expect(api.sessions, ++expected);
      const secure = FlutterSecureStorage();
      final raw =
          jsonDecode((await secure.read(key: CommunityAuthService.sessionKey))!)
              as Map;
      final payload = base64Url
          .encode(
            utf8.encode(
              jsonEncode({
                'session_id': '88888888-8888-4888-8888-888888888888',
                'iss': 'https://example.supabase.co/auth/v1',
              }),
            ),
          )
          .replaceAll('=', '');
      raw['access_token'] = 'synthetic.$payload.signature';
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(raw),
      );
      await supply();
      expect(api.sessions, ++expected);
      raw['user_id'] = '99999999-9999-4999-8999-999999999999';
      binding['account_id'] = raw['user_id'];
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode(raw),
      );
      await supply();
      expect(api.sessions, ++expected);
    },
  );
}
