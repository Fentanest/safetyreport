import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// Required to exercise the default storage used by the headless entry point.
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/auth/auth_fence_fixture.dart' show ProtectionPort;
import '../support/auth_protocol_adapter.dart';

const _connection = 'community_connection_v1';
const _cache = 'community_gate_cache_v1';
const _id = '0f8fad5b-d9cb-469f-a165-70867728950e';

enum _Cut { sql, connection, session }

class _Secure extends TestFlutterSecureStoragePlatform {
  _Secure(super.data);

  final mutations = <String>[];
  Future<void> Function()? beforeConnectionDelete;
  void Function(String key, String value)? beforeWrite;

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    mutations.add(key);
    if (key == _connection) await beforeConnectionDelete?.call();
    await super.delete(key: key, options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) {
    mutations.add(key);
    beforeWrite?.call(key, value);
    return super.write(key: key, value: value, options: options);
  }
}

class _Prefs extends InMemorySharedPreferencesStore {
  _Prefs() : super.empty();

  int writes = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes++;
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    writes++;
    return super.remove(key);
  }
}

class _Transitions extends AuthProtocolAdapter {
  int calls = 0;
  AuthSessionTransitions? delegate;

  @override
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
  }) async {
    // Production's native preparation and protection adapters require this
    // before applying a session transition.
    await AuthControlSharing.requirePreparation(allowResetRetirement: true);
    await expectLater(
      AuthControlSharing.mayRunBusiness(),
      throwsA(isA<AuthFenceWait>()),
    );
    calls++;
    final producer = delegate;
    if (producer != null) {
      await producer.apply(
        change,
        effect: effect,
        readSession: readSession,
        beforeBegin: beforeBegin,
      );
    } else {
      await super.apply(
        change,
        effect: effect,
        readSession: readSession,
        beforeBegin: beforeBegin,
      );
    }
  }
}

class _Auth extends CommunityAuthService {
  _Auth() : super(storage: const FlutterSecureStorage());

  bool cutSessionEnd = false;

  @override
  Future<String?> getAccessToken() async => 'fixture-access';

  @override
  Future<CommunityDisconnectResult> disconnect() {
    if (cutSessionEnd) throw StateError('cut_session');
    return super.disconnect();
  }
}

class _NoNetwork extends HttpOverrides {
  int calls = 0;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    calls++;
    throw StateError('unexpected network');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const secure = FlutterSecureStorage();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late Database personalDb;
  late CommunityStore store;
  late CommunityGate writer;
  late _Auth auth;
  late _Secure storage;
  late _Prefs prefs;
  late _Transitions transitions;
  late ConsentHistory history;
  late String account;
  late Map<String, String> fixture;
  late List<String> diagnostics;
  late int latchRequests;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('d251-cleanup-resume');
    addTearDown(() => root.delete(recursive: true));
    store = await CommunityStore.open(
      path: '${root.path}/sharing-restart-reads/$_id/community.db',
      scopeRoot: '${root.path}/scope',
      factory: databaseFactoryFfi,
    );
    addTearDown(store.db.close);
    fixture =
        (jsonDecode(
                  await File(
                    'test/fixtures/sharing_restart_writer_secure.json',
                  ).readAsString(),
                )
                as Map)
            .cast<String, String>();
    final platformBefore = FlutterSecureStoragePlatform.instance;
    storage = _Secure({...fixture, 'personal': 'untouched'});
    FlutterSecureStoragePlatform.instance = storage;
    addTearDown(() => FlutterSecureStoragePlatform.instance = platformBefore);
    SharedPreferences.setMockInitialValues({});
    prefs = _Prefs();
    SharedPreferencesStorePlatform.instance = prefs;
    await (await SharedPreferences.getInstance()).setString(
      'personal',
      'untouched',
    );
    personalDb = await databaseFactoryFfi.openDatabase(
      '${root.path}/personal.db',
    );
    addTearDown(personalDb.close);
    await personalDb.execute('CREATE TABLE reports (description TEXT)');
    await personalDb.insert('reports', {'description': 'untouched'});
    final transitionsBefore = AuthCommitFenceBindings.sessionTransitions;
    transitions = _Transitions();
    AuthCommitFenceBindings.sessionTransitions = transitions;
    addTearDown(
      () => AuthCommitFenceBindings.sessionTransitions = transitionsBefore,
    );
    latchRequests = 0;
    messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
      call,
    ) async {
      if (call.method == 'authLockSessionAcquire') {
        latchRequests++;
        return true;
      }
      if (call.method == 'authLockSessionRelease') return null;
      throw MissingPluginException();
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(
        AuthSessionWriterLatch.channel,
        null,
      ),
    );
    auth = _Auth();
    account = (await auth.strictSessionFingerprint())!;
    history = ConsentHistory(store, storage: secure);
    writer = CommunityGate(auth: auth, store: store, secureStorage: secure);
    addTearDown(writer.dispose);
    addTearDown(CommunityReset.resetForTest);
    diagnostics = [];
    final enabled = RuntimeDiagnostics.enabled;
    final sink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = diagnostics.add;
    addTearDown(() {
      RuntimeDiagnostics.enabled = enabled;
      RuntimeDiagnostics.sink = sink;
    });
  });

  Future<SharedUploadObligations> v4() =>
      readSharedUploadObligations(store.db.path, secure);

  Future<Map<String, Object?>> row() async => (await history.latest(account))!;

  Map? saved(Map<String, Object?> value, {bool keep = false}) =>
      value[keep ? 'reset_keep_session_cleanup' : 'reset_end_session_cleanup']
          as Map?;

  Future<void> startup({bool background = false, CommunityGate? gate}) async {
    final network = _NoNetwork();
    await HttpOverrides.runWithHttpOverrides(() async {
      if (background) {
        expect(
          await openCommunityStoreAtBackgroundStartup(
            openStore: () async => store,
          ),
          store,
        );
      } else {
        final foreground =
            gate ?? CommunityGate(auth: auth, secureStorage: secure);
        if (gate == null) addTearDown(foreground.dispose);
        await foreground.attachStore(store, refresh: false);
      }
    }, network);
    expect(network.calls, 0);
  }

  Future<void> cut(_Cut point, {bool keep = false}) async {
    if (point == _Cut.sql) {
      await store.db.execute(
        "CREATE TEMP TRIGGER cut_reset BEFORE DELETE ON context "
        "BEGIN SELECT RAISE(ABORT,'cut_sql'); END",
      );
    }
    if (point == _Cut.connection) {
      storage.beforeConnectionDelete = () async =>
          throw StateError('cut_connection');
    }
    auth.cutSessionEnd = point == _Cut.session;
    try {
      await expectLater(
        writer.softReset('account_removed', keepSession: keep),
        throwsA(predicate((e) => e.toString().contains('cut_${point.name}'))),
      );
    } finally {
      if (point == _Cut.sql) await store.db.execute('DROP TRIGGER cut_reset');
      storage.beforeConnectionDelete = null;
      auth.cutSessionEnd = false;
    }
    expect(saved(await row(), keep: keep), isNotNull);
    expect(await v4(), SharedUploadObligations.outstanding);
  }

  Future<void> expectCompleted({bool keep = false}) async {
    final completed = await row();
    expect(saved(completed, keep: keep), isNull);
    expect(
      completed['reset_completed_transition_count'],
      (completed['transitions'] as List).length,
    );
    expect(await secure.read(key: _connection), isNull);
    expect(await store.activeContext(), isNull);
    expect(
      await secure.read(key: CommunityAuthService.sessionKey),
      keep ? fixture[CommunityAuthService.sessionKey] : null,
    );
    expect(await v4(), SharedUploadObligations.idle);
    expect(await secure.read(key: 'personal'), 'untouched');
    expect(
      (await SharedPreferences.getInstance()).getString('personal'),
      'untouched',
    );
    expect(await personalDb.query('reports'), [
      {'description': 'untouched'},
    ]);
  }

  for (final background in [false, true]) {
    for (final point in _Cut.values) {
      test(
        '${background ? "headless" : "foreground"} resumes ${point.name} cut',
        () async {
          await cut(point);
          await startup(background: background);
          await expectCompleted();
        },
      );
    }

    test(
      '${background ? "headless" : "foreground"} preserves keep-session policy',
      () async {
        await cut(_Cut.connection, keep: true);
        await startup(background: background);
        expect(transitions.calls, 0);
        await expectCompleted(keep: true);
      },
    );

    test(
      '${background ? "headless" : "foreground"} with no cleanup does no writes',
      () async {
        const changes = 'SELECT total_changes() AS changes';
        final before = await store.db.rawQuery(changes);
        final prefWrites = prefs.writes;
        await startup(background: background);
        expect(await store.db.rawQuery(changes), before);
        expect(storage.mutations, isEmpty);
        expect(prefs.writes, prefWrites);
        expect(transitions.calls, 0);
        expect(latchRequests, 0);
      },
    );
  }

  test(
    'a personal-only worker has no reason to open the community DB without a ticket',
    () async {
      await CommunityReset.resumeCleanupAtStartup(
        () async =>
            fail('opened the community DB for an empty cleanup inventory'),
      );
      expect(storage.mutations, isEmpty);
      expect(latchRequests, 0);
      expect(diagnostics, isEmpty);
    },
  );

  test(
    'confirmed local withdrawal retains its original count across a session cut',
    () async {
      var serverCalls = 0;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://example.invalid',
        publishableKey: 'fixture',
        client: MockClient((_) async {
          serverCalls++;
          return http.Response(
            jsonEncode({
              'protocol': 1,
              'grant_id': _id,
              'revoked': true,
              'already_revoked': false,
              'lineage_active': false,
            }),
            200,
          );
        }),
      );
      await CommunityReset.begin(store, _id, auth: auth, client: client);
      CommunityReset.pauseForegroundRetry();
      auth.cutSessionEnd = true;
      expect(
        await CommunityReset.attempt(
          store,
          auth: auth,
          client: client,
          force: true,
        ),
        isFalse,
      );
      auth.cutSessionEnd = false;
      expect(await CommunityReset.pending(store), isNull);
      final pendingCount = saved(await row())!['count'];
      expect(await v4(), SharedUploadObligations.outstanding);

      await startup();
      expect(serverCalls, 1);
      expect((await row())['reset_completed_transition_count'], pendingCount);
      await expectCompleted();
    },
  );

  test(
    'status worker replays before deciding whether to check the server',
    () async {
      await cut(_Cut.session);
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(AppPrefsKeys.appMode, 'standalone');
      await preferences.setBool(AppPrefsKeys.secureStorageV11Initialized, true);
      final network = _NoNetwork();
      await HttpOverrides.runWithHttpOverrides(
        () => runCommunityStatusTask(
          openStore: () async => store,
          verifyGate: (_, _) async =>
              fail('status request after session retirement'),
        ),
        network,
      );
      expect(network.calls, 0);
      await expectCompleted();
    },
  );

  test('a local SQL cut does not trigger another server revoke', () async {
    var serverCalls = 0;
    final client = CommunityAccountClient(
      supabaseUrl: 'https://example.invalid',
      publishableKey: 'fixture',
      client: MockClient((_) async {
        serverCalls++;
        return http.Response(
          jsonEncode({
            'protocol': 1,
            'grant_id': _id,
            'revoked': true,
            'already_revoked': false,
            'lineage_active': false,
          }),
          200,
        );
      }),
    );
    await CommunityReset.begin(store, _id, auth: auth, client: client);
    CommunityReset.pauseForegroundRetry();
    await store.db.execute(
      "CREATE TEMP TRIGGER cut_reset BEFORE DELETE ON context "
      "BEGIN SELECT RAISE(ABORT,'cut_sql'); END",
    );
    Future<bool> attempt() =>
        CommunityReset.attempt(store, auth: auth, client: client, force: true);
    expect(await attempt(), isFalse);
    final pending = await CommunityReset.pending(store);
    expect(pending, isNotNull);
    final cleanup = saved(await row());
    await startup(background: true);
    expect(await attempt(), isFalse);
    expect(serverCalls, 1);
    expect(saved(await row()), cleanup);
    expect(await CommunityReset.pending(store), pending);
    await store.db.execute('DROP TRIGGER cut_reset');
    await startup();
    expect(await CommunityReset.pending(store), isNull);
    await expectCompleted();
  });

  test(
    'Kakao unlink race preserves the new account session, context, connection and cache',
    () async {
      final old = jsonDecode(fixture[CommunityAuthService.sessionKey]!) as Map;
      final probe = await auth.confirmKakaoUnlink(
        old['user_id'] as String,
        old['login_instance'] as String?,
      );
      final newSession = jsonEncode({
        ...old,
        'user_id': '8c61c6a4-c120-4edc-ab0c-458e01fd40f9',
        'login_instance': '2f71322a-5ae5-44cf-aaf2-c1e6f3548c55',
      });
      final newConnection = jsonEncode({
        ...(jsonDecode(fixture[_connection]!) as Map),
        'connection_id': '769189a7-e770-4a89-b218-c751af827a0c',
      });
      storage.beforeConnectionDelete = () async {
        await secure.write(
          key: CommunityAuthService.sessionKey,
          value: newSession,
        );
      };
      await expectLater(
        writer.stopSharingAfterKakaoUnlink(probe),
        throwsA(
          isA<AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'auth_session_changed',
          ),
        ),
      );
      storage.beforeConnectionDelete = null;
      final newAccount = (await auth.strictSessionFingerprint())!;
      expect(newAccount, isNot(account));
      final binding = jsonDecode(newConnection) as Map;
      await store.setContext({
        'contributor_fingerprint': newAccount,
        for (final key in ['connection_id', 'dataset_key', 'writer_epoch'])
          key: binding[key],
      });
      final context = await store.activeContext();
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(_cache, '{"state":"ok"}');
      await secure.write(key: _connection, value: newConnection);
      expect(await v4(), SharedUploadObligations.outstanding);

      await startup(background: true);
      expect(saved(await row()), isNull);
      expect(
        await secure.read(key: CommunityAuthService.sessionKey),
        newSession,
      );
      expect(await secure.read(key: _connection), newConnection);
      expect(await store.activeContext(), context);
      expect(preferences.getString(_cache), '{"state":"ok"}');
      expect(transitions.calls, 0);
      expect(await v4(), SharedUploadObligations.idle);
    },
  );

  test(
    'a changed DB keeps the original ticket and reports a single diagnostic',
    () async {
      await cut(_Cut.sql);
      final original = await secure.readAll().then(Map<String, String>.of);
      final oldIncarnation = await store.meta('db_incarnation');
      store = await CommunityStore.open(
        path: '${root.path}/replacement/community.db',
        scopeRoot: '${root.path}/replacement/scope',
        factory: databaseFactoryFfi,
      );
      addTearDown(store.db.close);
      expect(await store.meta('db_incarnation'), isNot(oldIncarnation));
      final changes = await store.db.rawQuery('SELECT total_changes() n');
      await startup();
      expect(await store.db.rawQuery('SELECT total_changes() n'), changes);
      expect(await secure.readAll(), original);
      expect(await v4(), SharedUploadObligations.outstanding);
      expect(
        diagnostics.where(
          (line) => line.contains('"code":"consent_reset_database_changed"'),
        ),
        hasLength(1),
      );
      expect(latchRequests, 0);
    },
  );

  test(
    'new login keeps its session while the old context proves the old connection',
    () async {
      final binding = jsonDecode(fixture[_connection]!) as Map;
      await store.setContext({
        'contributor_fingerprint': account,
        for (final key in ['connection_id', 'dataset_key', 'writer_epoch'])
          key: binding[key],
      });
      await cut(_Cut.sql);
      final newSession = jsonEncode({
        ...jsonDecode(fixture[CommunityAuthService.sessionKey]!) as Map,
        'user_id': '8c61c6a4-c120-4edc-ab0c-458e01fd40f9',
        'login_instance': '2f71322a-5ae5-44cf-aaf2-c1e6f3548c55',
      });
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: newSession,
      );
      await startup();
      expect(await store.context(), isNull);
      expect(await secure.read(key: _connection), isNull);
      expect(
        await secure.read(key: CommunityAuthService.sessionKey),
        newSession,
      );
      expect(transitions.calls, 0);
      expect(await v4(), SharedUploadObligations.idle);
    },
  );

  test(
    'startup failure keeps the same ticket until a subsequent startup',
    () async {
      await cut(_Cut.connection);
      final original = saved(await row());
      var attempts = 0;
      storage.beforeConnectionDelete = () async {
        attempts++;
        throw StateError('resume_connection');
      };
      final foreground = CommunityGate(auth: auth, secureStorage: secure);
      addTearDown(foreground.dispose);
      await startup(gate: foreground);
      await startup(gate: foreground);
      expect(attempts, 1);
      expect(saved(await row()), original);
      expect(await v4(), SharedUploadObligations.outstanding);
      expect(
        diagnostics.where(
          (line) => line.contains('"code":"consent_reset_resume_failed"'),
        ),
        hasLength(1),
      );
      storage.beforeConnectionDelete = null;
      await startup(background: true);
      await expectCompleted();
    },
  );

  test(
    'a late replay cannot remove a newer cleanup or complete a newer withdrawal',
    () async {
      await cut(_Cut.connection, keep: true);
      final original = saved(await row(), keep: true)!;
      storage.beforeConnectionDelete = () async {
        storage.beforeConnectionDelete = null;
        await history.event(
          account,
          'consent_required',
          'local-revoke',
          localRevoke: true,
        );
        await history.beginResetCleanup(account, keepSession: true);
      };
      await startup();
      final after = await row();
      expect(saved(after, keep: true)!['id'], isNot(original['id']));
      expect(after['reset_completed_transition_count'], isNull);
      expect(await v4(), SharedUploadObligations.outstanding);
      await startup();
      expect(saved(await row(), keep: true), isNull);
      expect((await row())['reset_completed_transition_count'], isNull);
      expect(await v4(), SharedUploadObligations.outstanding);
    },
  );

  Future<Future<void> Function()> armedRestart() async {
    const original = {
      'verdict': 'not_eligible',
      'reason': 'control_family_lost',
      'planPhase': null,
      'planBound': null,
    };
    final requests = SharingRestartRequestStore(
      noBackupRoot: '${root.path}/no_backup',
    );
    final calls = <String>[];
    final database = (await store.meta('db_incarnation'))!;
    final transfer =
        jsonDecode(
              await File(
                'test/fixtures/transfer_evidence_v3.json',
              ).readAsString(),
            )
            as Map<String, dynamic>;
    transfer['decisive']['attestationSequence'] = 'present';
    transfer['sharedDbIncarnation'] = {
      'state': 'present',
      'value': database,
      'reason': 'read',
    };
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'transferEvidence':
          return {
            ...transfer,
            'sharedFiles': {
              for (final name in transferSharedFiles)
                name: name == 'databases/community.db'
                    ? {
                        'state': 'present',
                        'bytes': await File(store.db.path).length(),
                      }
                    : {'state': 'absent', 'bytes': null},
            },
          };
        case 'transferRestartEligibility':
          return original;
        case 'transferRestartInspectHistory':
          return {
            'original': original,
            'status': 'absent_family',
            'kind': 'no_plan',
            'sourceRef': 'a' * 64,
            'captureId': _id,
            'snapshotPath': store.db.path,
            'captureRetryPath': null,
          };
        case 'transferRestartConfirmHistory':
        case 'transferRestartUpdateHistory':
          final raw = (call.arguments as Map)['request'] as String;
          await requests.write(SharingRestartRecord.fromWire(jsonDecode(raw)));
          return call.method == 'transferRestartConfirmHistory' ? true : null;
        case 'transferRestartBeginHistory':
        case 'transferQuarantineMove':
          fail('Unfinished withdrawal reached ${call.method}');
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(DatabaseStorage.channel, null),
    );
    final service = SharingRestartService(
      android: true,
      requests: requests,
      startupDecision: () => const NotTransferred('original'),
      readFacts: () async => SharingRestartFacts(
        android: true,
        transferBlock: null,
        personalChange: TransferRead.absent,
        communityFile: TransferRead.present,
        dbIncarnation: RestartFactValue.present(database),
        authorityDbUuid: const RestartFactValue.absent(),
        deletionPending: TransferRead.absent,
        officialScopePending: TransferRead.absent,
        unlink: RestartUnlinkCheck.notChecked,
      ),
    );
    addTearDown(service.state.dispose);
    final offer = await service.evaluateForSharingSetup();
    expect(offer, isNotNull);
    await service.confirmSharedHistory(offer!, current: () => true);
    return () async {
      expect(await service.evaluateForSharingSetup(), isNull);
      final runner = TransferIntakeRunner(
        android: true,
        secure: secure,
        restartRequests: requests,
        readPersonalChange: () async => TransferRead.absent,
        sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
      );
      expect((await runner.run()).restart, isA<RestartStepNotApplied>());
      expect(
        (await requests.read() as RestartRequestPresent).record.outcome,
        SharedHistoryRestartRefusal.outstanding.wire,
      );
      expect(
        calls.where(
          (call) => const {
            'transferRestartBeginHistory',
            'transferQuarantineMove',
          }.contains(call),
        ),
        isEmpty,
      );
    };
  }

  test(
    'a cut still blocks setup and cold transfer before startup replay',
    () async {
      final expectBlocked = await armedRestart();
      await cut(_Cut.connection);
      await expectBlocked();
      await startup();
      await expectCompleted();
    },
  );

  test('a foreign context does not discharge the withdrawing login', () async {
    final expectBlocked = await armedRestart();
    final initialSession = fixture[CommunityAuthService.sessionKey]!;
    final login = jsonDecode(initialSession) as Map;
    final database = (await store.meta('db_incarnation'))!;
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': database,
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': login['user_id'],
      'login_instance': login['login_instance'],
    });
    final protection = ProtectionPort()..deny = true;
    transitions.delegate = ControllerSessionTransitions(
      AuthTransitionController(
        fence: AuthCommitFence(store: store, dbUuid: database),
        protection: protection,
      ),
    );
    final binding = jsonDecode(fixture[_connection]!) as Map;
    await store.setContext({
      'contributor_fingerprint': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      for (final key in ['connection_id', 'dataset_key', 'writer_epoch'])
        key: binding[key],
    });

    final client = CommunityAccountClient(
      supabaseUrl: 'https://example.invalid',
      publishableKey: 'fixture',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'protocol': 1,
            'grant_id': _id,
            'revoked': true,
            'already_revoked': false,
            'lineage_active': false,
          }),
          200,
        ),
      ),
    );
    await CommunityReset.begin(store, _id, auth: auth, client: client);
    CommunityReset.pauseForegroundRetry();
    await store.db.execute(
      "CREATE TEMP TRIGGER cut_reset BEFORE DELETE ON meta "
      "WHEN OLD.key = 'revoke_pending' "
      "BEGIN SELECT RAISE(ABORT,'cut_sql'); END",
    );
    expect(
      await CommunityReset.attempt(
        store,
        auth: auth,
        client: client,
        force: true,
      ),
      isFalse,
    );
    await store.db.execute('DROP TRIGGER cut_reset');
    final foreignContext = await store.context();
    expect(
      foreignContext?['contributor_fingerprint'],
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    );

    await startup();
    expect(
      await secure.read(key: CommunityAuthService.sessionKey),
      initialSession,
    );
    expect(await store.context(), foreignContext);
    expect(saved(await row()), isNotNull);
    expect(await v4(), SharedUploadObligations.outstanding);
    await expectBlocked();

    protection.deny = false;
    await startup(background: true);
    expect(await secure.read(key: CommunityAuthService.sessionKey), isNull);
    expect(await store.context(), foreignContext);
    expect(await secure.read(key: _connection), fixture[_connection]);
    expect(saved(await row()), isNull);
    expect(transitions.calls, 2);
    expect(
      (await row())['reset_completed_transition_count'],
      ((await row())['transitions'] as List).length,
    );
    expect(
      (await AuthCommitFence(
        store: store,
        dbUuid: database,
      ).readAuthority())?.phase,
      AuthPhase.loggedOut,
    );
  });

  Future<void> requestRawRetry() async {
    final sharing = SharingStatusService(store: store);
    await RawBackfillRuntime.start(store, () async => false, sharing: sharing);
    addTearDown(RawBackfillRuntime.stop);
    await RawBackfillRuntime.retry(sharing: sharing);
    expect(await store.meta('raw_backfill_retry'), 'true');
  }

  test(
    'raw retry after keep-session cleanup and reconsent remains outstanding',
    () async {
      final expectBlocked = await armedRestart();
      await cut(_Cut.connection, keep: true);
      await writer.recordConsentAccepted();
      await requestRawRetry();
      await startup();
      expect(saved(await row(), keep: true), isNull);
      expect(await store.meta('raw_backfill_retry'), 'true');
      expect(await v4(), SharedUploadObligations.outstanding);
      await expectBlocked();
    },
  );

  for (final beforeSecureProgress in [false, true]) {
    test(
      'SQL commit survives a cut before ${beforeSecureProgress ? "secure progress" : "connection deletion"}',
      () async {
        if (beforeSecureProgress) {
          storage.beforeWrite = (key, value) {
            if (key == ConsentHistory.key(account) &&
                value.contains('"sql_done"')) {
              throw StateError('cut_sql_progress');
            }
          };
          await expectLater(
            writer.softReset('account_removed', keepSession: true),
            throwsA(
              predicate(
                (error) => error.toString().contains('cut_sql_progress'),
              ),
            ),
          );
          storage.beforeWrite = null;
          expect(saved(await row(), keep: true)!['sql_done'], isNull);
          expect(await v4(), SharedUploadObligations.outstanding);
        } else {
          await cut(_Cut.connection, keep: true);
        }
        await requestRawRetry();
        await startup(background: true);
        expect(await store.meta('raw_backfill_retry'), 'true');
        expect(saved(await row(), keep: true), isNull);
        expect(await v4(), SharedUploadObligations.outstanding);
      },
    );
  }

  test(
    'completing the same withdrawal again keeps work queued after its SQL commit',
    () async {
      await cut(_Cut.connection, keep: true);
      await requestRawRetry();
      await writer.softReset('account_removed', keepSession: true);
      expect(await store.meta('raw_backfill_retry'), 'true');
      expect(saved(await row(), keep: true), isNull);
      expect(await v4(), SharedUploadObligations.outstanding);
    },
  );

  test(
    'G4 reconsent after failed replay preserves the new login and all shared state',
    () async {
      var revokeCalls = 0;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://example.invalid',
        publishableKey: 'fixture',
        client: MockClient((_) async {
          revokeCalls++;
          return http.Response(
            jsonEncode({
              'protocol': 1,
              'grant_id': _id,
              'revoked': true,
              'already_revoked': false,
              'lineage_active': false,
            }),
            200,
          );
        }),
      );
      await CommunityReset.begin(store, _id, auth: auth, client: client);
      CommunityReset.pauseForegroundRetry();
      await store.db.execute(
        "CREATE TEMP TRIGGER cut_reset BEFORE DELETE ON context "
        "BEGIN SELECT RAISE(ABORT,'cut_sql'); END",
      );
      Future<bool> attempt() => CommunityReset.attempt(
        store,
        auth: auth,
        client: client,
        force: true,
      );
      expect(await attempt(), isFalse);
      await startup();
      await store.db.execute('DROP TRIGGER cut_reset');
      expect(saved(await row()), isNotNull);
      expect(await CommunityReset.pending(store), isNotNull);

      await writer.recordConsentAccepted();
      await history.event(
        account,
        'ok',
        'server-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: _id,
      );
      expect(await attempt(), isFalse);
      expect(revokeCalls, 1);
      final login =
          jsonDecode(fixture[CommunityAuthService.sessionKey]!) as Map;
      final newSession = jsonEncode({
        ...login,
        'login_instance': '2f71322a-5ae5-44cf-aaf2-c1e6f3548c55',
      });
      final binding = {
        ...(jsonDecode(fixture[_connection]!) as Map),
        'connection_id': '769189a7-e770-4a89-b218-c751af827a0c',
      };
      final newConnection = jsonEncode(binding);
      await secure.write(
        key: CommunityAuthService.sessionKey,
        value: newSession,
      );
      await secure.write(key: _connection, value: newConnection);
      await store.setContext({
        'contributor_fingerprint': account,
        for (final key in ['connection_id', 'dataset_key', 'writer_epoch'])
          key: binding[key],
      });
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cache, '{"state":"ok"}');
      final local = await store.localDatasetId();
      await store.transaction((tx) async {
        await tx.insert('source_journal', {
          'event_id': _id,
          'project_namespace': binding['project_namespace'],
          'local_dataset_id': local,
          'dataset_key': binding['dataset_key'],
          'source_report_id': 'new-report',
          'source_revision': await store.nextRevision(tx),
          'event_type': 'created',
          'captured_at': '2026-12-01T00:00:00Z',
          'capture_trigger': 'sync',
          'schema_version': 1,
          'parser_version': 1,
          'payload_json': '{}',
          'payload_sha256': 'a' * 64,
          'eligible': 1,
          'contributor_fingerprint': account,
          'connection_id': binding['connection_id'],
          'writer_epoch': binding['writer_epoch'],
          'consent_grant_id': _id,
          'personal_save_state': 'saved',
        });
        await tx.insert('outbox', {
          'event_id': _id,
          'state': 'pending',
          'enqueued_trigger': 'sync',
          'enqueued_at': '2026-12-01T00:00:00Z',
        });
      });
      final context = await store.activeContext();
      final outbox = await store.db.query('outbox');
      await startup();
      expect(await CommunityReset.pending(store), isNull);
      expect(saved(await row()), isNull);
      expect((await row())['reset_completed_transition_count'], isNull);
      expect(await store.activeContext(), context);
      expect(await store.db.query('outbox'), outbox);
      expect(
        await secure.read(key: CommunityAuthService.sessionKey),
        newSession,
      );
      expect(await secure.read(key: _connection), newConnection);
      expect(prefs.getString(_cache), '{"state":"ok"}');
      expect(transitions.calls, 0);
      expect(await v4(), SharedUploadObligations.outstanding);
    },
  );

  test(
    'malformed SQL phase keeps the cleanup unreadable and untouched',
    () async {
      await cut(_Cut.connection);
      final current = await row();
      saved(current)!['sql_done'] = true;
      await secure.write(
        key: ConsentHistory.key(account),
        value: jsonEncode(current),
      );
      expect(await v4(), SharedUploadObligations.unknown);
      await startup();
      expect(await row(), current);
      expect(await v4(), SharedUploadObligations.unknown);
    },
  );

  test('retirement cannot install an unprepared auth product', () async {
    await cut(_Cut.session);
    AuthCommitFenceBindings.sessionTransitions = null;
    final priorBootstrap = AuthCommitFenceBindings.productBootstrap;
    final priorInvoker = AuthControlWiring.invoker;
    addTearDown(() {
      AuthCommitFenceBindings.productBootstrap = priorBootstrap;
      AuthControlWiring.invoker = priorInvoker;
    });
    var calls = 0;
    var opens = 0;
    AuthControlWiring.invoker = (method, args) async {
      calls++;
      throw StateError('unexpected native bootstrap: $method');
    };
    registerM1fAuthProduct(
      openStore: () async {
        opens++;
        return store;
      },
    );
    await startup();
    expect(saved(await row()), isNotNull);
    expect(
      await secure.read(key: CommunityAuthService.sessionKey),
      fixture[CommunityAuthService.sessionKey],
    );
    expect(await v4(), SharedUploadObligations.outstanding);
    await expectLater(
      AuthControlSharing.withResetRetirement(
        () async => true,
        () => AuthProductLifecycle.ensureInstalled(),
      ),
      throwsA(
        isA<AuthFenceWait>().having(
          (e) => e.code,
          'code',
          'sharing_status_unavailable',
        ),
      ),
    );
    expect(AuthCommitFenceBindings.sessionTransitions, isNull);
    expect(calls, 0);
    expect(opens, 0);
  });

  // Issue #56 / D509 §5-1 ②: first cleanup fails in-process -> re-consent
  // without restart -> second local revoke completes cleanly without inheriting
  // the stale transition count from the superseded cleanup slot.
  const otherGrant = '22222222-2222-4222-8222-222222222222';
  test(
    'same-process failed cleanup superseded by re-consent does not poison a later withdrawal',
    () async {
      // Cut right after SQL commit, before secure sql_done is written, so both
      // the secure cleanup slot and the SQL receipt exist when re-consent occurs.
      storage.beforeWrite = (key, value) {
        if (key == ConsentHistory.key(account) &&
            value.contains('"sql_done"')) {
          throw StateError('cut_sql_progress');
        }
      };
      await expectLater(
        writer.softReset('account_removed', keepSession: true),
        throwsA(
          predicate((e) => e.toString().contains('cut_sql_progress')),
        ),
      );
      storage.beforeWrite = null;
      final stale = saved(await row(), keep: true)!;
      final staleReceiptKey = '${ConsentHistory.resetSqlReceiptPrefix}$account:keep';
      expect(await store.meta(staleReceiptKey), isNotNull);
      expect(await v4(), SharedUploadObligations.outstanding);

      // Re-consent in the same process (no restart / no resumeCleanupAtStartup).
      await writer.recordConsentAccepted();
      await history.event(
        account,
        'ok',
        'server-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: otherGrant,
      );

      // Second local revoke and cleanup in the same process.
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        grant: otherGrant,
        localRevoke: true,
      );
      await writer.softReset('account_removed', keepSession: true);

      final finished = await row();
      final transitions = finished['transitions'] as List;
      expect(saved(finished, keep: true), isNull);
      expect(finished['reset_completed_transition_count'], transitions.length);
      expect(
        finished['reset_completed_transition_count'],
        greaterThan(stale['count'] as int),
      );
      expect(await store.meta(staleReceiptKey), isNull);
      expect(await v4(), SharedUploadObligations.idle);
    },
  );

  test(
    'cross-policy superseded cleanup slot is discarded on a later withdrawal',
    () async {
      await cut(_Cut.connection, keep: false);
      expect(saved(await row(), keep: false), isNotNull);
      await writer.recordConsentAccepted();
      await history.event(
        account,
        'ok',
        'server-status',
        status: {
          'consent': {'state': 'active'},
        },
        grant: otherGrant,
      );
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        grant: otherGrant,
        localRevoke: true,
      );
      await writer.softReset('account_removed', keepSession: true);
      final finished = await row();
      expect(saved(finished, keep: false), isNull);
      expect(saved(finished, keep: true), isNull);
      expect(await v4(), SharedUploadObligations.idle);
    },
  );

  test(
    'retry without re-consent preserves prior cleanup id and transition count',
    () async {
      await cut(_Cut.connection, keep: true);
      final original = saved(await row(), keep: true)!;
      final retry = await history.beginResetCleanup(account, keepSession: true);
      expect(retry, isNotNull);
      expect(retry!.id, original['id']);
      expect(retry.transitionCount, original['count']);
      expect(saved(await row(), keep: true), original);
    },
  );

  // Opus plan review item 9: acceptedExplicitly alone (without a server-confirmed
  // transition row) followed by a second local revoke remains fail-closed
  // (resetWasSupersededByConsent returns false -> V4 stays outstanding).
  test(
    'acceptedExplicitly without an active transition stays conservatively outstanding after a second revoke',
    () async {
      await cut(_Cut.connection, keep: true);
      await history.acceptedExplicitly(account);
      await history.event(
        account,
        'consent_required',
        'local-revoke',
        grant: otherGrant,
        localRevoke: true,
      );
      await writer.softReset('account_removed', keepSession: true);
      expect(saved(await row(), keep: true), isNull);
      expect((await row())['reset_completed_transition_count'], isNull);
      expect(await v4(), SharedUploadObligations.outstanding);
    },
  );
}
