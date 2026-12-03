// This entry point is launched by the v2 process-cut driver. The Flutter test
// process can die while Android OWNER and the durable fixture stores persist.
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/recovery_host_generation.dart';
import '../../community/fake_account.dart';

Map<String, Object?> _read(File file) =>
    (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>();

void _save(File target, Map<String, Object?> values) {
  final tmp = File('${target.path}.new');
  tmp.writeAsStringSync(jsonEncode(values), flush: true);
  tmp.renameSync(target.path);
}

final class _Checkpoints {
  _Checkpoints(this.root, this.cut);
  final Directory root;
  final String? cut;
  late final int nativePid;

  void hit(String point, [Map<String, Object?> details = const {}]) {
    if (point != cut) return;
    _save(File('${root.path}/dart-cut.json'), {
      ...details,
      'point': point,
      'pid': pid,
      'nativePid': nativePid,
    });
    Process.killPid(pid, ProcessSignal.sigkill);
    throw StateError('fixture process was not terminated');
  }
}

class _FixturePaths extends PathProviderPlatform {
  _FixturePaths(this.root);
  final Directory root;
  String directory(String name) {
    final directory = Directory('${root.path}/$name')
      ..createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => directory('no_backup/dart-cache');
  @override
  Future<String?> getApplicationSupportPath() async =>
      directory('dart-support');
  @override
  Future<String?> getApplicationDocumentsPath() async =>
      directory('app_flutter');
}

class _DurablePrefs extends InMemorySharedPreferencesStore {
  _DurablePrefs(this.file, this.checkpoints)
    : super.withData(_read(file).cast<String, Object>());
  final File file;
  final _Checkpoints checkpoints;

  @override
  Future<bool> remove(String key) async {
    final removed = await super.remove(key);
    _save(file, await getAll());
    checkpoints.hit('prefs_key_reset');
    return removed;
  }
}

class _DurableSecure extends FlutterSecureStorage {
  _DurableSecure(this.file, this.checkpoints);
  final File file;
  final _Checkpoints checkpoints;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _read(file)[key] as String?;

  @override
  Future<Map<String, String>> readAll({
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _read(file).cast<String, String>();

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
    final data = _read(file);
    if (value == null) {
      data.remove(key);
    } else {
      data[key] = value;
    }
    _save(file, data);
    if (key.startsWith('sr_transfer_quarantine_v1:')) {
      checkpoints.hit('secure_copy');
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
    final data = _read(file)..remove(key);
    _save(file, data);
    checkpoints.hit('secure_key_reset');
  }
}

class _ActivationPort implements CreationActivationPort {
  const _ActivationPort(this.actual, this.checkpoints);
  final FileCreationActivationPort actual;
  final _Checkpoints checkpoints;

  @override
  Future<OwnerCreationGuard> acquire({
    required String logicalStore,
    required String controlBootstrap,
  }) async => _Guard(
    await actual.acquire(
      logicalStore: logicalStore,
      controlBootstrap: controlBootstrap,
    ),
    checkpoints,
  );
}

class _Guard implements OwnerCreationGuard {
  const _Guard(this.actual, this.checkpoints);
  final OwnerCreationGuard actual;
  final _Checkpoints checkpoints;

  Future<CreationRecordObservation> after(
    String point,
    Future<CreationRecordObservation> call,
  ) async {
    final seen = await call;
    checkpoints.hit(point, {
      'creationOperationId': seen.creationOperationId,
      'dbUuid': seen.dbUuid,
      'ledgerEpoch': seen.binding?.toRecordValue()['ledgerEpoch'],
    });
    return seen;
  }

  @override
  Future<CreationRecordObservation> observe() => actual.observe();
  @override
  Future<CreationRecordObservation> pinActivating(
    CreationActivationBinding binding,
  ) => after('activation_pin', actual.pinActivating(binding));
  @override
  Future<CreationRecordObservation> commitSqlActivated() =>
      after('activation_sql', actual.commitSqlActivated());
  @override
  Future<CreationRecordObservation> persistExternalActivated() =>
      after('activation_record', actual.persistExternalActivated());
  @override
  Future<void> release() => actual.release();
}

void main({Future<void> Function(CommunityStore, Directory)? afterBind}) {
  TestWidgetsFlutterBinding.ensureInitialized();
  final folder = Platform.environment['SR_V4_DART_ROOT'];
  final screenBuild = Platform.environment['SR_V4_HISTORICAL_SCREEN'];
  Future<void> run(WidgetTester? tester) async {
    final root = Directory(folder!);
    final checkpoints = _Checkpoints(
      root,
      Platform.environment['SR_V4_DART_CUT'],
    );
    final host = await RecoveryHostGeneration.start(root);
    addTearDown(host.close);
    final layout = (await host.command({'op': 'd370_alias_layout'}))!;
    final noBackup = layout['noBackup'] as String;
    final databases = layout['databases'] as String;
    expect(
      (await host.command({'op': 'attestation_attach'}))?['restartPort'],
      true,
    );
    expect((await host.command({'op': 'storage_attach'}))?['attached'], true);
    checkpoints.nativePid =
        (await host.command({'op': 'snapshot'}))!['hostPid'] as int;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final channels = <String>[];
    final previousPrefs = SharedPreferencesStorePlatform.instance;
    final previousPaths = PathProviderPlatform.instance;
    final previousInstallation = InstallationIdentityPort.genesisReadForTest;
    InstallationIdentityPort.genesisReadForTest = null;
    PathProviderPlatform.instance = _FixturePaths(root);
    SharedPreferencesStorePlatform.instance = _DurablePrefs(
      File('${root.path}/fixture-prefs.json'),
      checkpoints,
    );
    DatabaseStorage.debugNativeBridge = true;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    OwnershipBroker.resetEngineForTest();
    CreationScopeRoots.debugReset();
    addTearDown(() {
      SharedPreferencesStorePlatform.instance = previousPrefs;
      PathProviderPlatform.instance = previousPaths;
      InstallationIdentityPort.genesisReadForTest = previousInstallation;
      messenger.setMockMethodCallHandler(DatabaseStorage.channel, null);
      messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
      DatabaseStorage.debugNativeBridge = false;
      debugDefaultTargetPlatformOverride = null;
      MainProcessTransferEvidence.resetForTest();
      CreationScopeRoots.debugReset();
    });
    messenger.setMockMethodCallHandler(DatabaseStorage.channel, (call) async {
      channels.add(call.method);
      final result = (await host.command({
        'op': 'storage_call',
        'method': call.method,
        'args': call.arguments ?? <String, Object?>{},
      }))!;
      if (result['storageError'] case final String code) {
        channels.add(code);
        final details = result['details'];
        if (details is Map && details['error'] is String) {
          channels.add(details['error'] as String);
        }
        if (call.method == 'holdExclusiveLock') {
          final path = (call.arguments as Map)['path'] as String;
          channels.add('parent_exists=${File(path).parent.existsSync()}');
        }
        throw PlatformException(code: code, details: result['details']);
      }
      return result.containsKey('value') ? result['value'] : result;
    });
    messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, (
      call,
    ) async {
      channels.add(call.method);
      if (call.method == 'inspectExistingInstallation' ||
          call.method == 'ensureInstallationForAdoption') {
        return host.command({'op': 'd370_installation'});
      }
      final op = switch (call.method) {
        'authLockSessionAcquire' => 'd370_auth_acquire',
        'authLockSessionRelease' => 'd370_auth_release',
        _ => throw MissingPluginException(call.method),
      };
      return (await host.command({
        'op': op,
        'lease': (call.arguments as Map)['lease_id'],
      }))?['value'];
    });
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(databases);
    final secure = _DurableSecure(
      File('${root.path}/fixture-secure.json'),
      checkpoints,
    );
    final requests = SharingRestartRequestStore(noBackupRoot: noBackup);
    FlutterSecureStorage.setMockInitialValues({});
    final f6 = await TransferIntakeRunner(
      android: true,
      restartRequests: requests,
      secure: secure,
    ).run();
    final failure = f6.failure;
    expect(
      failure,
      isNull,
      reason:
          '${failure is SharingRestartStepFailure ? failure.cause : failure.runtimeType} ${channels.join(' ')}',
    );
    expect(f6.decision, isA<NotTransferred>());
    MainProcessTransferEvidence.record(f6);
    if (tester != null) {
      final offer = find.byKey(const Key('sharingSetupRestart'));
      final auth = StubAuthService();
      final gate = CommunityGate(
        config: testAuthConfig(),
        accountClient: FakeAccountServer(
          status: () => statusJson(consentState: 'none'),
        ).accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'fixture',
      );
      gate.publishSharingStartup(SharingStartupPhase.ready);
      addTearDown(gate.dispose);
      final service = SharingRestartService(android: true, requests: requests);
      // The same smoke test is copied to the pinned baseline worktree. Its
      // SharingSetupScreen had no restart service constructor argument.
      final screen =
          Function.apply(SharingSetupScreen.new, [], {
                #auth: auth,
                #gate: gate,
                #officialUsername: 'fixture',
                if (screenBuild == 'candidate') #restart: service,
              })
              as SharingSetupScreen;
      await tester.pumpWidget(MaterialApp(home: screen));
      final seconds = Stopwatch()..start();
      while (seconds.elapsed < const Duration(seconds: 8)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
        if (screenBuild == 'candidate' && offer.evaluate().isNotEmpty) break;
      }
      expect(await requests.read(), isA<RestartRequestAbsent>());
      if (screenBuild == 'baseline') {
        expect(offer, findsNothing);
        expect(find.text('공유 새로 시작'), findsNothing);
        final client = CampaignControlClient(
          host.invoke,
          newRequestId: controlV2NewNonce,
        );
        final status = (await host.command({'op': 'status'}))!;
        final attempted = await AuthControlBootstrap(
          client: client,
          newId: controlV2NewNonce,
          firstBind: ActivationFirstBind(
            owner: FileCreationActivationPort(
              scopeRoot: '$noBackup/creation-scope',
            ),
            identity: FileCreationIdentityReader(
              logicalStore: '$databases/community.db',
              scopeRoot: '$noBackup/creation-scope',
            ),
          ),
          bootstrapDb: () async =>
              throw StateError('baseline reached local bind'),
        ).run(endCapabilityOnFailure: true);
        expect(attempted.status, isNot(ControlBootstrapStatus.ran));
        expect((status['data'] as Map?)?['boundDbUuid'], isNull);
        _save(File('${root.path}/historical-screen.json'), {
          'offer': false,
          'nativeStatus': status['code'],
          'bootstrap': attempted.status.name,
          'bindReason': attempted.reason,
        });
      } else {
        expect(offer, findsOneWidget, reason: channels.join(' '));
        await tester.ensureVisible(offer);
        await tester.tap(offer);
        await tester.pumpAndSettle();
        await tester.tap(find.text('새로 시작'));
        final deadline = Stopwatch()..start();
        var read = await requests.read();
        while (read is RestartRequestAbsent &&
            deadline.elapsed < const Duration(seconds: 8)) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
          read = await requests.read();
        }
        expect(read, isA<RestartRequestPresent>());
        expect(
          (read as RestartRequestPresent).record.state,
          SharingRestartRequestState.requested,
        );
        _save(File('${root.path}/historical-screen.json'), {
          'offer': true,
          'requested': true,
        });
      }
      await tester.pumpWidget(const SizedBox.shrink());
      return;
    }
    expect(
      (await requests.read() as RestartRequestPresent).record.state,
      SharingRestartRequestState.applied,
    );

    final path = '$databases/community.db';
    final scope = '$noBackup/creation-scope';
    final store = await CommunityStore.open(path: path, scopeRoot: scope);
    addTearDown(() => CommunityStore.closeForTest(path));
    final identity = FileCreationIdentityReader(
      logicalStore: path,
      scopeRoot: scope,
    );
    final original = await identity.readCurrent() as CreationIdentityPresent;
    final client = CampaignControlClient((method, args) async {
      final reply = await host.invoke(method, args);
      final business = reply?['reply'] ?? reply;
      if (method == 'executeRequest' &&
          business is Map &&
          business['businessMethod'] == 'bootstrapDbVerified' &&
          checkpoints.cut == 'bind_reply_lost') {
        final snapshot = (await host.command({'op': 'snapshot'}))!;
        checkpoints.hit('bind_reply_lost', {
          'dbUuid': original.dbUuid,
          'creationOperationId': original.creationOperationId,
          'ledgerEpoch': (snapshot['ledger'] as Map)['ledgerEpoch'],
        });
      }
      return reply;
    }, newRequestId: controlV2NewNonce);
    final bootstrap = await AuthControlBootstrap(
      client: client,
      newId: controlV2NewNonce,
      firstBind: ActivationFirstBind(
        owner: _ActivationPort(
          FileCreationActivationPort(scopeRoot: scope),
          checkpoints,
        ),
        identity: identity,
      ),
      bootstrapDb: () => AuthControlWiring.ensureDbIncarnation(store),
    ).run(endCapabilityOnFailure: true);
    expect(
      bootstrap.status,
      ControlBootstrapStatus.ran,
      reason: bootstrap.reason,
    );
    final status = await client.status();
    expect(status.code, 'Ready');
    expect(status.data['boundDbUuid'], original.dbUuid);
    final observed = await identity.readCurrent() as CreationIdentityPresent;
    expect(observed.creationOperationId, original.creationOperationId);
    expect(observed.dbUuid, original.dbUuid);
    expect((await secure.readAll()).containsKey('community_session_v1'), false);
    final id =
        (await requests.read() as RestartRequestPresent).record.restartId;
    expect(
      (await secure.readAll()).containsKey(
        'sr_transfer_quarantine_v1:$id:community_session_v1',
      ),
      true,
    );
    expect((await secure.readAll())['private-fixture'], 'personal');
    if (afterBind != null) await afterBind(store, root);
    _save(File('${root.path}/dart-result.json'), {
      'dbUuid': original.dbUuid,
      'creationOperationId': original.creationOperationId,
      'ledgerEpoch': status.data['ledgerEpoch'],
      'pid': pid,
    });
  }

  if (screenBuild != null) {
    testWidgets('historical writer sharing setup', (tester) async {
      try {
        await tester.runAsync(() => run(tester));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  } else {
    test(
      'actual restart startup and activation actor',
      () => run(null),
      skip: folder == null ? 'requires the v4 process-cut driver' : false,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  }
}
