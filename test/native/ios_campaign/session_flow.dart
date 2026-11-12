import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import '../../community/auth/auth_fence_fixture.dart';
import '../../support/native_campaign_contract.dart';

// Launched by the S2B host runner after compiling the production Swift backend.
// No substitute control grants or fake transition adapter are installed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'iOS native protection and writer fence commit, refresh, switch and logout',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final dir = await Directory.systemTemp.createTemp('s2-native-flow-');
      final process = await Process.start('.agent-runs/ios-s2b/campaign-host', [
        dir.path,
        'live',
      ]);
      final lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      Future<Map<String, dynamic>> rawRpc(Map<String, Object?> command) async {
        process.stdin.writeln(jsonEncode(command));
        await process.stdin.flush();
        if (!await lines.moveNext()) {
          throw StateError('native backend exited');
        }
        final r = jsonDecode(lines.current) as Map<String, dynamic>;
        if (r['error'] case final String code) {
          throw PlatformException(code: code);
        }
        return r;
      }

      Future<void> pending = Future.value();
      Future<Map<String, dynamic>> rpc(Map<String, Object?> command) {
        final result = pending.then((_) => rawRpc(command));
        pending = result.then<void>((_) {}, onError: (Object _) {});
        return result;
      }

      final fixture = FenceFixture();
      await fixture.open(seed: false);
      await fixture.store.setMeta(
        'db_incarnation',
        '22222222-2222-4222-8222-222222222222',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
        call,
      ) async {
        final a = (call.arguments as Map).cast<String, Object?>();
        final r = await rpc({
          'op': call.method == 'authLockSessionAcquire'
              ? 'latchAcquire'
              : 'latchRelease',
          'id': a['lease_id'],
        });
        return r['acquired'];
      });
      OwnershipBroker.resetEngineForTest();
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = (method, args) => rpc({
        'method': method,
        'args': args,
        'engine': '11111111-1111-4111-8111-111111111111',
      });
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      registerM1fAuthProduct(openStore: () async => fixture.store);
      final secure = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(secure);
      SharedPreferences.setMockInitialValues({});
      var account = 'account-a', serial = 0;
      final client = MockClient((r) async {
        if (r.url.path == '/auth/v1/token') {
          serial++;
          return http.Response(
            jsonEncode({
              'access_token': 'synthetic-$serial',
              'refresh_token': 'synthetic-refresh-$serial',
              'expires_in': 3600,
              'expires_at':
                  DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600,
              'token_type': 'bearer',
              'user': {'id': account},
            }),
            200,
          );
        }
        if (r.url.path == '/auth/v1/user') {
          return http.Response(
            jsonEncode({
              'id': account,
              'user_metadata': {'nickname': 'synthetic'},
              'identities': [
                {
                  'provider': 'kakao',
                  'id': account,
                  'identity_data': {'provider_id': account},
                },
              ],
            }),
            200,
          );
        }
        if (r.url.path == '/auth/v1/logout') return http.Response('', 204);
        throw StateError('unexpected fixture URL');
      });
      final service = CommunityAuthService(
        config: CommunityAuthConfig.validate(
          url: 'https://auth.example.test',
          key: 'sb_publishable_test',
        ),
        client: client,
        storage: const FlutterSecureStorage(),
        launcher: (_) async => true,
      );
      try {
        await runNativeCampaignContract(
          CampaignSliceWiring.invoker!,
          '22222222-2222-4222-8222-222222222222',
        );
        await AuthProductLifecycle.ensureInstalled();
        Future<void> login(String code) async {
          expect(await service.startLogin(), CommunityStartOutcome.launched);
          expect(
            await service.handleCallbackLink(
              'com.fentanest.mysafetyreport://auth/callback?code=$code',
            ),
            CommunityLinkOutcome.confirmRequired,
          );
          expect(await service.confirmCandidate(), isTrue);
        }

        await login('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa');
        expect(
          jsonDecode(secure[CommunityAuthService.sessionKey]!)['user_id'],
          'account-a',
        );
        await service.getAccessTokenResult(rejected: 'synthetic-1');
        expect(
          jsonDecode(secure[CommunityAuthService.sessionKey]!)['access_token'],
          'synthetic-2',
        );
        account = 'account-b';
        await login('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');
        expect(
          jsonDecode(secure[CommunityAuthService.sessionKey]!)['user_id'],
          'account-b',
        );
        await service.disconnect();
        expect(secure[CommunityAuthService.sessionKey], isNull);
        final auth = await fixture.store.db.query('auth_authority');
        expect(auth.single['phase'], 'logged_out');
      } finally {
        client.close();
        messenger.setMockMethodCallHandler(
          AuthSessionWriterLatch.channel,
          null,
        );
        CampaignSliceWiring.enabled = false;
        CampaignSliceWiring.invoker = null;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        await fixture.close();
        await process.stdin.close();
        await process.exitCode;
        await lines.cancel();
        await dir.delete(recursive: true);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
