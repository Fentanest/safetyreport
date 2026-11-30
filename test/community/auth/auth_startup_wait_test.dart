// D66 P2-2/P3-1: real lifecycle/producer, local SQLite and mocked external I/O.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart'
    show ControlRecoveryInstallationWait;
import 'package:safetyreport/community/auth/recovery/control_recovery_source.dart'
    show
        ControlRecoveryRefused,
        ControlRecoveryWaiting,
        ControlRecoveryWaitKind;
import 'package:safetyreport/community/sharing_recovery_texts.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/services/work_log.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import '../fake_account.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'auth_fence_fixture.dart';
import '../../support/scope_reader_fake.dart';

class _Units implements AuthBusinessUnitProvider {
  _Units(this.f);
  final FenceFixture f;
  int calls = 0;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) {
    expect(
      SyncOperationAdmission.hasOwner,
      isFalse,
      reason: 'installation precedes official-account admission',
    );
    expect(AccountChangeGuard.current, isNull);
    calls++;
    return AuthExecutionContext.run(f.native, body);
  }
}

class _Storage extends FlutterSecureStorage {
  final mutations = <String>[];
  bool failReads = false;
  Future<void> Function()? beforeSessionRead;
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
    if (failReads) throw const AuthStorageWait();
    if (key == CommunityAuthService.sessionKey) {
      await beforeSessionRead?.call();
    }
    return super.read(key: key);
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
  }) {
    mutations.add('write:$key');
    return super.write(key: key, value: value);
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
  }) {
    mutations.add('delete:$key');
    return super.delete(key: key);
  }
}

class _ObservedStartupGate extends CommunityGate {
  _ObservedStartupGate({
    required super.auth,
    required super.store,
    required super.accountClient,
  }) : super(
    appMode: () => 'standalone',
    configStatus: () => 'ok',
    officialAccountId: () async => 'official',
    checkDataOwner: ownerOk,
  );

  int sharingChecks = 0;

  @override
  Future<GateState> requireFreshSharing() {
    sharingChecks++;
    return super.requireFreshSharing();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FenceFixture f;
  late _Storage storage;
  late CommunityAuthService auth;
  late _Units units;
  int bootstrapCalls = 0, httpCalls = 0;
  final oldIdentity = LocalDbService.accountChangeIdentity;
  final oldKakao = LocalDbService.currentKakaoId;
  String session({String? access}) => jsonEncode({
    'user_id': 'A',
    'login_instance': 'A-1',
    'access_token': access ?? 'synthetic',
    'refresh_token': 'synthetic-refresh',
    'expires_at': 4102444800,
    'state': 'active',
    'display_name': 'synthetic',
    'kakao_id': '910001',
    'connected_at': '2026-10-01T00:00:00Z',
  });
  AuthProductResources resources({String uuid = 'db-1'}) =>
      AuthProductResources(
        store: f.store,
        dbUuid: uuid,
        protection: f.protection,
        businessUnits: units,
      );
  setUp(() async {
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    f = FenceFixture();
    await f.open();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(f.dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: session(),
    });
    storage = _Storage();
    units = _Units(f);
    bootstrapCalls = 0;
    httpCalls = 0;
    auth = CommunityAuthService(
      storage: storage,
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
      client: MockClient((_) async {
        httpCalls++;
        return http.Response('', 204);
      }),
    );
    LocalDbService.currentKakaoId = () async => '910001';
    LocalDbService.accountChangeIdentity = () async => (
      kakaoId: '910001',
      fingerprint: 'synthetic',
      connectedAt: 'synthetic-session',
    );
  });
  tearDown(() async {
    auth.state.dispose();
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    LocalDbService.accountChangeIdentity = oldIdentity;
    LocalDbService.currentKakaoId = oldKakao;
    await LocalDbService.closeDb();
    await f.close();
  });
  SharedScopeReader Function(CommunityStore) sharedReader() {
    final sessions = FakeStrictSessionReader()
      ..inspection = usableInspection(
        sourceStamp: 'startup-wait-usable',
        ownerId: 'A',
        loginInstance: 'A-1',
        kakaoMemberId: '910001',
      );
    return (CommunityStore ignored) => SharedScopeReader(
      store: f.store,
      sessions: sessions,
      readLocal: LocalDbService.readLocalSharedEvidence,
      readSelection: () async => const SharedSelectionEvidence(
        mayQueryServer: false,
        hadValidConsent: false,
      ),
      readOwnedActivity: () async => SharedOwnedActivity.none,
    );
  }

  Future<void> expectUntouched(String before, String stamp) async {
    expect(await storage.read(key: CommunityAuthService.sessionKey), before);
    expect(storage.mutations, isEmpty);
    expect((await f.fence.readAuthority())!.stamp, stamp);
    expect(f.protection.enters, 0);
    expect(httpCalls, 0);
  }

  for (final holdFinalRead in [false, true]) {
    test('assembly keeps diagnostics and durable gate writes (final read=$holdFinalRead)', () async {
      final entered = Completer<void>(), release = Completer<void>();
      var held = false;
      var readsAfterInstallation = 0;
      storage.beforeSessionRead = () async {
        if (held) return;
        if (holdFinalRead &&
            (AuthCommitFenceBindings.sessionTransitions == null ||
                ++readsAfterInstallation < 2)) {
          return;
        }
        held = true;
        entered.complete();
        await release.future;
      };
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.sharingSelected: true,
      });
      WorkLog.enabledForTest = true;
      SharingScope.resetForTest();
      CommunityAssembly.resetForTest();
      final server = FakeAccountServer(status: () => statusJson());
      final gate = _ObservedStartupGate(auth: auth, store: f.store, accountClient: server.accountClient());
      addTearDown(() async {
        WorkLog.enabledForTest = null;
        await pumpEventQueue();
        gate.dispose();
        CommunityUploadController.instance.stop();
        CommunityAssembly.resetForTest();
        SharingScope.resetForTest();
        AuthControlSharing.unbind();
      });
      await f.store.setContext({'dataset_key': datasetKeyForOfficialId('official')});
      final before = await f.store.context();
      final revision = await f.store.meta('access_denial_revision_v1');
      AuthCommitFenceBindings.productBootstrap = () async => resources();
      final startup = CommunityAssembly.assembleSharing(store: f.store, gate: gate);
      await entered.future;
      try {
        expect(AuthCommitFenceBindings.sessionTransitions != null, holdFinalRead);
        expect(auth.verifiedGateSession, isNull);
        await pumpEventQueue();
        expect(gate.sharingChecks, 0, reason: 'first diagnostics waits for restore');
        for (final verdict in await Future.wait([
          gate.refreshNow(), gate.requireFresh(), gate.requireFreshSharing(),
        ])) {
          expect(verdict.state, 'verification_required');
          expect(verdict.canEnter, isFalse);
        }
        gate.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await WorkLog.wake();
        expect(await f.store.context(), before);
        expect(await f.store.meta('access_denial_revision_v1'), revision);
        expect(await f.store.meta('access_explicit_denial_v1'), isNull);
        expect(server.statusCalls, 0);
      } finally {
        release.complete();
        await startup;
      }
      expect(auth.verifiedGateSession?.phase, CommunityAccountPhase.connected);
    });
  }

  test('an actual logout wins against pending startup publication', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    var held = false;
    storage.beforeSessionRead = () async {
      if (held) return;
      held = true;
      entered.complete();
      await release.future;
    };
    AuthCommitFenceBindings.productBootstrap = () async => resources();
    final startup = auth.load();
    await entered.future;
    try {
      await auth.disconnect();
      expect((await f.fence.readAuthority())?.phase, AuthPhase.loggedOut);
      expect(await storage.read(key: CommunityAuthService.sessionKey), isNull);
    } finally {
      release.complete();
      await startup;
    }
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    expect(auth.verifiedGateSession?.phase, CommunityAccountPhase.disconnected);
  });

  for (final failure in ['read', 'malformed']) {
    test('headless token and startup keep $failure separate from signed out', () async {
      if (failure == 'read') {
        storage.failReads = true;
      } else {
        FlutterSecureStorage.setMockInitialValues({CommunityAuthService.sessionKey: '{'});
      }
      AuthCommitFenceBindings.productBootstrap = () async => resources();
      await auth.load();
      expect(auth.verifiedGateSession, isNull);
      expect((await auth.getAccessTokenResult()).status, CommunityTokenStatus.temporarilyUnavailable);
      expect(storage.mutations, isEmpty);
      expect(httpCalls, 0);
    });
  }

  for (final failure in [
    const AuthFenceWait('store_unavailable'),
    const AuthStorageWait(),
    const AuthFenceWait('bootstrap_unavailable'),
    StateError('untyped bootstrap failure'),
    Exception('untyped bootstrap failure'),
  ]) {
    test(
      'main Future.wait completes after $failure; later session entrance retries install',
      () async {
        final before = session(),
            stamp = (await f.fence.readAuthority())!.stamp;
        AuthCommitFenceBindings.productBootstrap = () async {
          bootstrapCalls++;
          if (bootstrapCalls == 1) throw failure;
          return resources();
        };
        var sibling = false, afterJoin = false;
        await Future.wait<void>([
          Future<void>(() {
            sibling = true;
          }),
          auth.load(),
        ]).then((_) {
          afterJoin = true;
        });
        expect(sibling, isTrue);
        expect(afterJoin, isTrue);
        expect(auth.state.value.phase, CommunityAccountPhase.preparing);
        expect(auth.state.value.notice, isNotEmpty);
        expect(AuthCommitFenceBindings.sessionTransitions, isNull);
        await expectUntouched(before, stamp);
        // No second load: the actual identity-changing entrance retries installation.
        await auth.disconnect();
        expect(bootstrapCalls, 2);
        expect(
          AuthCommitFenceBindings.sessionTransitions,
          isA<ControllerSessionTransitions>(),
        );
        expect((await f.fence.readAuthority())!.phase, AuthPhase.loggedOut);
        expect(
          await storage.read(key: CommunityAuthService.sessionKey),
          isNull,
        );
        expect(f.protection.enters, 1);
      },
    );
  }

  // D274 R2 (총괄 결정 Q3): the control-only recovery wait shows the approved D273 text on the actual path
  // (auth state notice), and the restart offer is judged. These replace the F1 upload-panel widget tests: no code
  // path returned those panel states (in-app recovery never reaches the control router).
  for (final (name, wait, text) in [
    (
      'refused (a source fact reopening does not change)',
      ControlRecoveryInstallationWait(
        const ControlRecoveryRefused('source_uuid_absent'),
      ),
      controlUnverifiableText,
    ),
    (
      'native phase (a new process continues the plan)',
      ControlRecoveryInstallationWait(
        const ControlRecoveryWaiting(
          'native_preserving',
          ControlRecoveryWaitKind.nativePhase,
        ),
      ),
      controlRestartNeededText,
    ),
    (
      'engine lease (a new process registers it again)',
      ControlRecoveryInstallationWait(
        const ControlRecoveryWaiting(
          'recovery_source_unregistered',
          ControlRecoveryWaitKind.engineLease,
        ),
      ),
      controlRestartNeededText,
    ),
    (
      'original obligation (reopening changes nothing: no reopen promise)',
      ControlRecoveryInstallationWait(
        const ControlRecoveryWaiting(
          'recovery_auth_pending_waiting',
          ControlRecoveryWaitKind.originalObligation,
        ),
      ),
      '연결 준비를 확인하지 못했어요. 다시 확인해 주세요.',
    ),
  ]) {
    test(
      'control recovery wait, $name → its approved notice and one restart judgment',
      () async {
        var judged = 0;
        final service = CommunityAuthService(
          storage: storage,
          config: CommunityAuthConfig.validate(
            url: 'https://proj.supabase.test',
            key: 'sb_publishable_test',
          ),
          client: MockClient((_) async => http.Response('', 204)),
          onControlRecoveryWait: () async => judged++,
        );
        addTearDown(service.state.dispose);
        AuthCommitFenceBindings.productBootstrap = () async {
          bootstrapCalls++;
          throw wait;
        };
        await service.load();
        expect(service.state.value.phase, CommunityAccountPhase.preparing);
        expect(service.state.value.notice, text);
        await Future<void>.delayed(Duration.zero);
        expect(judged, 1);
      },
    );
  }

  test(
    'a plain fence wait keeps the generic notice and judges no restart',
    () async {
      var judged = 0;
      final service = CommunityAuthService(
        storage: storage,
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
        client: MockClient((_) async => http.Response('', 204)),
        onControlRecoveryWait: () async => judged++,
      );
      addTearDown(service.state.dispose);
      AuthCommitFenceBindings.productBootstrap = () async {
        throw const AuthFenceWait('store_unavailable');
      };
      await service.load();
      expect(service.state.value.notice, '연결 준비를 확인하지 못했어요. 다시 확인해 주세요.');
      await Future<void>.delayed(Duration.zero);
      expect(judged, 0);
    },
  );

  test(
    'concurrent failed loads join one install; next load retries and restores view only',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      AuthCommitFenceBindings.productBootstrap = () async {
        bootstrapCalls++;
        if (bootstrapCalls == 1) {
          entered.complete();
          await release.future;
          throw const AuthStorageWait();
        }
        return resources();
      };
      final stamp = (await f.fence.readAuthority())!.stamp;
      final a = auth.load();
      await entered.future;
      final b = auth.load();
      release.complete();
      await Future.wait([a, b]);
      expect(bootstrapCalls, 1);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      await expectUntouched(session(), stamp);
      await auth.load();
      expect(bootstrapCalls, 2);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      await expectUntouched(session(), stamp);
    },
  );

  test(
    'bootstrap DB mismatch is startup Wait; direct install remains strict and retryable',
    () async {
      final stamp = (await f.fence.readAuthority())!.stamp;
      AuthCommitFenceBindings.productBootstrap = () async {
        bootstrapCalls++;
        return resources(uuid: 'other-db');
      };
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      await expectUntouched(session(), stamp);
      await expectLater(
        AuthProductLifecycle.ensureInstalled(),
        throwsA(waitCode('db_replaced')),
      );
      expect(bootstrapCalls, 2);
      expect(AuthCommitFenceBindings.sessionTransitions, isNull);
      expect(await f.store.meta('db_incarnation'), 'db-1');
      AuthCommitFenceBindings.productBootstrap = () async => resources();
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
    },
  );

  test(
    'no provider or unreadable storage stays waiting without credential cleanup',
    () async {
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(storage.mutations, isEmpty);
      storage.failReads = true;
      AuthCommitFenceBindings.productBootstrap = () async =>
          throw const AuthStorageWait();
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(storage.mutations, isEmpty);
    },
  );

  test(
    'typed Wait after installation during foreign-session retirement also completes load',
    () async {
      final foreign =
          'x.${base64Url.encode(utf8.encode('{"iss":"https://other.test/auth/v1"}'))}.x';
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: session(access: foreign),
      });
      AuthCommitFenceBindings.productBootstrap = () async => resources();
      f.protection.deny = true;
      final before = await storage.read(key: CommunityAuthService.sessionKey);
      final stamp = (await f.fence.readAuthority())!.stamp;
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(await storage.read(key: CommunityAuthService.sessionKey), before);
      expect(storage.mutations, isEmpty);
      expect((await f.fence.readAuthority())!.stamp, stamp);
      expect(httpCalls, 0);
    },
  );

  test(
    'untyped install failure is startup StorageWait; direct install keeps original failure',
    () async {
      final failure = StateError('unexpected bootstrap defect');
      AuthCommitFenceBindings.productBootstrap = () async => throw failure;
      final stamp = (await f.fence.readAuthority())!.stamp;
      await expectLater(
        AuthProductLifecycle.start(readSession: f.readSession),
        throwsA(isA<AuthStorageWait>()),
      );
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      await expectUntouched(session(), stamp);
      await expectLater(
        AuthProductLifecycle.ensureInstalled(),
        throwsA(same(failure)),
      );
      AuthCommitFenceBindings.productBootstrap = () async => resources();
      await auth.load();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      await expectUntouched(session(), stamp);
    },
  );

  test(
    'SQLite bootstrap read failure completes startup join and retries',
    () async {
      final stamp = (await f.fence.readAuthority())!.stamp;
      DatabaseException? failure;
      AuthCommitFenceBindings.productBootstrap = () async {
        bootstrapCalls++;
        if (bootstrapCalls <= 2) {
          try {
            await f.store.db.rawQuery(
              'SELECT * FROM missing_bootstrap_metadata',
            );
          } on DatabaseException catch (e) {
            failure = e;
            rethrow;
          }
        }
        return resources();
      };
      await expectLater(
        AuthProductLifecycle.start(readSession: f.readSession),
        throwsA(isA<AuthStorageWait>()),
      );
      expect(failure, isA<DatabaseException>());
      await Future.wait<void>([Future<void>.value(), auth.load()]);
      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      await expectUntouched(session(), stamp);
      await auth.load();
      expect(bootstrapCalls, 3);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      await expectUntouched(session(), stamp);
    },
  );

  test(
    'official-account entrance retries failed startup install before admission/effects',
    () async {
      AuthCommitFenceBindings.productBootstrap = () async {
        bootstrapCalls++;
        if (bootstrapCalls <= 2) throw const AuthFenceWait('store_unavailable');
        return resources();
      };
      await auth.load();
      final stamp = (await f.fence.readAuthority())!.stamp;
      await expectLater(
        LocalDbService.prepareOfficialAccountChange(
          resetRequired: false,
          targetUsername: 'synthetic-a',
          scopeReader: sharedReader(),
        ),
        throwsA(waitCode('store_unavailable')),
      );
      expect(bootstrapCalls, 2);
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(
        await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
        isNull,
      );
      expect((await f.fence.readAuthority())!.stamp, stamp);
      expect(storage.mutations, isEmpty);
      final restartRequired = await LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'synthetic-a',
        scopeReader: sharedReader(),
      );
      expect(
        restartRequired,
        isFalse,
        reason: 'initial binding needs no reset/restart',
      );
      expect(
        await LocalDbService.getMeta(LocalDbService.kakaoMemberMetaKey),
        '910001',
      );
      expect(bootstrapCalls, 3);
      expect(
        AuthCommitFenceBindings.sessionTransitions,
        isA<ControllerSessionTransitions>(),
      );
      expect((await f.fence.readAuthority())!.phase, AuthPhase.stable);
      expect(f.protection.enters, 1);
      expect(SyncOperationAdmission.hasOwner, isFalse);
      expect(httpCalls, 0);
    },
  );

  test(
    'unconfigured installation remains unconfigured while startup waits',
    () async {
      final service = CommunityAuthService(
        storage: storage,
        config: CommunityAuthConfig.validate(url: '', key: ''),
      );
      addTearDown(service.state.dispose);
      AuthCommitFenceBindings.productBootstrap = () async =>
          throw const AuthStorageWait();
      await service.load();
      expect(service.state.value.phase, CommunityAccountPhase.unconfigured);
      expect(service.state.value.account, isNull);
      expect(storage.mutations, isEmpty);
    },
  );

  test(
    'startup Wait preserves an explicit candidate already awaiting confirmation',
    () async {
      final service = CommunityAuthService(
        storage: storage,
        config: CommunityAuthConfig.validate(
          url: 'https://proj.supabase.test',
          key: 'sb_publishable_test',
        ),
        launcher: (_) async => true,
        client: MockClient(
          (r) async => http.Response(
            jsonEncode(
              r.url.path.endsWith('/user')
                  ? {
                      'id': 'A',
                      'identities': [
                        {'provider': 'kakao', 'id': '910001'},
                      ],
                    }
                  : {
                      'access_token': 'synthetic-new',
                      'refresh_token': 'synthetic-new-refresh',
                      'expires_at': 4102444800,
                      'user': {'id': 'A'},
                    },
            ),
            200,
          ),
        ),
      );
      addTearDown(service.state.dispose);
      await service.startLogin();
      expect(
        await service.handleCallbackLink(
          'com.fentanest.mysafetyreport://auth/callback?code=synthetic',
        ),
        CommunityLinkOutcome.confirmRequired,
      );
      final candidate = service.state.value.candidate;
      final writes = List.of(storage.mutations);
      final stamp = (await f.fence.readAuthority())!.stamp;
      AuthCommitFenceBindings.productBootstrap = () async =>
          throw const AuthStorageWait();
      await service.load();
      expect(service.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(service.state.value.candidate, same(candidate));
      expect(storage.mutations, writes);
      expect((await f.fence.readAuthority())!.stamp, stamp);
    },
  );

  test(
    'shared startup joins the actual auth load after installing the personal root',
    () {
      final main = File('lib/main.dart').readAsStringSync();
      final registration = main.indexOf('registerM1fAuthProduct(');
      final startup = main.indexOf('return () => CommunityAssembly.startForeground(');
      expect(registration, isNonNegative);
      final root = main.indexOf('child: const SafetyReportApp()');
      expect(root, greaterThan(registration));
      expect(startup, greaterThan(root));
      expect(main.substring(root, startup), contains('unawaited(gate.refreshPersonal())'));

      final assembly = File('lib/community/community_assembly.dart').readAsStringSync();
      final wiring = assembly.indexOf('CommunityWiring.wire(');
      final restore = assembly.indexOf('await gate.restoreStartupAuthentication();');
      final background = assembly.indexOf('unawaited(BackfillProgress.report(', wiring);
      expect(wiring, isNonNegative);
      expect(restore, greaterThan(wiring));
      expect(background, greaterThan(restore));
      final recover = assembly.indexOf('static Future<CommunityRecovery> _recover(');
      expect(assembly.indexOf('await startSharingWork?.call();', recover), greaterThan(
        assembly.indexOf('await assembleSharing(store: store, gate: gate);', recover),
      ));
      final ready = assembly.indexOf('publish(SharingStartupPhase.ready);');
      expect(ready, greaterThan(assembly.indexOf('final result = await recoverInApp(')));
      expect(assembly.indexOf('await startSharingWork();', ready), greaterThan(ready));
      final gate = File('lib/community/gate/community_gate.dart').readAsStringSync();
      expect(gate, contains('Future<void> restoreStartupAuthentication() => _auth.load();'));
    },
  );
}
