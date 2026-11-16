import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'auth_fence_fixture.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  @override
  Future<T> withUnit<T>(
    String dbUuid,
    Future<T> Function(AuthExecutionContext) body,
  ) => AuthExecutionContext.run(port, body);
}

class _ReadFailure extends FlutterSecureStorage {
  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => throw StateError('storage offline');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  final storage = const FlutterSecureStorage();
  setUp(() async {
    f = FenceFixture();
    await f.open();
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({
      'appMode': 'standalone',
      'baseUrl': 'fixture',
    });
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.productBootstrap = null;
  });
  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthCommitFenceBindings.productBootstrap = null;
    await f.close();
  });
  Future<void> save(String owner, String tag) => storage.write(
    key: CommunityAuthService.sessionKey,
    value: jsonEncode({
      'user_id': owner,
      'login_instance': tag,
      'access_token': 'token',
      'refresh_token': 'refresh',
      'expires_at': 4102444800,
      'state': 'active',
      'connected_at': '2026-10-01T00:00:00Z',
    }),
  );
  CommunityAuthService service({http.Client? client}) => CommunityAuthService(
    storage: storage,
    client: client ?? MockClient((_) async => http.Response('', 204)),
    config: CommunityAuthConfig.validate(
      url: 'https://proj.supabase.test',
      key: 'sb_publishable_test',
    ),
  );
  void register() =>
      AuthCommitFenceBindings.productBootstrap = () async =>
          AuthProductResources(
            store: f.store,
            dbUuid: 'db-1',
            protection: f.protection,
            businessUnits: _Units(f.native),
          );
  test(
    'P2-1 read failure cannot become empty cleanup; empty full reset deletes nothing',
    () async {
      final unavailable = CommunityAuthService(storage: _ReadFailure());
      await expectLater(
        unavailable.clearForModeChange(),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(
        (await SharedPreferences.getInstance()).getString('baseUrl'),
        'fixture',
      );
      var resets = 0;
      await SecureStorageMigration.resetForReauthentication(
        isAndroid: true,
        clearAndroidStorage: () async {
          resets++;
          return true;
        },
      );
      expect(resets, 0);
      expect(await f.fence.readAuthority(), isNotNull);
    },
  );
  for (final raw in ['', 'corrupt', '{"state":"reauth_required"}']) {
    test(
      'P2-1 non-null credential $raw never takes empty cleanup bypass',
      () async {
        await storage.write(key: CommunityAuthService.sessionKey, value: raw);
        final p = ReportProvider();
        await expectLater(
          p.resetConfig(),
          throwsA(waitCode('transition_provider_unavailable')),
        );
        expect(
          (await SharedPreferences.getInstance()).getString('baseUrl'),
          'fixture',
        );
        expect(await storage.read(key: CommunityAuthService.sessionKey), raw);
        p.dispose();
      },
    );
  }
  for (final field in [
    'state',
    'dataset_key',
    'contributor_fingerprint',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'local_dataset_id',
  ]) {
    test(
      'P2-4 identity/state $field change rejects the same old ticket',
      () async {
        await f.store.setContext({
          'dataset_key': 'dataset',
          'contributor_fingerprint': 'fp',
          'connection_id': 'c',
          'consent_grant_id': 'g',
          'writer_epoch': 1,
        });
        await AuthExecutionContext.run(f.native, (execution) async {
          final ticket = await f.ticket(execution);
          if (field == 'local_dataset_id') {
            await f.store.setMeta(field, 'different');
          } else {
            await f.store.db.update('context', {
              field: field == 'state'
                  ? 'inactive'
                  : field == 'writer_epoch'
                  ? 2
                  : 'different',
            });
          }
          await expectLater(
            f.fence.withAuthWrite(
              ticket: ticket,
              action: (tx, w) => f.put(tx, 'bad'),
            ),
            throwsA(waitCode('scope_changed')),
          );
        });
        expect(await f.keys, isEmpty);
      },
    );
  }
  for (final field in [
    'verified_at',
    'inactive_reason',
    'policy_version',
    'consent_text_sha256',
    'source_app',
    'source_mode',
  ]) {
    test(
      'P2-4 diagnostic/policy $field is not common binding identity',
      () async {
        await f.store.setContext({
          'dataset_key': 'dataset',
          'contributor_fingerprint': 'fp',
          'connection_id': 'c',
          'consent_grant_id': 'g',
          'writer_epoch': 1,
        });
        await AuthExecutionContext.run(f.native, (execution) async {
          final ticket = await f.ticket(execution);
          await f.store.db.update('context', {field: 'refreshed'});
          await f.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, w) => f.put(tx, 'valid'),
          );
        });
        expect(await f.keys, ['valid']);
      },
    );
  }
  for (final failure in [
    const FormatException('typed'),
    const V3Failure('typed', retryable: false),
    StateError('typed'),
    const AuthFenceWait('typed'),
  ]) {
    test(
      'P2-3 preparation preserves ${failure.runtimeType} and rolls back',
      () async {
        await f.controller.run(
          await f.controller.prepare(AuthTransitionTarget.logout()),
          readSession: f.readSession,
          effect: (cap) async {
            await expectLater(
              cap.writeSql<void>((tx) async {
                await f.put(tx, 'partial');
                throw failure;
              }),
              throwsA(same(failure)),
            );
            f.session = null;
          },
        );
        expect(await f.keys, isEmpty);
      },
    );
  }
  test(
    'P2-3 actual SQLite fault is StorageWait; after-rule denial is original typed error',
    () async {
      await AuthExecutionContext.run(f.native, (e) async {
        final ticket = await f.ticket(e);
        await expectLater(
          f.fence.withAuthWrite<void>(
            ticket: ticket,
            action: (tx, w) async {
              await f.put(tx, 'partial');
              await tx.execute('INSERT INTO missing_table(value) VALUES(1)');
            },
          ),
          throwsA(isA<AuthStorageWait>()),
        );
        const typed = V3Failure('after-denied', retryable: false);
        await expectLater(
          f.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, w) => f.put(tx, 'partial'),
            rules: AuthWriteRules(
              after: (tx, w) async {
                throw typed;
              },
            ),
          ),
          throwsA(same(typed)),
        );
      });
      expect(await f.keys, isEmpty);
      expect(f.native.end, 2);
    },
  );
  test(
    'P2-3 after-rule cannot change auth then commit under old ticket',
    () async {
      await AuthExecutionContext.run(f.native, (e) async {
        final ticket = await f.ticket(e);
        await expectLater(
          f.fence.withAuthWrite(
            ticket: ticket,
            action: (tx, w) => f.put(tx, 'partial'),
            rules: AuthWriteRules(
              after: (tx, w) async {
                await tx.update('auth_authority', {'auth_generation': 2});
              },
            ),
          ),
          throwsA(waitCode('stale_auth')),
        );
      });
      expect(await f.keys, isEmpty);
      expect((await f.fence.readAuthority())!.generation, 1);
    },
  );
  test(
    'P2-2 service startup installs actual registered product resources',
    () async {
      await save('A', 'A-1');
      register();
      final auth = service();
      await auth.load();
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect(AuthCommitFenceBindings.businessUnits, isA<_Units>());
      expect((await f.fence.readAuthority())!.generation, 1);
      expect(f.protection.enters, 0); // Installing is not an auth/native grant.
    },
  );
  test('P2-2 product bootstrap cannot replace the canonical DB UUID', () async {
    AuthCommitFenceBindings.productBootstrap = () async => AuthProductResources(
      store: f.store,
      dbUuid: 'other',
      protection: f.protection,
      businessUnits: _Units(f.native),
    );
    final auth = service();
    await auth.load();
    // No Kakao session is stored here, so the failed install leaves the
    // ordinary signed-out view (FIRST-RUN-FINDINGS 2: a waiting install guards
    // a stored credential; with a session stored, startup stays `preparing` —
    // auth_startup_wait_test / auth_startup_no_session_test).
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    // Startup does not block the UI; the installation boundary still rejects the
    // wrong canonical DB and can be retried without weakening that check.
    await expectLater(
      AuthProductLifecycle.ensureInstalled(),
      throwsA(waitCode('db_replaced')),
    );
    auth.state.dispose();
    expect(AuthCommitFenceBindings.sessionTransitions, isNull);
    expect(AuthCommitFenceBindings.businessUnits, isNull);
  });
  test(
    'P2-2 prepared commit followed by finish failure is recovered on real service startup',
    () async {
      await save('A', 'A-1');
      final auth = service();
      register();
      await auth.load();
      final producer = AuthCommitFenceBindings.sessionTransitions!;
      await f.store.db.execute(
        "CREATE TRIGGER fail_finish BEFORE UPDATE ON auth_authority WHEN NEW.phase!='transitioning' BEGIN SELECT RAISE(ABORT,'finish failure'); END",
      );
      var effects = 0;
      await expectLater(
        producer.apply(
          AuthSessionChange(AuthTransitionTarget.login('B', 'B-1')),
          effect: () async {
            effects++;
            await save('B', 'B-1');
          },
          readSession: auth.externalAuthSession,
        ),
        throwsA(isA<AuthStorageWait>()),
      );
      final pending = (await f.fence.readAuthority())!;
      expect(pending.phase, AuthPhase.transitioning);
      expect(
        await f.store.db.query('auth_transition_preparation'),
        hasLength(1),
      );
      await f.store.db.execute('DROP TRIGGER fail_finish');
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      await service().load();
      final after = (await f.fence.readAuthority())!;
      expect(after.phase, AuthPhase.stable);
      expect(after.generation, pending.generation);
      expect(after.ownerId, 'B');
      expect(effects, 1);
      await service().load();
      expect((await f.fence.readAuthority())!.generation, after.generation);
    },
  );
  test(
    'P2-2 session alone or forged preparation cannot automatically reopen pending',
    () async {
      await save('A', 'A-1');
      register();
      final auth = service();
      await auth.load();
      await expectLater(
        AuthCommitFenceBindings.sessionTransitions!.apply(
          AuthSessionChange(AuthTransitionTarget.login('B', 'B-1')),
          effect: () async {
            await save('B', 'B-1');
            throw StateError('crash');
          },
          readSession: auth.externalAuthSession,
        ),
        throwsStateError,
      );
      final before = (await f.fence.readAuthority())!.stamp;
      await auth.load();
      expect((await f.fence.readAuthority())!.stamp, before);
      expect(auth.state.value.phase, CommunityAccountPhase.reauthRequired);
      await auth.disconnect();
      expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
    },
  );
  for (final platform in [TargetPlatform.macOS, TargetPlatform.linux]) {
    test(
      'P3-1 $platform explicitly unsupported; no MethodChannel/credential effect',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        await expectLater(
          AuthSessionWriterLatch().run(() async {
            fail('unsupported writer');
          }),
          throwsA(waitCode('session_latch_unsupported_platform')),
        );
        expect(f.latchAcquire, 0);
      },
    );
  }
  test(
    'P3-2 remote logout holds no admission/latch/protection; late reply preserves fresh login',
    () async {
      await save('A', 'A-1');
      register();
      final entered = Completer<void>(), release = Completer<void>();
      final auth = service(
        client: MockClient((r) async {
          expect(r.url.path, '/auth/v1/logout');
          AuthCommitFence.requireOutsideSql();
          expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
          expect(f.protection.open, 0);
          expect(f.latch, isNull);
          expect(SyncOperationAdmission.hasOwner, isFalse);
          entered.complete();
          await release.future;
          return http.Response('', 204);
        }),
      );
      await auth.load();
      final logout = auth.disconnect();
      await entered.future;
      await AuthCommitFenceBindings.sessionTransitions!.apply(
        AuthSessionChange(
          AuthTransitionTarget.login('B', 'B-new'),
          explicitRecovery: true,
        ),
        effect: () => save('B', 'B-new'),
        readSession: auth.externalAuthSession,
      );
      release.complete();
      expect((await logout).serverLogoutConfirmed, isTrue);
      expect((await auth.externalAuthSession())!.loginInstance, 'B-new');
      expect((await f.fence.readAuthority())!.ownerId, 'B');
    },
  );
}
