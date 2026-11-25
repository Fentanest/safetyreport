import 'dart:async';
import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'auth_fence_fixture.dart';

class SessionStorage extends FlutterSecureStorage {
  SessionStorage(this.f);
  final FenceFixture f;
  final values = <String, String>{};
  final mutations = <String>[];
  Completer<void>? storageEntered, storageRelease;
  bool failWrite = false;
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    return values[key];
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    if (key == CommunityAuthService.sessionKey) {
      final old = values[key] == null ? null : jsonDecode(values[key]!) as Map;
      final next = jsonDecode(value!) as Map;
      final pure =
          old != null &&
          old['user_id'] == next['user_id'] &&
          old['login_instance'] == next['login_instance'] &&
          old['state'] == next['state'];
      if (!pure) {
        expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      }
      expect(f.latch, isNotNull);
      mutations.add(pure ? 'refresh' : 'identity');
      storageEntered?.complete();
      await storageRelease?.future;
      if (failWrite) throw StateError('keystore failure');
    }
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    AuthCommitFence.requireOutsideSql();
    if (key == CommunityAuthService.sessionKey) {
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      expect(f.latch, isNotNull);
      mutations.add('delete');
    }
    values.remove(key);
  }

  void seed({
    String owner = 'A',
    String login = 'A-1',
    String access = 'old',
    bool expired = false,
  }) {
    values[CommunityAuthService.sessionKey] = jsonEncode({
      'v': 1,
      'user_id': owner,
      'login_instance': login,
      'access_token': access,
      'refresh_token': 'refresh-$access',
      'expires_at': expired ? 0 : 4102444800,
      'state': 'active',
      'display_name': 'fixture',
      'connected_at': '2026-10-01T00:00:00Z',
      'kakao_id': '910001',
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late SessionStorage storage;
  late CommunityAuthService auth;
  String owner = 'B';
  bool invalid = false;
  Completer<void>? refreshEntered, refreshRelease;
  setUp(() async {
    f = FenceFixture();
    await f.open();
    storage = SessionStorage(f)..seed();
    owner = 'B';
    invalid = false;
    refreshEntered = null;
    refreshRelease = null;
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      storage: storage,
      sessionTransitions: ControllerSessionTransitions(f.controller),
      launcher: (_) async => true,
      client: MockClient((r) async {
        AuthCommitFence.requireOutsideSql();
        if (r.url.path.endsWith('/user')) {
          return http.Response(
            jsonEncode({
              'id': owner,
              'identities': [
                {'provider': 'kakao', 'id': '910001'},
              ],
              'user_metadata': {'nickname': 'fixture'},
            }),
            200,
          );
        }
        if (r.url.path.endsWith('/logout')) {
          expect(f.protection.open, 0);
          expect(f.latch, isNull);
          expect(
            (await f.fence.readAuthority())!.phase,
            anyOf(AuthPhase.loggedOut, AuthPhase.stable),
          );
          return http.Response('', 204);
        }
        if (r.url.queryParameters['grant_type'] == 'refresh_token') {
          refreshEntered?.complete();
          await refreshRelease?.future;
          if (invalid) {
            return http.Response(
              '{"error_code":"refresh_token_not_found"}',
              400,
            );
          }
        }
        return http.Response(
          jsonEncode({
            'access_token': 'new',
            'refresh_token': 'new-refresh',
            'expires_at': 4102444800,
            'user': {'id': owner},
          }),
          200,
        );
      }),
    );
  });
  tearDown(() async {
    auth.state.dispose();
    await f.close();
  });
  Future<void> candidate() async {
    await auth.startLogin();
    expect(
      await auth.handleCallbackLink(
        'com.fentanest.mysafetyreport://auth/callback?code=fixture-code',
      ),
      CommunityLinkOutcome.confirmRequired,
    );
  }

  test(
    'the new legacy tag alone cannot finish an interrupted startup',
    () async {
      await f.store.db.delete('auth_authority');
      final producer = ControllerSessionTransitions(f.controller);
      await expectLater(
        producer.apply(
          AuthSessionChange(
            AuthTransitionTarget.login('A', 'new-tag'),
            beforeLegacyBegin: () async => true,
          ),
          effect: () async {
            storage.seed(owner: 'A', login: 'new-tag');
            throw StateError('interrupted before preparation receipt');
          },
          readSession: auth.externalAuthSession,
        ),
        throwsStateError,
      );
      expect((await auth.externalAuthSession())?.loginInstance, 'new-tag');
      expect(
        await producer.recoverAtStartup(readSession: auth.externalAuthSession),
        AuthStartupRecovery.pending,
      );
      final authority = await f.fence.readAuthority();
      expect(authority?.phase, AuthPhase.transitioning);
      expect(authority?.generation, 1);
    },
  );

  test(
    'legacy startup producer refuses a stable authority even if its callback accepts',
    () async {
      final before = await f.fence.readAuthority();
      expect(before?.phase, AuthPhase.stable);
      final producer = ControllerSessionTransitions(f.controller);
      await expectLater(
        producer.apply(
          AuthSessionChange(
            AuthTransitionTarget.login('A', 'another-tag'),
            beforeLegacyBegin: () async => true,
          ),
          effect: () async => fail('changed an already-bound login'),
          readSession: auth.externalAuthSession,
        ),
        throwsA(waitCode('auth_bootstrap_conflict')),
      );
      expect((await f.fence.readAuthority())?.stamp, before?.stamp);
      expect(storage.mutations, isEmpty);
    },
  );

  test(
    'legacy startup checks the newest session while the latch is held and before SQL begin',
    () async {
      await f.store.db.delete('auth_authority');
      final producer = ControllerSessionTransitions(f.controller);
      final original = await f.store.context();
      var checked = false;
      await expectLater(
        producer.apply(
          AuthSessionChange(
            AuthTransitionTarget.login('A', 'another-tag'),
            beforeLegacyBegin: () async {
              checked = true;
              expect(f.latch, isNotNull);
              expect(await f.fence.readAuthority(), isNull);
              return false;
            },
          ),
          effect: () async => fail('wrote session after a refused check'),
          readSession: auth.externalAuthSession,
        ),
        throwsA(waitCode('auth_transition_cancelled')),
      );
      expect(checked, isTrue);
      expect(await f.store.context(), original);
      expect(await f.fence.readAuthority(), isNull);
      expect(storage.mutations, isEmpty);
    },
  );

  test(
    'A27 confirmed login tags saved with tokens after begin; logout and mode clear close first',
    () async {
      await candidate();
      expect(await auth.confirmCandidate(), isTrue);
      final session = await auth.externalAuthSession();
      expect(session!.ownerId, 'B');
      expect(session.loginInstance, isNot('A-1'));
      final row = (await f.fence.readAuthority())!;
      expect(row.generation, 2);
      expect(row.loginInstance, session.loginInstance);
      expect((await auth.disconnect()).hadSession, isTrue);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
      await auth.clearForModeChange();
      expect((await f.fence.readAuthority())!.generation, 4);
      expect(storage.mutations, ['identity', 'delete', 'delete']);
    },
  );
  test('A15 pure refresh retains tag/generation and ticket works', () async {
    storage.seed(expired: true);
    final before = (await f.fence.readAuthority())!.stamp;
    await AuthExecutionContext.run(f.native, (e) async {
      final ticket = await f.fence.captureTicket(
        readSession: auth.externalAuthSession,
        execution: e,
      );
      expect(
        (await auth.getAccessTokenResult()).status,
        CommunityTokenStatus.ok,
      );
      expect((await auth.externalAuthSession())!.loginInstance, 'A-1');
      await f.fence.withAuthWrite(
        ticket: ticket,
        action: (tx, w) => f.put(tx, 'refresh-valid'),
      );
    });
    expect((await f.fence.readAuthority())!.stamp, before);
    expect(storage.mutations, ['refresh']);
  });
  test('A15 delayed refresh cannot overwrite a newer session snapshot', () async {
    storage.seed(expired: true);
    refreshEntered = Completer<void>();
    refreshRelease = Completer<void>();
    final refresh = auth.getAccessTokenResult();
    await refreshEntered!.future;
    // Simulates recovery/corrupt external replacement; supported writers use the
    // same latch. The final raw identity/token recheck still refuses overwrite.
    storage.seed(owner: 'B', login: 'B-new', access: 'different');
    refreshRelease!.complete();
    expect((await refresh).accessToken, 'different');
    expect((await auth.externalAuthSession())!.loginInstance, 'B-new');
    expect(storage.mutations, isEmpty);
  });
  test(
    'A25 refresh reauth exits unit/latch before controller admission',
    () async {
      storage.seed(expired: true);
      invalid = true;
      await AuthExecutionContext.run(f.native, (e) async {
        await expectLater(
          auth.getAccessTokenResult(),
          throwsA(isA<AuthTransitionRequired>()),
        );
        expect(f.latch, isNull);
        expect(f.protection.enters, 0);
      });
      expect(
        (await auth.getAccessTokenResult()).status,
        CommunityTokenStatus.reauthRequired,
      );
      expect((await f.fence.readAuthority())!.phase, AuthPhase.reauthRequired);
      expect((await f.fence.readAuthority())!.generation, 2);
      expect(storage.mutations, ['identity']);
    },
  );
  test(
    'A12 failed credential write remains pending and retry never repeats effect',
    () async {
      await candidate();
      storage.failWrite = true;
      expect(await auth.confirmCandidate(), isFalse);
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      final before = storage.mutations.length;
      storage.failWrite = false;
      await expectLater(
        auth.confirmCandidate(),
        throwsA(waitCode('auth_transition_pending')),
      );
      expect(storage.mutations, hasLength(before));
      expect((await auth.externalAuthSession())!.loginInstance, 'A-1');
    },
  );
  test('A10/A27 absent default controller never deletes credentials', () async {
    final absent = CommunityAuthService(storage: storage);
    await expectLater(
      absent.clearForModeChange(),
      throwsA(waitCode('transition_provider_unavailable')),
    );
    expect(storage.values.containsKey(CommunityAuthService.sessionKey), isTrue);
    expect(storage.mutations, isEmpty);
    absent.state.dispose();
  });
  test(
    'A16 storage observer timeout preserves live native session writer',
    () async {
      await candidate();
      storage.storageEntered = Completer<void>();
      storage.storageRelease = Completer<void>();
      final login = auth.confirmCandidate();
      await storage.storageEntered!.future;
      await expectLater(
        login.timeout(Duration.zero),
        throwsA(isA<TimeoutException>()),
      );
      expect(f.latch, isNotNull);
      expect(f.protection.open, 1);
      expect(f.protection.ends, 0);
      // Expired account lease is not a storage-writer expiry. The live latch and
      // protected permit stay held, and the late finish must fail its own CAS.
      await f.store.db.update('leases', {'until': '2000-01-01T00:00:00.000Z'});
      expect(f.latch, isNotNull);
      expect(f.protection.open, 1);
      storage.storageRelease!.complete();
      await expectLater(login, throwsA(waitCode('transition_ownership_lost')));
      expect((await f.fence.readAuthority())!.phase, AuthPhase.transitioning);
      expect(f.protection.open, 0);
    },
  );
}
