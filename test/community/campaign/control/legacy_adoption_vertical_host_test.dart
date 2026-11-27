// H vertical (D265/D268/D270/D271) on the actual Android-channel host (real CampaignControl plugin): the product
// order (first status; on BootstrapRequired [approveHeldLegacyStore]; ordinary bootstrap whose store step runs
// [adoptUnrecordedStore]; first bind through [ActivationFirstBind]) over a real pre-4.9 community store
// opened by CommunityStore.open, OWNER's actual intake reader and recorder, F6's main-process outcome and the
// native installation ID read through the attestation channel.
// Accepted (D268): an empty control file (D228), a v2.7.5 never-bound row (D244) and that row with the v2.7.5
// incarnation (D246, D kept). Refused: a shared trace, an unresolved or transferred F6 intake. Regressions: a new
// install and an already-bound ledger adopt nothing.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/auth/bootstrap_first_bind.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_store.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_activation_port.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../../support/auth_product_host_fixture.dart';

const _install = '99999999-9999-4999-8999-999999999999';
const _v275D = '66666666-6666-4666-8666-666666666666';

TransferEvidence _neverTransferred() => TransferEvidence(
  sharedFiles: {for (final f in transferSharedFiles) f: TransferRead.absent},
  sharedPrefsKeys: TransferRead.absent,
  nativeControlFamily: TransferRead.absent,
  ownerCreationRecord: TransferRead.absent,
  attestationSequence: TransferRead.absent,
  nativeWorkState: TransferRead.absent,
  ledger: TransferLedger.neverBound,
  cRowMismatch: TransferRead.absent,
  personalAccountChange: TransferRead.absent,
  quarantine: TransferQuarantineState.none,
  quarantineId: null,
  quarantinePhase: null,
  sharedDbIncarnation: const TransferIncarnation(
    TransferRead.absent,
    null,
    'noSharedDb',
  ),
);

class _RefreshObserver extends CommunityGate {
  _RefreshObserver(CommunityAuthConfig config, CommunityAuthService auth)
    : super(
        config: config,
        auth: auth,
        appMode: () => 'standalone',
        configStatus: () => 'ok',
      );
  final refreshes = <bool>[];

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes.add(silent);
    return state;
  }
}

class _FixturePaths extends PathProviderPlatform {
  _FixturePaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => '$root/docs';

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

Future<Object?> _phaseAfterIndependentOpen(String database, String scopeRoot) =>
    Isolate.run(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await CommunityStore.open(path: database, scopeRoot: scopeRoot);
      await CommunityStore.closeForTest(database);
      final file = await CreationScopeRecord.fileFor(
        database,
        scopeRoot: scopeRoot,
      );
      return CreationScopeRecord.decode(await file.readAsString())?['phase'];
    });

Future<void> _openInNewFlutterProcess(String database, String scope) async {
  final root = Platform.environment['FLUTTER_ROOT'] ??
      Platform.resolvedExecutable.split('/bin/cache/artifacts/engine/').first;
  final run = await Process.run(
    '$root/bin/flutter',
    ['test', '--no-pub', 'test/support/legacy_publication_open_child.dart'],
    environment: {
      'SR_LEGACY_PUBLICATION_DATABASE': database,
      'SR_LEGACY_PUBLICATION_SCOPE': scope,
    },
  );
  expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
}

enum _Native { emptyFile, v275Row, none }

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late String path, scope, personalPath;
  late Directory docs, recovery;
  bool? androidOwner;
  CommunityAuthConfig? legacyConfig;
  late AuthProductHostFixture host;
  const attestation = MethodChannel('com.fentanest.mysafetyreport/attestation');
  // A fresh host process per case, booted outside the case's 30 s window (see PrebootedAndroidChannelHosts).
  final hosts = PrebootedAndroidChannelHosts.register();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    androidOwner = null;
    legacyConfig = null;
    OwnershipBroker.resetEngineForTest();
    MainProcessTransferEvidence.resetForTest();
    dir = await Directory.systemTemp.createTemp('legacy-vertical-');
    await databaseFactory.setDatabasesPath(dir.path);
    path = '${dir.path}/community.db';
    scope = '${dir.path}/scope';
    docs = await Directory('${dir.path}/docs').create();
    recovery = await Directory('${dir.path}/recovery').create();
    // v2.7.5 required-setup screen leaves only the §5.0 neutral gate value.
    SharedPreferences.setMockInitialValues({
      'community_gate_cache_v1': jsonEncode({
        'state': 'mode_unselected',
        'owner': null,
        'last_success_at': null,
        'verified_at': 0,
      }),
    });
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb().catchError((_) {});
    personalPath = await LocalDbService.getDbPath();
    final personal = await databaseFactory.openDatabase(personalPath);
    await personal.execute(
      'CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT)',
    );
    await personal.close();
    // The native installation port (attestation plugin, D270): Present at the adoption boundary.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          attestation,
          (call) async => switch (call.method) {
            'authLockSessionAcquire' => true,
            'inspectExistingInstallation' || 'ensureInstallationForAdoption' =>
              {'status': 'present', 'installId': _install},
            _ => null,
          },
        );
    host = await hosts.take();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(attestation, null);
    await host.dispose();
    try {
      await CommunityStore.closeForTest(path);
    } catch (_) {}
    await LocalDbService.closeDb().catchError((_) {});
    MainProcessTransferEvidence.resetForTest();
    await dir.delete(recursive: true);
  });

  /// The native control family in the host's noBackupFilesDir, before the first native call.
  Future<void> seedNative(_Native kind) async {
    final control = '${host.host.directory.path}/campaign_control_v1.db';
    switch (kind) {
      case _Native.none:
        return;
      case _Native.emptyFile:
        File(control).writeAsBytesSync(const []);
      case _Native.v275Row:
        // The v2.7.5 app-start row (bootstrap failed, never bound): CampaignLedger schema 1 shape.
        final db = await databaseFactoryFfi.openDatabase(control);
        await db.execute(
          'CREATE TABLE control(id TEXT PRIMARY KEY NOT NULL,body TEXT NOT NULL)',
        );
        await db.insert('control', {
          'id': '1',
          'body': jsonEncode({
            'schemaVersion': 1,
            'ledgerEpoch': controlV2NewNonce(),
            'nextSeq': 1,
            'barrierGeneration': 0,
            'evaluationReqSeq': 0,
            'evaluationDoneSeq': 0,
            'controlRetryCount': 0,
            'resetState': 'Ready',
            'processEpoch': controlV2NewNonce(),
            'health': 'Ready',
            'lastRecovery': {'participants': 0, 'permits': 0, 'barriers': 0},
          }),
        });
        await db.close();
    }
  }

  /// A pre-4.9 community.db as the intake reader sees it in the product: CommunityStore.open first migrates a
  /// v2.7.5 file to the current schema, so the store is created by CommunityStore.open and then stripped of the
  /// creation artifacts a pre-4.9 DB never had (OWNER record, SQL creation receipt, db_incarnation). D246 adds
  /// back the incarnation the v2.7.5 bootstrap wrote. Reopening an existing file runs no genesis.
  Future<CommunityStore> legacyStore({String? incarnation}) async {
    await CommunityStore.open(path: path, scopeRoot: scope);
    final recordFile = await CreationScopeRecord.fileFor(
      await CreationScopeRecord.canonicalize(path),
      scopeRoot: scope,
    );
    await CommunityStore.closeForTest(path);
    recordFile.deleteSync();
    final db = await databaseFactoryFfi.openDatabase(path);
    await db.delete(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['creation_receipt', 'db_incarnation'],
    );
    if (incarnation != null) {
      await db.insert('meta', {'key': 'db_incarnation', 'value': incarnation});
    }
    // The context row v2.7.5's required-setup screen leaves (§5.0 neutral): single, inactive, no identity.
    await db.delete('context');
    await db.insert('context', {
      'id': 1,
      'state': 'inactive',
      'inactive_reason': 'mode_unselected',
    });
    await db.close();
    return CommunityStore.open(path: path, scopeRoot: scope);
  }

  void f6(TransferDecision decision) => MainProcessTransferEvidence.record(
    TransferIntakeOutcome(decision, evidence: _neverTransferred()),
  );

  FileCreationIdentityReader identity(CommunityStore store) =>
      FileCreationIdentityReader(
        logicalStore: store.path,
        scopeRoot: store.creationScopeRoot,
      );
  OwnerLegacyIntakeReader owner() => OwnerLegacyIntakeReader(
    personalDbPath: personalPath,
    authConfig: legacyConfig,
    documentsDir: docs.path,
    accountRecoveryRoot: recovery,
    androidOwnerForTest: androidOwner == null ? null : () async => androidOwner!,
  );

  /// The product bootstrap's order (auth_control_adapters productBootstrap): the first status; on
  /// BootstrapRequired the held legacy store is adopted and approved and status is read again; a never-bound
  /// ledger then runs the ordinary bootstrap whose store step adopts an unrecorded store before reading D.
  Future<ControlBootstrapResult?> productRun(CommunityStore store) async {
    ControlReply status;
    try {
      status = await host.client.status();
    } on ControlError catch (error) {
      if (error.code != 'BootstrapRequired') rethrow;
      await approveHeldLegacyStore(
        transport: host.client.transport,
        logicalStore: store.path,
        scopeRoot: store.creationScopeRoot,
        identity: identity(store),
        native: ObservedNativeLegacyIntake(host.client.transport),
        owner: owner(),
        transfer: const MainProcessTransferEvidence(),
        recorder: FileLegacyAdoptionRecorder(
          scopeRoot: store.creationScopeRoot,
        ),
        newId: controlV2NewNonce,
      );
      status = await host.client.status();
    }
    final opened = status.data;
    if (opened['boundDbUuid'] != null) return null;
    return AuthControlBootstrap(
      client: host.client,
      newId: controlV2NewNonce,
      firstBind: ActivationFirstBind(
        owner: FileCreationActivationPort(scopeRoot: store.creationScopeRoot),
        identity: identity(store),
      ),
      bootstrapDb: () async {
        await adoptUnrecordedStore(
          nativeStatus: opened,
          logicalStore: store.path,
          identity: identity(store),
          native: ObservedNativeLegacyIntake(host.client.transport),
          owner: owner(),
          transfer: const MainProcessTransferEvidence(),
          recorder: FileLegacyAdoptionRecorder(
            scopeRoot: store.creationScopeRoot,
          ),
        );
        return AuthControlWiring.ensureDbIncarnation(store);
      },
    ).run(endCapabilityOnFailure: true);
  }

  Future<Map<String, Object?>?> record(CommunityStore store) async {
    final file = await CreationScopeRecord.fileFor(
      await CreationScopeRecord.canonicalize(store.path),
      scopeRoot: store.creationScopeRoot,
    );
    return file.existsSync()
        ? CreationScopeRecord.decode(file.readAsStringSync())
        : null;
  }

  Future<void> expectBoundToRecord(CommunityStore store, String origin) async {
    final result = (await productRun(store))!;
    expect(result.status, ControlBootstrapStatus.ran, reason: result.reason);
    final status = await host.client.status();
    final d = await store.meta('db_incarnation');
    expect(
      status.data['boundDbUuid'],
      d,
      reason: 'native binds the adopted D = meta.db_incarnation',
    );
    final r = (await record(store))!;
    expect(r['origin'], origin);
    expect(r['phase'], 'ACTIVATED');
    expect(r['dbUuid'], d);
    expect(r['installationId'], _install);
    final receipt = jsonDecode((await store.meta('creation_receipt'))!) as Map;
    expect(receipt['phase'], 'activated');
    expect(receipt['dbUuid'], d);
  }

  group('accepted (D268): adopt → native approval → ordinary first bind', () {
    test('D228 empty control file', () async {
      await seedNative(_Native.emptyFile);
      final store = await legacyStore();
      f6(const NotTransferred('no shared content'));
      await expectBoundToRecord(store, 'legacy_empty_exception');
    });

    test('D244 v2.7.5 never-bound row', () async {
      await seedNative(_Native.v275Row);
      final store = await legacyStore();
      f6(const NotTransferred('no shared content'));
      await expectBoundToRecord(store, 'legacy_never_bound_row_D244');
    });

    test(
      'no native control family with a pre-4.9 store: adopted in the bootstrap store step',
      () async {
        await seedNative(_Native.none);
        final store = await legacyStore();
        f6(const NotTransferred('no shared content'));
        await expectBoundToRecord(store, 'legacy_empty_exception');
      },
    );

    test(
      'D246 v2.7.5 row with the incarnation its bootstrap wrote: D is kept',
      () async {
        await seedNative(_Native.v275Row);
        final store = await legacyStore(incarnation: _v275D);
        f6(const NotTransferred('no shared content'));
        await expectBoundToRecord(store, 'legacy_never_bound_incarnation_D246');
        expect(await store.meta('db_incarnation'), _v275D);
      },
    );
  });

  Future<(CommunityStore, Map<String, Object?>)> prepareFallback() async {
    const user = '550e8400-e29b-41d4-a716-446655440000';
    const member = '23456';
    const issuer = 'https://fixture.example';
    legacyConfig = CommunityAuthConfig.validate(url: issuer, key: 'fixture');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FixturePaths(dir.path);
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      PathProviderPlatform.instance = previousPaths;
      AuthControlSharing.unbind();
    });
    await seedNative(_Native.v275Row);
    final store = await legacyStore(incarnation: _v275D);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(AppPrefsKeys.standaloneUsername, 'fixture_account');
    final personal = await databaseFactory.openDatabase(personalPath);
    await personal.insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': member,
    });
    await personal.close();
    final tok =
        'fixture.${base64UrlEncode(utf8.encode(jsonEncode({'iss': '$issuer/auth/v1', 'sub': user})))}.fixture';
    final saved = {
      'v': 1,
      'state': 'active',
      'user_id': user,
      'kakao_id': member,
      'connected_at': '2026-10-01T00:00:00.000Z',
      'expires_at': 5,
      'refresh_token': 'fixture-refresh',
      'access_token': tok,
      'display_name': 'Fixture',
      'has_email': true,
    };
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode(saved),
    });
    await store.db.update('context', {
      'state': 'active',
      'contributor_fingerprint': normalContributor(user),
      'dataset_key': datasetKeyForOfficialId('fixture_account'),
      'connection_id': 'fixture-connection',
      'writer_epoch': 1,
      'consent_grant_id': 'fixture-grant',
    });
    f6(const NotTransferred('same original store'));
    return (store, saved);
  }

  test(
    'fallback D370 adopts the stored scope and the product producer binds the old login once',
    () async {
      final (store, saved) = await prepareFallback();
      await store.setMeta('raw_backfill_unstick', '2026-10-22.1');
      final local = await store.localDatasetId();
      final dataset = datasetKeyForOfficialId('fixture_account');
      const secure = FlutterSecureStorage();
      await secure.write(
        key: AppPrefsKeys.communityPendingLogin,
        value: jsonEncode({
          'v': 1,
          'attempt_id': 'retired-sharing-attempt',
          'verifier': 'a' * 43,
          'started_at': DateTime.now().millisecondsSinceEpoch,
          'sharing_setup': true,
        }),
      );
      // Simulate the same local dataset spanning both an attributed capture
      // and 239's local-only syncs after writer context was deactivated.
      await store.db.update('context', {'state': 'inactive'});
      for (final (revision, datasetKey, attributed) in [
        (1, dataset, true),
        (2, dataset, false),
        (3, null, false),
      ]) {
        await store.db.insert('source_journal', {
          'event_id': 'fixture-event-$revision',
          'project_namespace': projectNamespace(legacyConfig!.supabaseUrl),
          'local_dataset_id': local,
          'dataset_key': datasetKey,
          'source_report_id': 'fixture-report-$revision',
          'source_revision': revision,
          'event_type': 'completed_observation',
          'captured_at': '2026-11-01T00:00:00.000Z',
          'capture_trigger': 'realtime',
          'schema_version': 1,
          'parser_version': 'old-parser',
          'payload_json': '{}',
          'payload_sha256': 'fixture',
          'eligible': 1,
          'personal_save_state': 'saved',
          if (attributed) ...{
            'contributor_fingerprint': normalContributor(saved['user_id'] as String),
            'connection_id': 'fixture-connection',
            'writer_epoch': 1,
            'consent_grant_id': 'fixture-grant',
          } else
            'blocked_reason': 'no_active_context',
        });
      }

      await expectBoundToRecord(store, 'legacy_never_bound_incarnation_D246');
      final adopted = (await record(store))!;
      expect(CreationScopeRecord.legacyOwnerDigest(adopted), isNotNull);
      expect(
        await identity(store).readActivatedLegacy(_v275D),
        isA<CreationIdentityPresent>(),
      );

      final fence = AuthCommitFence(store: store, dbUuid: _v275D);
      final producer = ControllerSessionTransitions(
        AuthTransitionController(
          fence: fence,
          protection: M1fAuthProtection(client: host.client),
        ),
      );
      AuthControlSharing.bind(
        service: store,
        mayQueryServer: () async => true,
        isSharingActive: () async => true,
      );
      final auth = CommunityAuthService(
        config: legacyConfig,
        sessionTransitions: producer,
      );
      addTearDown(auth.state.dispose);
      auth.state.value = const CommunityAuthState(
        CommunityAccountPhase.connected,
        settledSessionStamp: 'legacy-start',
      );
      final gate = _RefreshObserver(legacyConfig!, auth);
      addTearDown(gate.dispose);
      final rotated = {
        ...saved,
        'refresh_token': 'rotated-fixture-refresh',
        'expires_at': 25,
      };
      var rotatedUnderLatch = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(attestation, (call) async {
            if (call.method == 'authLockSessionAcquire') {
              if (!rotatedUnderLatch) {
                rotatedUnderLatch = true;
                await const FlutterSecureStorage().write(
                  key: 'community_session_v1',
                  value: jsonEncode(rotated),
                );
              }
              return true;
            }
            if (call.method == 'inspectExistingInstallation') {
              return {'status': 'present', 'installId': _install};
            }
            return null;
          });
      await auth.load();
      expect(gate.refreshes, [true]);
      expect(await secure.read(key: AppPrefsKeys.communityPendingLogin), isNull);
      final tag = (await fence.readAuthority())?.loginInstance;
      expect(tag, isNotNull);
      expect((await fence.readAuthority())?.generation, 1);
      expect((await fence.readAuthority())?.phase, AuthPhase.stable);
      expect(await auth.externalAuthSession(), isNotNull);
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      final settledStamp = auth.state.value.settledSessionStamp;
      expect(settledStamp, isNotNull);
      final raw = (await const FlutterSecureStorage().read(
        key: 'community_session_v1',
      ))!;
      expect(rotatedUnderLatch, isTrue);
      expect(jsonDecode(raw), {...rotated, 'login_instance': tag});
      await auth.load();
      expect((await fence.readAuthority())?.generation, 1);
      expect(auth.state.value.settledSessionStamp, settledStamp);
    },
  );

  for (final phase in ['PREPARED', 'SQL_PREPARED']) {
    for (final (replacePersonal, missingReceipt) in [
      (false, false),
      (true, false),
      if (phase == 'SQL_PREPARED') (false, true),
    ]) {
      test(
        'open and guarded publication after receipt at $phase, replaced=$replacePersonal'
        '${missingReceipt ? ', receipt missing' : ''}',
        () async {
          final (store, _) = await prepareFallback();
          host.beforeCall = (method, args) {
            if (method == 'recoverControl' && args['sourceEvidence'] is Map) {
              throw StateError('fixture stopped before approval delivery');
            }
          };
          await expectLater(productRun(store), throwsA(anything));
          final original = (await record(store))!;
          expect(original['phase'], 'PUBLISHED');
          final recordFile = await CreationScopeRecord.fileFor(
            path,
            scopeRoot: scope,
          );
          await recordFile.writeAsString(
            CreationScopeRecord.encode(
              creationOperationId: original['creationOperationId'] as String,
              logicalStore: path,
              stage: original['stage'] as String,
              dbUuid: original['dbUuid'] as String,
              creator: original['creator'] as String,
              operation: original['operation'] as String,
              installationId: original['installationId'] as String,
              origin: original['origin'] as String,
              intakeDigest: original['intakeDigest'] as String,
              intakeEvidence: original['intakeEvidence'] as String,
              revision: phase == 'PREPARED' ? 1 : 2,
              phase: phase,
            ),
          );
          await CommunityStore.closeForTest(path);
          if (phase == 'PREPARED' && !replacePersonal) {
            await _openInNewFlutterProcess(path, scope);
          }
          final nonPublishingOpen = await _phaseAfterIndependentOpen(
            path,
            scope,
          );
          expect(nonPublishingOpen, phase);
          if (replacePersonal) {
            final replacement = await File(
              personalPath,
            ).copy('$personalPath.replacement');
            await replacement.rename(personalPath);
          }
          final reopened = await CommunityStore.open(
            path: path,
            scopeRoot: scope,
          );
          if (missingReceipt) {
            await reopened.db.delete('meta', where: "key='creation_receipt'");
          }
          var approvals = 0;
          host.beforeCall = (method, args) {
            if (method == 'recoverControl' && args['sourceEvidence'] is Map) {
              approvals++;
            }
          };
          if (missingReceipt || replacePersonal) {
            await expectLater(
              productRun(reopened),
              throwsA(isA<CreationActivationRefused>().having(
                (error) => error.reason, 'reason', 'creation_binding_mismatch',
              )),
            );
            expect(approvals, 0);
            expect((await record(reopened))?['phase'], phase);
          } else {
            await expectBoundToRecord(
              reopened,
              'legacy_never_bound_incarnation_D246',
            );
            expect(approvals, greaterThan(0));
            expect(
              (await record(reopened))?['creationOperationId'],
              original['creationOperationId'],
            );
          }
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }
  }

  test('D370 same original Android DB retains preexisting history in native approval',
      () async {
    androidOwner = true;
    await seedNative(_Native.v275Row);
    final store = await legacyStore(incarnation: _v275D);
    final dataset = await store.localDatasetId();
    await store.db.insert('source_journal', {
      'event_id': 'old-event', 'project_namespace': 'old-project',
      'local_dataset_id': dataset, 'source_report_id': 'old-report',
      'source_revision': 1, 'event_type': 'completed_observation',
      'captured_at': '2026-11-01T00:00:00.000Z', 'capture_trigger': 'realtime',
      'schema_version': 1, 'parser_version': 'old-parser',
      'payload_json': '{}', 'payload_sha256': 'fixture', 'eligible': 1,
      'personal_save_state': 'saved', 'receipt_id': 'old-receipt',
    });
    await store.db.insert('detail_status', {
      'local_dataset_id': dataset, 'source_report_id': 'old-report',
      'c_now_label': '답변완료', 'observed_at': '2026-11-01T00:00:00.000Z',
    });
    await store.setMeta('next_revision', '2');
    await store.setMeta('raw_receipt:old-event', '{"receipt_id":"old-receipt"}');
    await File('${docs.path}/community_capture_retry.json')
        .writeAsString('[{"source_report_id":"old-report","reason":"capture_pending","failed_at":"2026-11-01T00:00:00.000Z","attempts":1}]');
    f6(const NotTransferred('same original store'));
    final approvals = <Map>[];
    var interruptApproval = true;
    host.beforeCall = (method, args) {
      if (method != 'recoverControl' || args['sourceEvidence'] is! Map) return;
      if (interruptApproval) {
        interruptApproval = false;
        throw StateError('fixture interrupted before delivering original approval');
      }
      approvals.add((args['sourceEvidence'] as Map)['intakeReadSet'] as Map);
    };
    await expectLater(productRun(store), throwsA(anything));
    final unapproved = await record(store);
    expect(unapproved?['phase'], 'PUBLISHED', reason: 'the original approval was recorded before delivery');
    expect(unapproved?['dbUuid'], _v275D);
    final original = jsonDecode(unapproved!['intakeEvidence'] as String)['readSet'];
    await expectBoundToRecord(store, 'legacy_never_bound_incarnation_D246');
    final reads = approvals.first['reads'] as Map;
    expect(approvals, hasLength(2));
    expect(approvals.first, approvals.last);
    expect(approvals.first, original);
    expect(approvals.first['version'], 2);
    expect(reads['canonicalUuid'], 'present');
    expect(reads['sharedJournal'], 'present');
    expect(reads['sharedReceipt'], 'present');
    expect(reads['exchangeHistory'], 'present');
    final saved = (await record(store))!;
    expect(jsonDecode(saved['intakeEvidence'] as String)['readSet'], approvals.first);
    expect((await store.db.query('source_journal')).single['event_id'], 'old-event');
    expect(await store.meta('raw_receipt:old-event'), '{"receipt_id":"old-receipt"}');
  });

  group('refused: nothing recorded, native not approved', () {
    Future<void> refused(
      Future<void> Function() run,
      String reason,
      CommunityStore store,
    ) async {
      await expectLater(
        run(),
        throwsA(
          isA<CreationActivationRefused>().having(
            (e) => e.reason,
            'reason',
            reason,
          ),
        ),
      );
      expect(await record(store), isNull);
      expect(await store.meta('creation_receipt'), isNull);
      final observed = await host.client.transport.observeRecovery();
      expect(
        observed.state.name,
        'recovering',
        reason: 'native still holds the family for approval',
      );
    }

    test('a shared trace (gate cache says the sharing gate passed)', () async {
      await seedNative(_Native.emptyFile);
      SharedPreferences.setMockInitialValues({
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'owner': 'kakao:1',
          'last_success_at': 1,
          'verified_at': 1,
        }),
      });
      final store = await legacyStore();
      f6(const NotTransferred('no shared content'));
      await refused(() => productRun(store), 'legacy_trace_present', store);
    });

    test('D370 refuses a different personal owner', () async {
      androidOwner = false;
      await seedNative(_Native.v275Row);
      final store = await legacyStore();
      f6(const NotTransferred('same original store'));
      await refused(() => productRun(store), 'legacy_trace_present', store);
    });

    test('D370 rejects a malformed original DB even when the owner matches', () async {
      androidOwner = true;
      await seedNative(_Native.v275Row);
      final store = await legacyStore();
      await store.setMeta('dataset_history', '{');
      f6(const NotTransferred('same original store'));
      await refused(() => productRun(store), 'legacy_read_malformed', store);
    });

    test('an unresolved F6 intake', () async {
      androidOwner = true;
      await seedNative(_Native.emptyFile);
      final store = await legacyStore();
      f6(const TransferUnresolved('shared file read failed'));
      await refused(
        () => productRun(store),
        'legacy_transfer_unresolved',
        store,
      );
    });

    test('transferred-in shared files', () async {
      androidOwner = true;
      await seedNative(_Native.emptyFile);
      final store = await legacyStore();
      f6(
        const TransferredIn(
          TransferRoute.decisiveAbsent,
          TransferContent.sharedFiles,
          TransferRead.absent,
        ),
      );
      await refused(() => productRun(store), 'legacy_transferred', store);
    });

    test('no F6 reading in this process (background isolate)', () async {
      await seedNative(_Native.emptyFile);
      final store = await legacyStore();
      await refused(
        () => productRun(store),
        'legacy_transfer_intake_unavailable',
        store,
      );
    });
  });

  group('regressions: nothing to adopt', () {
    test('new install: genesis record, ordinary first bind of the genesis D', () async {
      await seedNative(_Native.none);
      final store = await CommunityStore.open(path: path, scopeRoot: scope);
      final genesis = (await record(store))!;
      final result = (await productRun(store))!;
      expect(result.status, ControlBootstrapStatus.ran, reason: result.reason);
      expect((await host.client.status()).data['boundDbUuid'], genesis['dbUuid']);
      final after = (await record(store))!;
      expect(after['origin'], genesis['origin'], reason: 'no adoption: the genesis record is the one activated');
      expect(after['creationOperationId'], genesis['creationOperationId']);
      expect(await identity(store).readActivatedLegacy(genesis['dbUuid'] as String), isNull);
    });

    test(
      'an already-bound ledger: nothing is adopted and the binding is unchanged',
      () async {
        await seedNative(_Native.none);
        final store = await CommunityStore.open(path: path, scopeRoot: scope);
        expect((await productRun(store))!.status, ControlBootstrapStatus.ran);
        final bound = (await host.client.status()).data['boundDbUuid'];
        final before = await record(store);
        expect(
          await productRun(store),
          isNull,
          reason: 'a bound ledger runs no bootstrap and adopts nothing',
        );
        expect(await record(store), before);
        expect((await host.client.status()).data['boundDbUuid'], bound);
      },
    );
  });
}
