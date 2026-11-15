// Reconstructed from reviews/authfence-f1a38c18.md (review scratch was deleted).
// Keep this file byte-for-byte fixed for forward/reverse verification.
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  setUp(() async {
    f = FenceFixture();
    await f.open();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    AuthCommitFenceBindings.sessionTransitions = null;
    SharedPreferences.setMockInitialValues({
      'appMode': 'server',
      'baseUrl': 'http://fixture',
      'apiKey': 'fixture',
    });
    FlutterSecureStorage.setMockInitialValues({});
  });
  tearDown(() async {
    AuthCommitFenceBindings.sessionTransitions = null;
    await f.close();
  });
  test(
    'review P2-1 provider absent and no credential still resets Client settings',
    () async {
      await f.store.db.delete('auth_authority');
      final provider = ReportProvider();
      try {
        await provider.resetConfig();
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.containsKey('baseUrl'), isFalse);
        expect(prefs.containsKey('apiKey'), isFalse);
        expect(
          await const FlutterSecureStorage().read(
            key: CommunityAuthService.sessionKey,
          ),
          isNull,
        );
        expect(await f.fence.readAuthority(), isNull);
      } finally {
        provider.dispose();
      }
    },
  );
  for (final phase in ['action', 'before', 'after']) {
    test('review P2-3 preserves consumer typed failure in $phase', () async {
      final failure = phase == 'action'
          ? const FormatException('consumer-typed-failure')
          : const V3Failure('context_mismatch', retryable: false);
      await AuthExecutionContext.run(f.native, (execution) async {
        final ticket = await f.ticket(execution);
        Future<void> failRule(dynamic tx, AuthWriteContext w) async {
          await f.put(tx, 'partial');
          throw failure;
        }

        await expectLater(
          f.fence.withAuthWrite<void>(
            ticket: ticket,
            rules: AuthWriteRules(
              before: phase == 'before' ? failRule : null,
              after: phase == 'after' ? failRule : null,
            ),
            action: (tx, w) async {
              await f.put(tx, 'body');
              if (phase == 'action') throw failure;
            },
          ),
          throwsA(same(failure)),
        );
      });
      expect(await f.keys, isEmpty);
      expect(f.native.end, 1);
    });
  }
  test(
    'review P2-4 same binding revalidation keeps captured ticket valid',
    () async {
      final context = <String, Object?>{
        'dataset_key': 'a' * 64,
        'contributor_fingerprint': 'fp',
        'connection_id': 'connection',
        'consent_grant_id': 'grant',
        'writer_epoch': 1,
        'policy_version': 'v1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      };
      await f.store.setContext(context);
      await AuthExecutionContext.run(f.native, (execution) async {
        final ticket = await f.ticket(execution);
        await f.store.setContext(context);
        await f.store.db.update('context', {
          'verified_at': '2099-01-01T00:00:00Z',
          'inactive_reason': 'refresh diagnostic',
        });
        await f.fence.withAuthWrite<void>(
          ticket: ticket,
          action: (tx, w) => f.put(tx, 'valid'),
        );
      });
      expect(await f.keys, ['valid']);
    },
  );
  test(
    'review P2-2 crash then service startup allows explicitly confirmed fresh login',
    () async {
      final storage = const FlutterSecureStorage();
      Future<void> save(String owner, String tag) => storage.write(
        key: CommunityAuthService.sessionKey,
        value: jsonEncode({
          'v': 1,
          'user_id': owner,
          'login_instance': tag,
          'access_token': 'old',
          'refresh_token': 'old-refresh',
          'expires_at': 4102444800,
          'state': 'active',
          'connected_at': '2026-10-01T00:00:00Z',
        }),
      );
      await save('A', 'A-1');
      final oldProducer = ControllerSessionTransitions(f.controller);
      await expectLater(
        oldProducer.apply(
          AuthSessionChange(AuthTransitionTarget.login('B', 'B-crash')),
          effect: () async {
            await save('B', 'B-crash');
            throw StateError('crash before completion');
          },
          readSession: () async => const ExternalAuthSession(
            ownerId: 'B',
            loginInstance: 'B-crash',
            usable: true,
          ),
        ),
        throwsStateError,
      );
      final path = f.store.path;
      await CommunityStore.closeForTest(path);
      f.store = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path,
        factory: databaseFactoryFfi,
      );
      f.fence = AuthCommitFence(store: f.store, dbUuid: 'db-1');
      f.controller = AuthTransitionController(
        fence: f.fence,
        protection: f.protection,
      );
      AuthCommitFenceBindings.sessionTransitions = ControllerSessionTransitions(
        f.controller,
      );
      final service = CommunityAuthService(
        storage: storage,
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
        launcher: (_) async => true,
        client: MockClient((r) async {
          if (r.url.path.endsWith('/user')) {
            return http.Response(
              '{"id":"C","user_metadata":{"nickname":"fixture"},"identities":[{"provider":"kakao","id":"910001"}]}',
              200,
            );
          }
          if (r.url.path.endsWith('/logout')) return http.Response('', 204);
          return http.Response(
            '{"access_token":"new","refresh_token":"new-refresh","expires_at":4102444800,"user":{"id":"C"}}',
            200,
          );
        }),
      );
      await service.load();
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      await service.startLogin();
      expect(
        await service.handleCallbackLink(
          'com.fentanest.mysafetyreport://auth/callback?code=review-fresh-login',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      expect(await service.confirmCandidate(), isTrue);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect((await f.fence.readAuthority())!.ownerId, 'C');
      expect((await service.externalAuthSession())!.ownerId, 'C');
    },
  );
}
