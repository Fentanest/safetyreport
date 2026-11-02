import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:safetyreport/services/community_session_fence.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'upload_test.dart' as fixture;
import 'package:http/testing.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/legacy_outbox.dart';
import 'package:safetyreport/community/v3/product_authority.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_identity_transition.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';

class _Storage extends FlutterSecureStorage {
  final values = <String, String>{};
  int reads = 0, writes = 0;
  bool inTransaction = false, failWrite = false;
  Completer<void>? entered, release;
  void outside() {
    if (inTransaction) throw StateError('secure storage inside SQLite');
  }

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
    outside();
    reads++;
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
    outside();
    writes++;
    if (failWrite) throw StateError('synthetic storage failure');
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
    outside();
    writes++;
    entered?.complete();
    entered = null;
    if (release != null) await release!.future;
    if (failWrite) throw StateError('synthetic delete failure');
    values.remove(key);
  }
}

Future<void> _otherAdmission((String, SendPort) args) async {
  final store = await CommunityStore.open(
    path: args.$1,
    factory: databaseFactoryFfi,
  );
  final acquired = await store.acquireLease(
    'personal_sync',
    'other-engine',
    const Duration(minutes: 5),
  );
  args.$2.send(acquired);
  await CommunityStore.closeForTest(args.$1);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const owner = '33333333-3333-4333-8333-333333333333';
  final dataset = 'a' * 64;
  final fingerprint = sha256
      .convert(utf8.encode('sr-community-account|v1|$owner'))
      .toString()
      .substring(0, 32);
  final binding = <String, Object?>{
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'writer_epoch': 7,
  };
  late Directory dir;
  late CommunityStore store;
  late _Storage storage;
  late CommunityAuthService auth;
  late UploadRunSnapshot snapshot;
  late ({String owner, String loginEpoch}) identity;
  late CommunityIdentityTransition transitions;
  int httpCalls = 0;
  String? heldSession;
  Map<String, Object?> session({
    String user = owner,
    String at = '2026-10-01T00:00:00Z',
  }) => {
    'v': 1,
    'access_token': 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at':
        DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
        1000,
    'user_id': user,
    'display_name': 'synthetic',
    'has_email': false,
    'connected_at': at,
    'state': 'active',
    'kakao_id': '910001',
  };
  Future<void> openStore() async {
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    transitions = CommunityIdentityTransition(openStore: () async => store);
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      storage: storage,
      identityTransitions: transitions,
      refreshLock: (body) => body(),
      client: MockClient((request) {
        httpCalls++;
        throw StateError('HTTP forbidden');
      }),
    );
    identity = (await auth.readAuthorityIdentity())!;
    snapshot = await resolveUploadRunSnapshot(
      store: store,
      context: (await store.activeContext())!,
      owner: owner,
    );
  }

  Future<T> run<T>(Future<T> Function(LegacyProductAuthority) body) =>
      LegacyProductAuthority.run(
        store: store,
        auth: auth,
        snapshot: snapshot,
        identity: identity,
        body: body,
      );
  setUp(() async {
    heldSession = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunitySessionFence.channel, (call) async {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            if (heldSession != null && heldSession != id) return false;
            heldSession = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            if (heldSession == id) heldSession = null;
            return null;
          }
          throw MissingPluginException();
        });
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('m3b-authority-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({'app_mode': 'standalone'});
    storage = _Storage();
    storage.values[CommunityAuthService.sessionKey] = jsonEncode(session());
    httpCalls = 0;
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setMeta('local_dataset_id', 'local');
    await store.setContext({
      'contributor_fingerprint': fingerprint,
      'dataset_key': dataset,
      ...binding,
      'policy_version': 'policy',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await openStore();
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunitySessionFence.channel, null);
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  test('authority_has_no_secure_or_http_io_inside_disposition_tx', () async {
    await run((authority) async {
      final reads = storage.reads;
      await store.transaction((tx) async {
        storage.inTransaction = true;
        try {
          expect(await authority.current(tx), true);
          await store.setMeta('synthetic_disposition', 'committed', tx);
          expect(await authority.current(tx), true);
        } finally {
          storage.inTransaction = false;
        }
      });
      expect(storage.reads, reads);
      expect(httpCalls, 0);
    });
  });

  test(
    'authority_auth_before_disposition: pending and new epoch reject old identity',
    () async {
      storage.entered = Completer();
      storage.release = Completer();
      final entered = storage.entered!.future;
      final clearing = auth.clearForModeChange();
      await entered;
      expect(
        await store.meta(CommunityIdentityTransition.pendingKey),
        isNotNull,
      );
      // A different zone cannot reuse the auth mutation's admission.
      await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
      storage.release!.complete();
      await clearing;
      await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
      expect(await store.meta('synthetic_disposition'), isNull);
    },
  );

  test(
    'authority_disposition_before_auth: new mutation waits and old callback expires',
    () async {
      final inside = Completer<void>(), release = Completer<void>();
      final operation = run((authority) async {
        await store.transaction((tx) async {
          expect(await authority.current(tx), true);
          await store.setMeta('synthetic_disposition', 'old-owner', tx);
        });
        inside.complete();
        await release.future;
        return authority;
      });
      await inside.future;
      await expectLater(
        auth.clearForModeChange(),
        throwsA(isA<IdentityTransitionFailure>()),
      );
      expect(storage.values[CommunityAuthService.sessionKey], isNotNull);
      release.complete();
      final old = await operation;
      expect(await old.current(store.db), false);
      await auth.clearForModeChange();
      expect(await store.meta('synthetic_disposition'), 'old-owner');
      expect(await store.meta(CommunityIdentityTransition.pendingKey), isNull);
    },
  );

  test(
    'authority_account_change_race: shared admission and same sync zone',
    () async {
      await SyncOperationAdmission.run(
        () async {
          await run((authority) async {
            expect(await authority.current(store.db), true);
          });
          final result = await SyncOperationAdmission.runAccountChange(
            (_) async => true,
            false,
            refreshScope: () async {},
            checkMemory: () {},
            openStore: () async => store,
          );
          expect(result, false);
        },
        null,
        openStore: () async => store,
      );
      final inside = Completer<void>(), release = Completer<void>();
      final change = SyncOperationAdmission.runAccountChange(
        (_) async {
          inside.complete();
          await release.future;
          return true;
        },
        false,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => store,
      );
      await inside.future;
      await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
      release.complete();
      expect(await change, true);
    },
  );

  test('authority_cross_engine_lease_is_not_reused', () async {
    final reply = ReceivePort();
    await Isolate.spawn(_otherAdmission, (store.path, reply.sendPort));
    expect(await reply.first, true);
    reply.close();
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
    await store.releaseLease('personal_sync', 'other-engine');
    await run((authority) async {
      expect(await authority.current(store.db), true);
    });
  });

  test(
    'authority_same_zone_identity_transition_invalidates_generation',
    () async {
      await run((authority) async {
        final old = await store.meta(CommunityIdentityTransition.generationKey);
        await auth.clearForModeChange();
        expect(
          await store.meta(CommunityIdentityTransition.generationKey),
          isNot(old),
        );
        expect(await authority.current(store.db), false);
      });
    },
  );

  test('authority_crash_reopen_pending_is_not_auto_completed', () async {
    storage.failWrite = true;
    await expectLater(auth.clearForModeChange(), throwsA(isA<StateError>()));
    expect(await store.meta(CommunityIdentityTransition.pendingKey), isNotNull);
    await CommunityStore.closeForTest(store.path);
    storage.failWrite = false;
    await openStore();
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
    expect(await store.meta(CommunityIdentityTransition.pendingKey), isNotNull);
    await auth.clearForModeChange(); // explicit authenticated state change
    expect(await store.meta(CommunityIdentityTransition.pendingKey), isNull);
    storage.values[CommunityAuthService.sessionKey] = jsonEncode(
      session(at: '2026-11-02T00:00:00Z'),
    );
    identity = (await auth.readAuthorityIdentity())!;
    await run((authority) async {
      expect(await authority.current(store.db), true);
    });
  });

  test('authority_fence_failure_rolls_back_disposition', () async {
    await run((authority) async {
      await expectLater(
        store.transaction((tx) async {
          expect(await authority.current(tx), true);
          await store.setMeta('synthetic_disposition', 'must-rollback', tx);
          await store.setMeta(
            CommunityIdentityTransition.generationKey,
            '999',
            tx,
          );
          if (!await authority.current(tx)) throw const V3StorageWait();
        }),
        throwsA(isA<V3StorageWait>()),
      );
      expect(await store.meta('synthetic_disposition'), isNull);
      expect(await authority.current(store.db), true);
    });
  });

  test('authority_default_product_path_supplies_real_authority', () async {
    await store.setMeta(
      'v3_activation:$owner/$dataset',
      jsonEncode({'contributor_fingerprint': fingerprint}),
    );
    await store.acquireLease(
      'upload',
      'upload-run',
      const Duration(minutes: 5),
    );
    await store.db.insert('source_journal', {
      'event_id': 'legacy',
      'project_namespace': 'synthetic',
      'local_dataset_id': 'local',
      'dataset_key': dataset,
      'source_report_id': 'old',
      'source_revision': 1,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-01T00:00:00Z',
      'capture_trigger': 'test',
      'schema_version': 1,
      'parser_version': 'test',
      'payload_json': '{}',
      'payload_sha256': 'synthetic',
      'eligible': 1,
      'contributor_fingerprint': fingerprint,
      ...binding,
    });
    await store.db.insert('outbox', {
      'event_id': 'legacy',
      'state': 'pending',
      'enqueued_trigger': 'test',
      'enqueued_at': '2026-10-01T00:00:00Z',
    });
    final original = await store.db.query('outbox');
    final client = MockClient((_) {
      httpCalls++;
      throw StateError('HTTP forbidden');
    });
    final api = V3Http(
      origin: 'https://proj.supabase.test',
      publicKey: 'sb_publishable_test',
      client: client,
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
    );
    final runtime = V3AppRuntime.forTesting(
      auth: auth,
      identity: identity,
      client: client,
      api: api,
      store: store,
    );
    final result = await runtime.uploadWithProductAuthority(
      (await store.activeContext())!,
      'test',
      'test',
      ownsLease: () async => true,
      leaseOwner: 'upload-run',
      fixedRunScope: snapshot,
      fixedRunId: snapshot.runId,
    );
    expect(result['acked'], 0);
    expect(httpCalls, 0);
    final rows = await store.db.query('legacy_outbox_disposition');
    expect(rows.single['decision'], 'sealed'); // Q1 not supplied or inferred
    expect(await store.db.query('outbox'), original);
    client.close();
  });
  test('authority_same_zone_token_refresh_preserves_identity', () async {
    storage.values[CommunityAuthService.sessionKey] = jsonEncode({
      ...session(),
      'expires_at': 1,
    });
    auth = CommunityAuthService(
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      storage: storage,
      identityTransitions: transitions,
      refreshLock: (body) => body(),
      client: MockClient((request) async {
        expect(request.url.path, '/auth/v1/token');
        return http.Response(
          jsonEncode({
            'access_token': 'rotated',
            'refresh_token': 'rotated-refresh',
            'expires_in': 3600,
            'expires_at':
                DateTime.now()
                    .add(const Duration(hours: 1))
                    .millisecondsSinceEpoch ~/
                1000,
            'token_type': 'bearer',
          }),
          200,
        );
      }),
    );
    await run((authority) async {
      final generation = await store.meta(
        CommunityIdentityTransition.generationKey,
      );
      expect((await auth.getAccessTokenResult()).accessToken, 'rotated');
      expect(
        await store.meta(CommunityIdentityTransition.generationKey),
        generation,
      );
      expect(await auth.readAuthorityIdentity(), identity);
      expect(await authority.current(store.db), true);
    });
  });

  test('authority_stale_finalizer_never_clears_new_pending', () async {
    await expectLater(
      transitions.change(() async {
        await store.setMeta(CommunityIdentityTransition.generationKey, '9');
        await store.setMeta(
          CommunityIdentityTransition.pendingKey,
          jsonEncode({'v': 1, 'id': 'new-owner', 'generation': '9'}),
        );
      }, checkMemory: () {}),
      throwsA(isA<IdentityTransitionFailure>()),
    );
    expect(
      jsonDecode(
        (await store.meta(CommunityIdentityTransition.pendingKey))!,
      )['id'],
      'new-owner',
    );
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
  });

  test(
    'authority_commit_failure_after_secure_delete_preserves_pending',
    () async {
      await store.db.execute(
        "CREATE TRIGGER fail_auth_complete BEFORE DELETE ON meta WHEN OLD.key='community_auth_transition_pending' BEGIN SELECT RAISE(ABORT,'ack ambiguity'); END",
      );
      await expectLater(auth.clearForModeChange(), throwsA(anything));
      expect(storage.values[CommunityAuthService.sessionKey], isNull);
      expect(
        await store.meta(CommunityIdentityTransition.pendingKey),
        isNotNull,
      );
      await CommunityStore.closeForTest(store.path);
      store = await CommunityStore.open(
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi,
      );
      transitions = CommunityIdentityTransition(openStore: () async => store);
      auth = CommunityAuthService(
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
        storage: storage,
        identityTransitions: transitions,
        refreshLock: (body) => body(),
      );
      await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
      expect(
        await store.meta(CommunityIdentityTransition.pendingKey),
        isNotNull,
      );
      await store.db.execute('DROP TRIGGER fail_auth_complete');
      await auth.clearForModeChange();
      expect(await store.meta(CommunityIdentityTransition.pendingKey), isNull);
      expect(await auth.readAuthorityIdentity(), isNull);
    },
  );

  test('authority_native_unavailable_is_wait_not_fallback', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CommunitySessionFence.channel, null);
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
    expect(await store.meta('synthetic_disposition'), isNull);
  });

  test('authority_old_epoch_and_foreign_context_cannot_be_adopted', () async {
    final old = identity;
    storage.values[CommunityAuthService.sessionKey] = jsonEncode(
      session(at: '2026-11-02T01:00:00Z'),
    );
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
    identity = (await auth.readAuthorityIdentity())!;
    expect(identity, isNot(old));
    await run((authority) async {
      expect(await authority.current(store.db), true);
    });
    storage.values[CommunityAuthService.sessionKey] = jsonEncode(
      session(user: '44444444-4444-4444-8444-444444444444'),
    );
    identity = (await auth.readAuthorityIdentity())!;
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
  });
  test('authority_pending_auth_blocks_official_account_change', () async {
    storage.failWrite = true;
    await expectLater(auth.clearForModeChange(), throwsA(isA<StateError>()));
    var entered = false;
    await expectLater(
      SyncOperationAdmission.runAccountChange(
        (guard) async {
          entered = true;
          await guard.check();
          return true;
        },
        false,
        refreshScope: () async {},
        checkMemory: () {},
        openStore: () async => store,
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(entered, false);
    expect(await store.meta(CommunityIdentityTransition.pendingKey), isNotNull);
  });

  test(
    'authority_late_writer_checks_pending_after_native_acquisition',
    () async {
      final first = Completer<void>(), releaseFirst = Completer<void>();
      var delayed = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(CommunitySessionFence.channel, (
            call,
          ) async {
            final id = (call.arguments as Map)['lease_id'] as String;
            if (call.method == 'authLockSessionAcquire') {
              if (!delayed) {
                delayed = true;
                first.complete();
                await releaseFirst.future;
              }
              if (heldSession != null && heldSession != id) return false;
              heldSession = id;
              return true;
            }
            if (call.method == 'authLockSessionRelease') {
              if (heldSession == id) heldSession = null;
              return null;
            }
            throw MissingPluginException();
          });
      final other = CommunityAuthService(
        config: auth.config,
        storage: storage,
        identityTransitions: transitions,
        refreshLock: (body) => body(),
      );
      await SyncOperationAdmission.run(
        () async {
          final late = auth.clearForModeChange();
          await first.future;
          await other.clearForModeChange();
          final writes = storage.writes;
          final generation = await store.meta(
            CommunityIdentityTransition.generationKey,
          );
          releaseFirst.complete();
          await expectLater(late, throwsA(isA<IdentityTransitionFailure>()));
          expect(storage.writes, writes);
          expect(
            await store.meta(CommunityIdentityTransition.generationKey),
            generation,
          );
          expect(
            await store.meta(CommunityIdentityTransition.pendingKey),
            isNull,
          );
        },
        null,
        openStore: () async => store,
      );
    },
  );

  test(
    'authority_real_confirmation_changes_epoch_and_rejects_old_owner_snapshot',
    () async {
      const nextOwner = '44444444-4444-4444-8444-444444444444';
      final now = DateTime.utc(2026, 11, 2, 12);
      final candidate = CommunityAuthService(
        config: auth.config,
        storage: storage,
        identityTransitions: transitions,
        refreshLock: (body) => body(),
        launcher: (_) async => true,
        now: () => now,
        client: MockClient((request) async {
          if (request.url.path == '/auth/v1/token') {
            return http.Response(
              jsonEncode({
                'access_token': 'next-token',
                'refresh_token': 'next-refresh',
                'expires_in': 3600,
                'expires_at':
                    now.add(const Duration(hours: 1)).millisecondsSinceEpoch ~/
                    1000,
                'token_type': 'bearer',
              }),
              200,
            );
          }
          if (request.url.path == '/auth/v1/user') {
            return http.Response(
              jsonEncode({
                'id': nextOwner,
                'email': null,
                'user_metadata': {'nickname': 'synthetic'},
                'identities': [
                  {
                    'provider': 'kakao',
                    'id': '910002',
                    'identity_data': {'provider_id': '910002', 'sub': '910002'},
                  },
                ],
              }),
              200,
            );
          }
          if (request.url.path == '/auth/v1/logout') {
            return http.Response('', 204);
          }
          throw StateError('unexpected route');
        }),
      );
      expect(await candidate.startLogin(), CommunityStartOutcome.launched);
      expect(
        await candidate.handleCallbackLink(
          'com.fentanest.mysafetyreport://auth/callback?code=77777777-7777-4777-8777-777777777777',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      await run((authority) async {
        expect(await authority.current(store.db), true);
        expect(await candidate.confirmCandidate(), true);
        expect(
          await authority.current(store.db),
          false,
        ); // persistent gen, different service object
      });
      auth = candidate;
      identity = (await auth.readAuthorityIdentity())!;
      expect(identity.owner, nextOwner);
      expect(await store.meta(CommunityIdentityTransition.pendingKey), isNull);
      await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
      expect(
        (await store.activeContext())!['contributor_fingerprint'],
        fingerprint,
      );
    },
  );

  test(
    'authority_generation_change_rolls_back_real_LegacyOutbox_H_and_disposition',
    () async {
      await store.setMeta(
        'v3_activation:$owner/$dataset',
        jsonEncode({'contributor_fingerprint': fingerprint}),
      );
      final input = fixture.input('source');
      final raw = input['raw'] as Map;
      await store.db.insert('source_journal', {
        'event_id': 'journal',
        'project_namespace': 'test',
        'local_dataset_id': 'local',
        'dataset_key': dataset,
        'source_report_id': 'source',
        'source_revision': 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-01T00:00:00Z',
        'capture_trigger': 'test',
        'schema_version': 1,
        'parser_version': 'test',
        'payload_json': '{}',
        'payload_sha256': 'payload',
        'eligible': 1,
        'contributor_fingerprint': fingerprint,
        ...binding,
        'raw_event_json': jsonEncode(input),
      });
      final physical = await store.db.insert('outbox', {
        'event_id': 'journal',
        'state': 'pending',
        'enqueued_trigger': 'test',
        'enqueued_at': '2026-10-01T00:00:00Z',
      });
      await run((authority) async {
        final scope = LegacyScope(
          owner: owner,
          dataset: dataset,
          local: 'local',
          fingerprint: fingerprint,
          binding: binding,
        );
        final legacy = LegacyOutbox(
          db: store.db,
          scope: scope,
          current: authority.current,
        );
        await legacy.initialize();
        final state = SqlV3State(store.db, scope.stateScope);
        final event = {...input, 'event_id': 'E1', 'source_revision': 1};
        final qIdentity = v3SourceIdentity(
          sourceId: 'source',
          state: 'ready',
          rawSha256: raw['sha256'],
          supplementSha256: input['supplement_sha256'],
        );
        await store.db.insert('v3_source_queue', {
          'scope': scope.queueScope,
          'item_id': 'Q1',
          'source_id': 'source',
          'source_state': 'ready',
          'identity': qIdentity,
        });
        await state.write('observation:E1', {
          'journal_event_id': 'journal',
          'journal_revision': 1,
          'source_report_id': 'source',
          'source_revision': 1,
          'raw_sha256': raw['sha256'],
          'supplement_sha256': input['supplement_sha256'],
          'binding': binding,
        });
        await state.write('intent_item:${v3Hash(scope.queueScope)}:Q1', {
          'scope': scope.queueScope,
          'item_id': 'Q1',
          'source_id': 'source',
          'state': 'ready',
          'identity': qIdentity,
          'event_id': 'E1',
        });
        await state.write('batch:E1', {
          'protocol': 3,
          'purpose': 'upload',
          'request_id': 'request',
          'account_id': owner,
          'dataset_key': dataset,
          ...binding,
          'events': [event],
        });
        await store.db.execute(
          "CREATE TRIGGER change_auth_during_disposition AFTER INSERT ON legacy_outbox_disposition BEGIN UPDATE meta SET value='999' WHERE key='community_auth_generation'; END",
        );
        final reads = storage.reads;
        await expectLater(legacy.process(physical), throwsA(isA<V3Failure>()));
        expect(storage.reads, reads);
        expect(await store.db.query('legacy_outbox_handoff'), isEmpty);
        expect(await store.db.query('legacy_outbox_handoff_items'), isEmpty);
        expect(await store.db.query('legacy_outbox_disposition'), isEmpty);
        expect(
          await authority.current(store.db),
          true,
        ); // generation edit rolled back too
      });
    },
  );

  test('authority_unsupported_auth_generation_is_wait', () async {
    await store.setMeta(CommunityIdentityTransition.generationKey, '-1');
    await expectLater(run((_) async => true), throwsA(isA<V3Failure>()));
    expect(await store.meta('synthetic_disposition'), isNull);
  });
}
