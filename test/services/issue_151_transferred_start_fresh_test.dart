// Issue 151 (D613): end-to-end host verification of transferred-device "start fresh"
// behavior after removing T2/T3 device-transfer quarantine initiation in 2.8.0.
//
// Covers:
// - Scenario A: v2.7.6~v2.7.24 transferred (standalone_reports.db + SharedPreferences +
//   undecryptable FlutterSecureStorage, no community.db, empty no_backup/).
// - Scenario B: v2.7.5 transferred (Scenario A + community.db with db_incarnation /
//   auth_authority / context / source_journal, no creation_receipt, + community_native_work.xml,
//   empty no_backup/) — including both B1 (V4 offerable path) and B2/B1-trap/pre-v10 dead-end
//   reproductions.
// - Scenario C: existing upgraded phone with historical T2 manifest (moving / keysRecorded / complete).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/personal_access.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/legacy_transfer_evidence.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/secure_storage_migration.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_facts.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/transfer_owner_facts.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _storageChannel = MethodChannel('com.fentanest.app_file_storage/files');
const _secureChannel = MethodChannel(
  'plugins.it_nomads.com/flutter_secure_storage',
);
const _nativeSecureChannel = MethodChannel(
  'com.fentanest.mysafetyreport/secure_storage',
);

const _quarantineId = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _oldIncarnation = '11111111-2222-4333-8444-555555555555';
const _oldOwnerId = '22222222-3333-4444-8555-666666666666';
const _oldLoginInstance = '33333333-4444-4555-8666-777777777777';
const _newInstallId = '44444444-5555-4666-8777-888888888888';

Map<String, Object?> _transferEvidenceWire({
  Set<String> presentSharedFiles = const {},
  Map<String, Object?> quarantine = const {
    'state': 'none',
    'id': null,
    'phase': null,
  },
  String? sharedDbIncarnation,
  bool sharedDbIncarnationUnreadable = false,
  bool includeAuthAuthority = false,
  bool authorityTablePresent = false,
  List<Object?> creationReceipts = const [],
}) {
  final hasDb = presentSharedFiles.contains('databases/community.db');
  return {
    'version': 3,
    'sharedFiles': {
      for (final f in transferSharedFiles)
        f: presentSharedFiles.contains(f)
            ? {'state': 'present', 'bytes': 4096}
            : {'state': 'absent', 'bytes': null},
    },
    'decisive': {
      'nativeControlFamily': 'absent',
      'ownerCreationRecord': 'absent',
      'attestationSequence': 'absent',
      'nativeWorkState': 'absent',
    },
    'ledger': 'neverBound',
    'creationReceipt': hasDb
        ? {
            'state': 'present',
            'rows': [
              for (final r in creationReceipts) {'t': 'text', 'v': r},
            ],
          }
        : {'state': 'absent', 'rows': null},
    'quarantine': quarantine,
    'sharedDbIncarnation': !hasDb
        ? {'state': 'absent', 'value': null, 'reason': 'noSharedDb'}
        : sharedDbIncarnationUnreadable
        ? {'state': 'unreadable', 'value': null, 'reason': 'read'}
        : sharedDbIncarnation != null
        ? {'state': 'present', 'value': sharedDbIncarnation, 'reason': 'read'}
        : {'state': 'absent', 'value': null, 'reason': 'read'},
    'userRestart': {'state': 'none', 'id': null},
    'communityRows': !hasDb
        ? {
            'state': 'absent',
            'authorityTable': null,
            'authority': null,
            'deletionPending': null,
            'creationReceipt': null,
          }
        : {
            'state': 'present',
            'authorityTable': includeAuthAuthority || authorityTablePresent,
            'authority': includeAuthAuthority
                ? [
                    {
                      'id': {'t': 'int', 'v': 1},
                      'format_version': {'t': 'int', 'v': 1},
                      'db_incarnation': {
                        't': 'text',
                        'v': sharedDbIncarnation ?? _oldIncarnation,
                      },
                      'auth_generation': {'t': 'int', 'v': 2},
                      'phase': {'t': 'text', 'v': 'stable'},
                      'owner_id': {'t': 'text', 'v': _oldOwnerId},
                      'login_instance': {'t': 'text', 'v': _oldLoginInstance},
                      'pending_op_id': {'t': 'null', 'v': null},
                      'transition_kind': {'t': 'null', 'v': null},
                      'target_descriptor': {'t': 'null', 'v': null},
                      'last_completed_op_id': {'t': 'null', 'v': null},
                      'last_completed_descriptor': {'t': 'null', 'v': null},
                      'last_completed_generation': {'t': 'null', 'v': null},
                      'last_completed_phase': {'t': 'null', 'v': null},
                    },
                  ]
                : <Object?>[],
            'deletionPending': <Object?>[],
            'creationReceipt': [
              for (final r in creationReceipts) {'t': 'text', 'v': r},
            ],
          },
  };
}

class _TransferredSecurePlugin {
  _TransferredSecurePlugin({
    Map<String, String>? readable,
    Set<String>? undecryptableKeys,
    this.inspectionReason = 'missingKeyMaterial',
    this.keyMaterial = 'gone',
  }) : readable = Map<String, String>.from(readable ?? const {}),
       undecryptableKeys = Set<String>.from(undecryptableKeys ?? const {});

  final Map<String, String> readable;
  final Set<String> undecryptableKeys;
  String inspectionReason;
  String keyMaterial;
  bool cleared = false;

  bool get _hasUndecryptable => !cleared && undecryptableKeys.isNotEmpty;

  Future<Object?> handlePlugin(MethodCall call) async {
    final args = (call.arguments as Map?) ?? const {};
    final key = args['key'] as String?;
    switch (call.method) {
      case 'checkUpgradeStatus':
        final hasAny = readable.isNotEmpty || _hasUndecryptable;
        return {
          'state': _hasUndecryptable ? 'legacyDataUnreadable' : 'ok',
          'reason': _hasUndecryptable ? inspectionReason : 'none',
          'entryCount': hasAny ? readable.length + undecryptableKeys.length : 0,
          'willDiscardOnNextAccess': false,
        };
      case 'readAll':
        if (_hasUndecryptable) {
          throw PlatformException(
            code: 'Exception encountered',
            message: 'AEADBadTagException',
            details: 'javax.crypto.AEADBadTagException',
          );
        }
        return Map<String, String>.from(readable);
      case 'containsKey':
        if (_hasUndecryptable) {
          throw PlatformException(
            code: 'Exception encountered',
            message: 'KeyStore key absent',
          );
        }
        return key != null && readable.containsKey(key);
      case 'read':
        if (_hasUndecryptable) {
          throw PlatformException(
            code: 'Exception encountered',
            message: 'AEADBadTagException',
          );
        }
        return key == null ? null : readable[key];
      case 'write':
        if (key != null) {
          readable[key] = args['value'] as String;
        }
        return null;
      case 'delete':
        if (key != null) {
          readable.remove(key);
          undecryptableKeys.remove(key);
        }
        return null;
      case 'deleteAll':
        cleared = true;
        readable.clear();
        undecryptableKeys.clear();
        return null;
      default:
        return null;
    }
  }

  Future<Object?> handleNative(MethodCall call) async {
    switch (call.method) {
      case 'storedSecureEntries':
        return readable.length + (_hasUndecryptable ? undecryptableKeys.length : 0);
      case 'secureStorageKeyNames':
        return ({...readable.keys, if (_hasUndecryptable) ...undecryptableKeys}.toList()
          ..sort());
      case 'secureStorageKeyMaterial':
        return _hasUndecryptable ? keyMaterial : 'present';
      case 'resetSecureStorageForReauthentication':
        cleared = true;
        readable.clear();
        undecryptableKeys.clear();
        return true;
      case 'clearSecureStorageUnreadableStarts':
        return true;
      default:
        throw MissingPluginException(call.method);
    }
  }
}

class _FakeRestartNative implements SharingRestartNative {
  _FakeRestartNative(this.reply);
  final NativeRestartEligibility reply;
  @override
  Future<NativeRestartEligibility> eligibility() async => reply;
  @override
  Future<void> claim() async {}
  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async {}
  @override
  Future<void> sweepTemporaryCopies() async {}
}

class _FakeSharedHistoryChannel extends SharedHistoryRestartChannel {
  _FakeSharedHistoryChannel(this._capture);
  final NativeSharedHistoryRead _capture;
  @override
  Future<T> withCapture<T>(
    Future<T> Function(NativeSharedHistoryRead read) use,
  ) => use(_capture);
}

OwnerLegacyIntake _v275TransferredOwnerIntake({
  required String? incarnation,
  required bool sameAndroidOwner,
}) {
  const absent = RecoveryIntakeReadStatus.absent;
  const present = RecoveryIntakeReadStatus.present;
  return OwnerLegacyIntake(
    reads: {
      'canonicalUuid': incarnation == null ? absent : present,
      'personalAccountChangePhase': absent,
      'personalAccountChangePending': absent,
      'sharedJournal': present,
      'sharedReceipt': absent,
      'sharedContext': present,
      'sharedAuthAuthority': present,
      'sharedAccessEvidence': present,
      'exchangeHistory': absent,
      'recoveryHistory': absent,
    },
    incarnation: incarnation,
    sameAndroidOwner: sameAndroidOwner,
  );
}

NativeRecoveryIntake _allAbsentNativeIntake() => NativeRecoveryIntake.fromWire({
  'version': 1,
  'reads': {
    'nativeValidControlRow': 'absent',
    'creatorReceipt': 'absent',
    'activationTrace': 'absent',
    'currentGenerationTrace': 'absent',
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tempDir;
  late List<String> storageCalls;
  late List<Map<Object?, Object?>> storageArgs;
  late Object? Function(String method) storageAnswer;
  Future<InstallationIdentityRead> Function()? savedGenesisRead;

  void installSecurePlugin(_TransferredSecurePlugin plugin) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_secureChannel, plugin.handlePlugin);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeSecureChannel, plugin.handleNative);
  }

  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    savedGenesisRead = InstallationIdentityPort.genesisReadForTest;
    tempDir = Directory.systemTemp.createTempSync('issue151_start_fresh_');
    final dbDir = Directory(p.join(tempDir.path, 'databases'))
      ..createSync(recursive: true);
    await databaseFactory.setDatabasesPath(dbDir.path);
    storageCalls = [];
    storageArgs = [];
    storageAnswer = (_) => null;
    MainProcessTransferEvidence.resetForTest();
    installSecurePlugin(_TransferredSecurePlugin());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storageChannel, (call) async {
          storageCalls.add(call.method);
          storageArgs.add((call.arguments as Map?) ?? const {});
          return storageAnswer(call.method);
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_storageChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_secureChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeSecureChannel, null);
    SetupScreen.ownerCheckOverride = null;
    SetupScreen.standaloneLoginOverride = null;
    MainProcessTransferEvidence.resetForTest();
    InstallationIdentityPort.genesisReadForTest = savedGenesisRead;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  TransferIntakeRunner makeRunner() => TransferIntakeRunner(
    newId: () => _quarantineId,
    android: true,
    restartRequests: SharingRestartRequestStore(
      noBackupRoot: p.join(tempDir.path, 'no_backup'),
    ),
    readPersonalChange: () async => TransferRead.absent,
    installationIdentity: () async => const InstallationIdentityAbsent(),
    creationRecord: () async => const CreationRecordAbsent(),
  );

  group('Scenario A: v2.7.6~v2.7.24 transferred (no community.db, no_backup empty)', () {
    test(
      'A1: TransferIntakeRunner never calls transferQuarantineBegin, returns NotTransferred, releases fence',
      () async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'transferred_user',
          AppPrefsKeys.secureStorageV11Initialized: true,
          AppPrefsKeys.sharingSelected: true,
          'communityOwnerId': 'owner-old',
          'community_processing_identity_v1': jsonEncode({
            'version': 1,
            'database': _oldIncarnation,
          }),
        });
        installSecurePlugin(_TransferredSecurePlugin());
        storageAnswer = (method) => method == 'transferEvidence'
            ? _transferEvidenceWire(presentSharedFiles: const {})
            : null;

        final outcome = await makeRunner().run();
        expect(outcome.failure, isNull);
        expect(outcome.communityAllowed, isTrue);
        expect(outcome.decision, isA<NotTransferred>());
        expect(storageCalls, [
          'transferFenceCommunity',
          'transferEvidence',
          'transferReleaseCommunityFence',
        ]);
        expect(storageCalls, isNot(contains('transferQuarantineBegin')));
        expect(storageArgs.last['allowSharedWork'], isTrue);
        // No silent auto-deletion of user prefs.
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(AppPrefsKeys.standaloneUsername), 'transferred_user');
        expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
      },
    );

    test(
      'A2: undecryptable transferred secure storage recovers cleanly via D256 minimum reset without touching prefs',
      () async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'transferred_user',
          AppPrefsKeys.secureStorageV11Initialized: true,
        });
        final plugin = _TransferredSecurePlugin(
          undecryptableKeys: {
            AppPrefsKeys.standalonePassword,
            AppPrefsKeys.communitySession,
          },
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_secureChannel, plugin.handlePlugin);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_nativeSecureChannel, plugin.handleNative);

        // First boot: Keystore key missing → undecryptable (user-confirmed minimum reset).
        expect(
          await SecureStorageMigration.checkReady(isAndroid: true),
          SecureStorageReadiness.undecryptable,
        );
        await SecureStorageMigration.resetUndecryptable();
        expect(plugin.cleared, isTrue);

        // Next boot: ready, personal prefs intact.
        expect(
          await SecureStorageMigration.checkReady(isAndroid: true),
          SecureStorageReadiness.ready,
        );
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(AppPrefsKeys.standaloneUsername), 'transferred_user');

        // Fallback escape path: if KeyStore fault prevents deterministic proof,
        // userReset is offered after 2 starts + 1 recheck and clears cleanly.
        final opaque = _TransferredSecurePlugin(
          undecryptableKeys: {AppPrefsKeys.standalonePassword},
          inspectionReason: 'decryptFailed',
          keyMaterial: 'unknown',
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_secureChannel, opaque.handlePlugin);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_nativeSecureChannel, opaque.handleNative);
        expect(
          await SecureStorageMigration.checkReady(isAndroid: true),
          SecureStorageReadiness.unavailable,
        );
        expect(
          SecureStorageMigration.offersUserReset(
            unavailableStarts: 2,
            failedRechecks: 1,
          ),
          isTrue,
        );
        await SecureStorageMigration.resetUnreadableByUserChoice(isAndroid: true);
        expect(opaque.cleared, isTrue);
        expect(
          await SecureStorageMigration.checkReady(isAndroid: true),
          SecureStorageReadiness.ready,
        );
      },
    );

    testWidgets(
      'A3: after secure storage reset, checkPersonalAccess routes to noOfficialAccount and SetupScreen(accountRecovery) exposes re-login & issue-182 recovery',
      (tester) async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'transferred_user',
          AppPrefsKeys.secureStorageV11Initialized: true,
        });
        installSecurePlugin(_TransferredSecurePlugin());

        // Personal access blocks with noOfficialAccount (session wiped with undecryptable keystore).
        final access = (await tester.runAsync(() async {
          try {
            return await checkPersonalAccess(
              officialAccountId: () async => 'transferred_user',
            );
          } finally {
            await LocalDbService.closeDb();
          }
        }))!;
        expect(access.status, PersonalAccessStatus.noOfficialAccount);
        expect(access.allowed, isFalse);

        final provider = ReportProvider();
        SetupScreen.ownerCheckOverride = (_) async => 'ok';

        // Account recovery (non-quarantined): re-login + inquiry available.
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: SetupScreen(
                initialMode: AppMode.standalone,
                accountRecovery: true,
                ownerQuarantined: false,
                initialNotice: personalAccessMessage(access.status),
                localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('안전신문고에 다시 로그인해 주세요.'), findsOneWidget);
        expect(find.text('로그인'), findsOneWidget);
        expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);

        // Quarantined recovery (issue 182): server restore + wipe & start fresh + inquiry all reachable.
        await tester.pumpWidget(
          ChangeNotifierProvider<ReportProvider>.value(
            value: provider,
            child: MaterialApp(
              theme: AppTheme.light(),
              home: SetupScreen(
                initialMode: AppMode.standalone,
                accountRecovery: true,
                ownerQuarantined: true,
                initialNotice: personalAccessMessage(
                  PersonalAccessStatus.ownerQuarantined,
                ),
                localOwnerIdentity: FakeLocalOwnerIdentity(memberId: '910001'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('recoveryServerRestore')), findsOneWidget);
        expect(find.byKey(const Key('recoveryWipeAndStart')), findsOneWidget);
        expect(find.byKey(const Key('recoveryInquiry')), findsOneWidget);
      },
    );

    test(
      'A4: missing community.db opens cleanly via fresh genesis creation-record + v2 receipt',
      () async {
        final dbPath = p.join(tempDir.path, 'databases', 'community.db');
        final scopeRoot = p.join(tempDir.path, 'no_backup', 'creation-scope');
        Directory(scopeRoot).createSync(recursive: true);
        InstallationIdentityPort.genesisReadForTest =
            () async => const InstallationIdentityPresent(_newInstallId);

        final store = await CommunityStore.open(
          path: dbPath,
          factory: databaseFactoryFfi,
          scopeRoot: scopeRoot,
          creation: const CommunityCreation(
            creator: 'main',
            operation: 'startup',
          ),
        );
        addTearDown(() => CommunityStore.closeForTest(dbPath));

        final record = await creationRecordRead(dbPath, scopeRoot: scopeRoot);
        expect(record, isA<CreationRecordPresent>());
        final decoded = (record as CreationRecordPresent).record;
        expect(decoded['phase'], 'PUBLISHED');
        expect(decoded['installationId'], _newInstallId);
        expect(await store.meta('db_incarnation'), decoded['dbUuid']);
        expect(await store.meta('creation_receipt'), isNotNull);
      },
    );
  });

  group('Scenario B: v2.7.5 transferred (community.db + community_native_work.xml, no_backup empty)', () {
    test(
      'B1: TransferIntakeRunner returns NotTransferred with 0 transferQuarantineBegin calls and preserves LegacyTransferEvidence contract',
      () async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'v275_user',
          AppPrefsKeys.secureStorageV10Migrated: true,
          AppPrefsKeys.sharingSelected: true,
          'community_processing_identity_v1': jsonEncode({
            'version': 1,
            'database': _oldIncarnation,
          }),
        });
        installSecurePlugin(_TransferredSecurePlugin());
        storageAnswer = (method) => method == 'transferEvidence'
            ? _transferEvidenceWire(
                presentSharedFiles: {
                  'databases/community.db',
                  'shared_prefs/community_native_work.xml',
                },
                sharedDbIncarnation: _oldIncarnation,
                includeAuthAuthority: true,
              )
            : null;

        final outcome = await makeRunner().run();
        expect(outcome.failure, isNull);
        expect(outcome.communityAllowed, isTrue);
        expect(outcome.decision, isA<NotTransferred>());
        expect(storageCalls, [
          'transferFenceCommunity',
          'transferEvidence',
          'transferReleaseCommunityFence',
        ]);
        expect(storageCalls, isNot(contains('transferQuarantineBegin')));
        expect(storageArgs.last['allowSharedWork'], isTrue);

        // D370 / legacy_adoption contract preserved.
        final transfer = legacyTransferEvidenceFromF6(
          decision: outcome.decision,
          evidence: outcome.evidence,
          manifestIncarnations: outcome.manifestIncarnations,
          manifestFailure: outcome.manifestFailure,
        );
        expect(transfer.judgment, LegacyTransferJudgment.notTransferred);
        expect(transfer.quarantine, isA<NoQuarantineManifest>());
      },
    );

    test(
      'B2: v2.7.5 community.db opens without creation-record, readLegacyOwnerScope & judgeLegacyAdoption reject with legacy_trace_present, and documents B1 V4 offer vs B2 dead end',
      () async {
        // 1) Construct an actual v2.7.5-shaped community.db on disk (db_incarnation +
        //    auth_authority from old phone + context + source_journal, NO creation_receipt)
        //    with empty no_backup/ scopeRoot.
        final dbPath = p.join(tempDir.path, 'databases', 'community.db');
        final scopeRoot = p.join(tempDir.path, 'no_backup', 'creation-scope');
        Directory(p.dirname(dbPath)).createSync(recursive: true);
        Directory(scopeRoot).createSync(recursive: true);

        final seed = await databaseFactoryFfi.openDatabase(dbPath);
        await seed.execute(
          'CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        );
        await seed.execute(AuthCommitFence.schema);
        await seed.insert('meta', {'key': 'schema_version', 'value': '5'});
        await seed.insert('meta', {
          'key': 'local_dataset_id',
          'value': _oldIncarnation,
        });
        await seed.insert('meta', {'key': 'next_revision', 'value': '1'});
        await seed.insert('meta', {'key': 'dataset_history', 'value': '[]'});
        await seed.insert('meta', {
          'key': 'db_incarnation',
          'value': _oldIncarnation,
        });
        await seed.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': _oldIncarnation,
          'auth_generation': 2,
          'phase': 'stable',
          'owner_id': _oldOwnerId,
          'login_instance': _oldLoginInstance,
        });
        await seed.close();

        // 2) CommunityStore.open succeeds on pre-existing v2.7.5 DB without minting creation-record.
        final store = await CommunityStore.open(
          path: dbPath,
          factory: databaseFactoryFfi,
          scopeRoot: scopeRoot,
        );
        addTearDown(() => CommunityStore.closeForTest(dbPath));
        expect(
          await creationRecordRead(dbPath, scopeRoot: scopeRoot),
          isA<CreationRecordAbsent>(),
        );
        expect(await store.meta('creation_receipt'), isNull);

        // 3) Because Keystore was lost and secure storage was reset, login is null
        //    (or a new login gets a new login_instance != _oldLoginInstance).
        //    readLegacyOwnerScope throws legacy_scope_authority, so sameAndroidOwner=false.
        await expectLater(
          () => readLegacyOwnerScope(
            store.db,
            login: null,
            dataset: null,
            requirePositive: false,
            bindLegacyLogin: false,
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'legacy_scope_authority',
            ),
          ),
        );

        // 4) judgeLegacyAdoption rejects with legacy_trace_present.
        final adoption = judgeLegacyAdoption(
          legacyRow: NativeLegacyRow.none,
          native: _allAbsentNativeIntake(),
          owner: _v275TransferredOwnerIntake(
            incarnation: _oldIncarnation,
            sameAndroidOwner: false,
          ),
          transfer: const LegacyTransferEvidence(
            judgment: LegacyTransferJudgment.notTransferred,
            quarantine: NoQuarantineManifest(),
          ),
        );
        expect(adoption, isA<LegacyAdoptionRejected>());
        expect(legacyAdoptionRefusalReason(adoption), 'legacy_trace_present');

        // 5) Sub-case B1 (community_native_work.xml had recognized sharing work keys,
        //    so native refused freshGenesis and created a NONE plan → legacyAdoptionInProgress):
        //    V4 evaluateForSharingSetup() DOES offer "공유 새로 시작"!
        final b1Evidence = TransferEvidence.fromWire(
          _transferEvidenceWire(
            presentSharedFiles: {
              'databases/community.db',
              'shared_prefs/community_native_work.xml',
            },
            sharedDbIncarnation: _oldIncarnation,
            includeAuthAuthority: true,
          ),
          expectedSharedFiles: transferSharedFiles,
          sharedPrefsKeys: TransferRead.present,
        )!.withOwnerFacts(
          cRowMismatch: TransferRead.absent,
          personalAccountChange: TransferRead.absent,
        );
        final b1Decision = decideTransfer(b1Evidence);
        expect(b1Decision, isA<NotTransferred>());
        MainProcessTransferEvidence.record(
          TransferIntakeOutcome(b1Decision, evidence: b1Evidence),
        );
        final b1Service = SharingRestartService(
          native: _FakeRestartNative(
            const NativeEligibilityNotEligible(
              SharingRestartRefusal.legacyAdoptionInProgress,
            ),
          ),
          requests: SharingRestartRequestStore(
            noBackupRoot: p.join(tempDir.path, 'no_backup_b1'),
          ),
          sharedHistory: _FakeSharedHistoryChannel(
            const SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.plannedNone,
              sourceRef: 'ref-b1',
              captureId: 'cap-b1',
              snapshotPath: null,
              captureRetryPath: null,
            ),
          ),
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          readFacts: () async => const SharingRestartFacts(
            android: true,
            transferBlock: null,
            personalChange: TransferRead.absent,
            communityFile: TransferRead.present,
            dbIncarnation: RestartFactValue.present(_oldIncarnation),
            authorityDbUuid: RestartFactValue.present(_oldIncarnation),
            deletionPending: TransferRead.absent,
            officialScopePending: TransferRead.absent,
            unlink: RestartUnlinkCheck.linked,
          ),
          startupDecision: () => b1Decision,
          android: true,
        );
        final b1Offer = await b1Service.evaluateForSharingSetup();
        expect(
          b1Offer,
          isNotNull,
          reason: 'Sub-case B1 offers V4 "공유 새로 시작" when db_incarnation & recognized work keys exist',
        );

        // 6) Sub-case B1-trap 1a (V4 Step 1): v2.7.5 community.db WITHOUT meta.db_incarnation
        //    and WITHOUT auth_authority rows is permitted by sharedHistoryRestartBlock (returns null),
        //    while a contradictory DB (auth_authority present without db_incarnation) stays refused.
        expect(
          sharedHistoryRestartBlock(
            const SharingRestartFacts(
              android: true,
              transferBlock: null,
              personalChange: TransferRead.absent,
              communityFile: TransferRead.present,
              dbIncarnation: RestartFactValue.absent(),
              authorityDbUuid: RestartFactValue.absent(),
              deletionPending: TransferRead.absent,
              officialScopePending: TransferRead.absent,
              unlink: RestartUnlinkCheck.linked,
            ),
          ),
          isNull,
        );
        expect(
          sharedHistoryRestartBlock(
            const SharingRestartFacts(
              android: true,
              transferBlock: null,
              personalChange: TransferRead.absent,
              communityFile: TransferRead.present,
              dbIncarnation: RestartFactValue.absent(),
              authorityDbUuid: RestartFactValue.present(_oldIncarnation),
              deletionPending: TransferRead.absent,
              officialScopePending: TransferRead.absent,
              unlink: RestartUnlinkCheck.linked,
            ),
          ),
          SharingRestartRefusal.sharedStoreUnreadable,
        );

        // 7) Sub-case B2 DEAD END REPRODUCTION:
        //    When community_native_work.xml is absent (or personal-only), CampaignControl.get()
        //    sees all-absent native audit → freshGenesis=true → creates a brand-new healthy
        //    never-bound campaign_control_v1.db (legacyRow=null).
        //    Then RestartControlPortImpl returns NativeEligibilityNotEligible(healthy).
        //    Meanwhile adoptUnrecordedStore / judgeLegacyAdoption permanently rejects with
        //    legacy_trace_present (step 4 above).
        //    Neither judgeRestartOffer nor evaluateForSharingSetup offers "공유 새로 시작"!
        const healthyNative = NativeEligibilityNotEligible(
          SharingRestartRefusal.healthy,
        );
        const b2Facts = SharingRestartFacts(
          android: true,
          transferBlock: null,
          personalChange: TransferRead.absent,
          communityFile: TransferRead.present,
          dbIncarnation: RestartFactValue.present(_oldIncarnation),
          authorityDbUuid: RestartFactValue.present(_oldIncarnation),
          deletionPending: TransferRead.absent,
          officialScopePending: TransferRead.absent,
          unlink: RestartUnlinkCheck.linked,
        );
        expect(
          judgeRestartOffer(healthyNative, b2Facts),
          isA<RestartNotOffered>().having(
            (r) => r.reason,
            'reason',
            SharingRestartRefusal.healthy,
          ),
        );
        final b2Service = SharingRestartService(
          native: _FakeRestartNative(healthyNative),
          requests: SharingRestartRequestStore(
            noBackupRoot: p.join(tempDir.path, 'no_backup_b2'),
          ),
          sharedHistory: _FakeSharedHistoryChannel(
            const SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.noPlan,
              sourceRef: 'ref-b2',
              captureId: 'cap-b2',
              snapshotPath: null,
              captureRetryPath: null,
            ),
          ),
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          readFacts: () async => b2Facts,
          startupDecision: () => b1Decision,
          android: true,
        );
        expect(
          await b2Service.evaluateForSharingSetup(),
          isNull,
          reason:
              'DEAD END (Sub-case B2): native reports healthy after freshGenesis, '
              'so V4 never offers "공유 새로 시작" while legacy_adoption permanently '
              'rejects community.db with legacy_trace_present',
        );
      },
    );

    test(
      'B1-trap 1a end-to-end: pre-incarnation community.db (no db_incarnation, no/empty auth_authority, idle) offers V4, confirms 9-key request.json, applies on cold start, preserves personal DB, and opens fresh CommunityStore',
      () async {
        const sourceRef =
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

        for (final withEmptyAuthorityTable in [false, true]) {
          final caseDir = Directory(
            p.join(
              tempDir.path,
              withEmptyAuthorityTable ? 'b1_trap_1a_empty_auth' : 'b1_trap_1a_no_auth',
            ),
          )..createSync(recursive: true);
          final dbDir = Directory(p.join(caseDir.path, 'databases'))
            ..createSync(recursive: true);
          await databaseFactory.setDatabasesPath(dbDir.path);
          final dbPath = p.join(dbDir.path, 'community.db');
          final personalDb = File(p.join(dbDir.path, 'standalone_reports.db'))
            ..writeAsBytesSync(utf8.encode('personal-records-intact'));
          final personalBytesBefore = personalDb.readAsBytesSync();
          final noBackupRoot = p.join(caseDir.path, 'no_backup');
          final scopeRoot = p.join(noBackupRoot, 'creation-scope');
          Directory(scopeRoot).createSync(recursive: true);

          // 1) Create a real CommunityStore schema, then strip db_incarnation &
          //    creation_receipt (and either omit or leave empty auth_authority)
          //    to match a pre-incarnation v2.7.5-or-older transferred community.db.
          final seedScope = p.join(caseDir.path, 'seed_scope');
          Directory(seedScope).createSync(recursive: true);
          InstallationIdentityPort.genesisReadForTest =
              () async => const InstallationIdentityPresent(_newInstallId);
          final seedStore = await CommunityStore.open(
            path: dbPath,
            factory: databaseFactoryFfi,
            scopeRoot: seedScope,
            creation: const CommunityCreation(
              creator: 'main',
              operation: 'seed',
            ),
          );
          await CommunityStore.closeForTest(dbPath);
          expect(seedStore.db.isOpen, isFalse);

          final rawDb = await databaseFactoryFfi.openDatabase(dbPath);
          await rawDb.delete(
            'meta',
            where: 'key IN (?, ?)',
            whereArgs: ['db_incarnation', 'creation_receipt'],
          );
          if (withEmptyAuthorityTable) {
            await rawDb.execute(AuthCommitFence.schema);
            await rawDb.delete('auth_authority');
          } else {
            await rawDb.execute('DROP TABLE IF EXISTS auth_authority');
          }
          await rawDb.close();
          Directory(seedScope).deleteSync(recursive: true);

          // Simulate native OWNER exporting a verified private snapshot copy.
          final snapshotDir = Directory(
            p.join(caseDir.path, 'sharing-restart-reads', _quarantineId),
          )..createSync(recursive: true);
          final snapshotFile = File(p.join(snapshotDir.path, 'community.db'));
          File(dbPath).copySync(snapshotFile.path);

          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: 'v275_pre_inc_user',
            AppPrefsKeys.secureStorageV11Initialized: true,
            AppPrefsKeys.sharingSelected: true,
          });
          installSecurePlugin(
            _TransferredSecurePlugin(
              readable: {'personal_credential': 'kept-secret'},
            ),
          );

          final requests = SharingRestartRequestStore(noBackupRoot: noBackupRoot);
          String? manifestState;
          var communityMoved = false;

          Map<String, Object?> currentWire() => _transferEvidenceWire(
            presentSharedFiles: communityMoved
                ? const {}
                : const {
                    'databases/community.db',
                    'shared_prefs/community_native_work.xml',
                  },
            sharedDbIncarnation: null,
            includeAuthAuthority: false,
            authorityTablePresent: withEmptyAuthorityTable,
          );

          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_storageChannel, (call) async {
                storageCalls.add(call.method);
                storageArgs.add((call.arguments as Map?) ?? const {});
                switch (call.method) {
                  case 'transferEvidence':
                    return currentWire();
                  case 'transferRestartInspectHistory':
                    return {
                      'original': {
                        'verdict': 'not_eligible',
                        'reason': 'legacy_adoption_in_progress',
                        'planPhase': null,
                        'planBound': null,
                      },
                      'status': 'absent_family',
                      'kind': 'planned_none',
                      'sourceRef': sourceRef,
                      'captureId': _quarantineId,
                      'snapshotPath': snapshotFile.path,
                      'captureRetryPath': null,
                    };
                  case 'transferRestartConfirmHistory':
                    final raw = (call.arguments as Map)['request'] as String;
                    await requests.write(
                      SharingRestartRecord.fromWire(jsonDecode(raw)),
                    );
                    return true;
                  case 'transferRestartBeginHistory':
                    manifestState = 'moving';
                    return 'started';
                  case 'transferRestartResumeHistory':
                    return manifestState;
                  case 'transferQuarantineMove':
                    if (File(dbPath).existsSync()) {
                      File(dbPath).deleteSync();
                    }
                    communityMoved = true;
                    return null;
                  case 'transferQuarantineRecordKeys':
                    manifestState = 'keysRecorded';
                    return null;
                  case 'transferQuarantineComplete':
                    manifestState = 'complete';
                    return null;
                  case 'transferRestartUpdateHistory':
                    final raw = (call.arguments as Map)['request'] as String;
                    await requests.write(
                      SharingRestartRecord.fromWire(jsonDecode(raw)),
                    );
                    return null;
                  default:
                    return null;
                }
              });

          // 2) Initial startup records NotTransferred evidence.
          final initialRunner = TransferIntakeRunner(
            newId: () => _quarantineId,
            android: true,
            restartRequests: requests,
            readPersonalChange: () async => TransferRead.absent,
            installationIdentity: () async => const InstallationIdentityAbsent(),
            creationRecord: () async => const CreationRecordAbsent(),
            sharedHistoryWriterFence: <T>(Future<T> Function() body) => body(),
          );
          final startupOutcome = await initialRunner.run();
          expect(startupOutcome.decision, isA<NotTransferred>());
          MainProcessTransferEvidence.record(startupOutcome);

          final facts = restartFactsAtStart(
            android: true,
            evidence: startupOutcome.evidence!,
            decision: startupOutcome.decision,
            personalChange: TransferRead.absent,
            communityFileKey: 'databases/community.db',
          );
          expect(facts.communityFile, TransferRead.present);
          expect(facts.dbIncarnation.state, TransferRead.absent);
          expect(facts.authorityDbUuid.state, TransferRead.absent);
          expect(sharedHistoryRestartBlock(facts), isNull);

          // 3) Evaluate and confirm via real SharingRestartService + real obligation reader.
          final service = SharingRestartService(
            native: _FakeRestartNative(
              const NativeEligibilityNotEligible(
                SharingRestartRefusal.legacyAdoptionInProgress,
              ),
            ),
            requests: requests,
            newId: () => _quarantineId,
            nowSec: () => 1795000000,
            readFacts: () async => facts,
            android: true,
          );
          addTearDown(service.state.dispose);

          final offer = await service.evaluateForSharingSetup();
          expect(
            offer,
            isNotNull,
            reason:
                'B1-trap 1a (withEmptyAuthorityTable=$withEmptyAuthorityTable) must offer V4',
          );
          expect(offer!.sourceRef, sourceRef);

          await service.confirmSharedHistory(offer, current: () => true);
          final requestFile = File(
            p.join(noBackupRoot, 'sharing-restart', 'request.json'),
          );
          expect(requestFile.existsSync(), isTrue);
          final requestJson =
              jsonDecode(requestFile.readAsStringSync()) as Map<String, Object?>;
          expect(requestJson.keys.toSet(), {
            'formatVersion',
            'restartId',
            'state',
            'eligibility',
            'sourceRef',
            'requestedAtSec',
            'quarantineId',
            'outcome',
            'failedStarts',
          });
          expect(requestJson['formatVersion'], 2);
          expect(requestJson['eligibility'], 'shared_control_history_blocked');
          expect(requestJson['state'], 'requested');
          expect(requestJson['sourceRef'], sourceRef);
          expect(requestJson['failedStarts'], 0);

          // 4) Cold start applies V4 restart using the real obligation reader.
          final coldOutcome = await initialRunner.run();
          expect(coldOutcome.restart, isA<RestartStepApplied>());
          expect(manifestState, 'complete');
          final appliedRecord =
              (await requests.read() as RestartRequestPresent).record;
          expect(appliedRecord.state, SharingRestartRequestState.applied);
          expect(appliedRecord.outcome, 'applied');
          expect(appliedRecord.quarantineId, _quarantineId);

          // 5) Personal DB is untouched; old community.db was moved; fresh CommunityStore.open succeeds.
          expect(personalDb.readAsBytesSync(), personalBytesBefore);
          expect(File(dbPath).existsSync(), isFalse);
          final reopened = await CommunityStore.open(
            path: dbPath,
            factory: databaseFactoryFfi,
            scopeRoot: scopeRoot,
            creation: const CommunityCreation(
              creator: 'main',
              operation: 'post_v4_restart',
            ),
          );
          addTearDown(() => CommunityStore.closeForTest(dbPath));
          expect(await reopened.meta('db_incarnation'), isNotNull);
          expect(await reopened.meta('creation_receipt'), isNotNull);
          expect(
            await creationRecordRead(dbPath, scopeRoot: scopeRoot),
            isA<CreationRecordPresent>(),
          );
          await CommunityStore.closeForTest(dbPath);
        }
      },
    );

    test(
      'B1-trap 1a negative guards: contradictory authority, unreadable incarnation, and outstanding outbox all refuse V4 offer',
      () async {
        const sourceRef =
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
        final caseDir = Directory(p.join(tempDir.path, 'b1_trap_1a_neg'))
          ..createSync(recursive: true);
        final dbPath = p.join(caseDir.path, 'community.db');
        final seedScope = p.join(caseDir.path, 'seed_scope');
        Directory(seedScope).createSync(recursive: true);
        InstallationIdentityPort.genesisReadForTest =
            () async => const InstallationIdentityPresent(_newInstallId);
        await CommunityStore.open(
          path: dbPath,
          factory: databaseFactoryFfi,
          scopeRoot: seedScope,
          creation: const CommunityCreation(creator: 'main', operation: 'seed'),
        );
        await CommunityStore.closeForTest(dbPath);

        // Build a pre-incarnation DB (no db_incarnation, no auth_authority)
        // WITH an unsettled outbox pending row (negative case 2c).
        final rawDb = await databaseFactoryFfi.openDatabase(dbPath);
        await rawDb.delete(
          'meta',
          where: 'key IN (?, ?)',
          whereArgs: ['db_incarnation', 'creation_receipt'],
        );
        await rawDb.execute('DROP TABLE IF EXISTS auth_authority');
        await rawDb.update(
          'meta',
          {'value': '2'},
          where: 'key = ?',
          whereArgs: ['next_revision'],
        );
        await rawDb.insert('source_journal', {
          'event_id': 'ev-pending-1',
          'project_namespace': '0123456789abcdef',
          'local_dataset_id': _oldIncarnation,
          'source_report_id': 'rep-1',
          'source_revision': 1,
          'event_type': 'upsert',
          'captured_at': '2026-12-01T00:00:00.000Z',
          'capture_trigger': 'sync',
          'schema_version': 1,
          'parser_version': 'mobile-parser-1',
          'payload_json': '{}',
          'payload_sha256': '0' * 64,
          'eligible': 1,
          'personal_save_state': 'saved',
        });
        await rawDb.insert('outbox', {
          'event_id': 'ev-pending-1',
          'state': 'pending',
          'enqueued_trigger': 'sync',
          'enqueued_at': '2026-12-01T00:00:00.000Z',
        });
        await rawDb.close();

        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: 'standalone',
          AppPrefsKeys.standaloneUsername: 'v275_neg_user',
        });
        installSecurePlugin(_TransferredSecurePlugin());

        // Real obligation reader sees outstanding obligation on the pre-incarnation DB.
        final evidence = await readSharedHistoryRestartEvidence(
          dbPath,
          const FlutterSecureStorage(),
          prefs: await SharedPreferences.getInstance(),
        );
        expect(evidence.obligations, SharedUploadObligations.outstanding);

        final noBackupNeg = p.join(caseDir.path, 'no_backup_neg');
        final requests = SharingRestartRequestStore(noBackupRoot: noBackupNeg);

        // (c) Pre-incarnation DB with pending outbox → evaluateForSharingSetup returns null.
        final outstandingService = SharingRestartService(
          native: _FakeRestartNative(
            const NativeEligibilityNotEligible(
              SharingRestartRefusal.legacyAdoptionInProgress,
            ),
          ),
          requests: requests,
          sharedHistory: _FakeSharedHistoryChannel(
            SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.plannedNone,
              sourceRef: sourceRef,
              captureId: _quarantineId,
              snapshotPath: dbPath,
              captureRetryPath: null,
            ),
          ),
          readFacts: () async => const SharingRestartFacts(
            android: true,
            transferBlock: null,
            personalChange: TransferRead.absent,
            communityFile: TransferRead.present,
            dbIncarnation: RestartFactValue.absent(),
            authorityDbUuid: RestartFactValue.absent(),
            deletionPending: TransferRead.absent,
            officialScopePending: TransferRead.absent,
            unlink: RestartUnlinkCheck.linked,
          ),
          startupDecision: () => const NotTransferred('test'),
          android: true,
        );
        addTearDown(outstandingService.state.dispose);
        expect(await outstandingService.evaluateForSharingSetup(), isNull);
        expect(await requests.read(), isA<RestartRequestAbsent>());

        // (a) Contradictory DB (absent incarnation + present authorityDbUuid) and
        // (b) Unreadable incarnation (malformed/int/missing meta/corrupt) → refused.
        for (final (label, f) in [
          (
            'contradictory authority row with absent incarnation',
            const SharingRestartFacts(
              android: true,
              transferBlock: null,
              personalChange: TransferRead.absent,
              communityFile: TransferRead.present,
              dbIncarnation: RestartFactValue.absent(),
              authorityDbUuid: RestartFactValue.present(_oldIncarnation),
              deletionPending: TransferRead.absent,
              officialScopePending: TransferRead.absent,
              unlink: RestartUnlinkCheck.linked,
            ),
          ),
          (
            'unreadable dbIncarnation',
            const SharingRestartFacts(
              android: true,
              transferBlock: null,
              personalChange: TransferRead.absent,
              communityFile: TransferRead.present,
              dbIncarnation: RestartFactValue.unreadable(),
              authorityDbUuid: RestartFactValue.absent(),
              deletionPending: TransferRead.absent,
              officialScopePending: TransferRead.absent,
              unlink: RestartUnlinkCheck.linked,
            ),
          ),
        ]) {
          expect(
            sharedHistoryRestartBlock(f),
            SharingRestartRefusal.sharedStoreUnreadable,
            reason: label,
          );
          final blockedService = SharingRestartService(
            native: _FakeRestartNative(
              const NativeEligibilityNotEligible(
                SharingRestartRefusal.legacyAdoptionInProgress,
              ),
            ),
            requests: requests,
            sharedHistory: _FakeSharedHistoryChannel(
              const SharedHistoryCapture(
                kind: SharedHistoryEvidenceKind.plannedNone,
                sourceRef: sourceRef,
                captureId: _quarantineId,
                snapshotPath: null,
                captureRetryPath: null,
              ),
            ),
            readSharedUpload: (_) async => SharedUploadObligations.idle,
            readFacts: () async => f,
            startupDecision: () => const NotTransferred('test'),
            android: true,
          );
          addTearDown(blockedService.state.dispose);
          expect(
            await blockedService.evaluateForSharingSetup(),
            isNull,
            reason: label,
          );
        }
      },
    );

    test(
      'B3 (pre-v10 transferred recovery): missing v10/v11 marker + deterministic undecryptable secure storage resets cleanly via resetForReauthentication',
      () async {
        for (final (label, reason, keyMaterial) in [
          ('missingKeyMaterial + gone', 'missingKeyMaterial', 'gone'),
          ('removedCipher', 'removedCipher', 'unknown'),
        ]) {
          SharedPreferences.setMockInitialValues({
            AppPrefsKeys.appMode: 'standalone',
            AppPrefsKeys.standaloneUsername: 'pre_v10_user',
          });
          final plugin = _TransferredSecurePlugin(
            undecryptableKeys: {AppPrefsKeys.standalonePassword},
            inspectionReason: reason,
            keyMaterial: keyMaterial,
          );
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_secureChannel, plugin.handlePlugin);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(_nativeSecureChannel, plugin.handleNative);

          expect(
            await SecureStorageMigration.checkReady(isAndroid: true),
            SecureStorageReadiness.reauthenticationRequired,
            reason: label,
          );
          // Before CommunityAssembly runs, AuthCommitFenceBindings.sessionTransitions is null.
          // With deterministic D256 permanent undecryptable evidence, resetForReauthentication
          // clears the undecryptable store and marks v11 initialized instead of dead-ending on
          // AuthStorageWait.
          expect(AuthCommitFenceBindings.sessionTransitions, isNull);
          await SecureStorageMigration.resetForReauthentication(isAndroid: true);
          expect(plugin.cleared, isTrue, reason: label);
          final prefs = await SharedPreferences.getInstance();
          expect(
            prefs.getBool(AppPrefsKeys.secureStorageV11Initialized),
            isTrue,
            reason: label,
          );
          expect(
            prefs.getString(AppPrefsKeys.standaloneUsername),
            'pre_v10_user',
            reason: label,
          );
          expect(
            await SecureStorageMigration.checkReady(isAndroid: true),
            SecureStorageReadiness.ready,
            reason: label,
          );
        }
      },
    );
  });

  group('Scenario C: historical T2 manifests on upgraded phones (3 states)', () {
    test(
      'C1: moving T2 manifest resumes through _moveRecordReset to complete and releases fence',
      () async {
        SharedPreferences.setMockInitialValues({
          'community_processing_identity_v1': 'old-phone',
          'sharing_selected_v1': true,
          'standaloneUsername': 'kept-user',
        });
        installSecurePlugin(
          _TransferredSecurePlugin(
            readable: {
              'community_session_v1': 'old-secret',
              'standalone_password': 'kept-password',
            },
          ),
        );
        storageAnswer = (method) => method == 'transferEvidence'
            ? _transferEvidenceWire(
                presentSharedFiles: {'databases/community.db'},
                quarantine: {
                  'state': 'inProgress',
                  'id': _quarantineId,
                  'phase': 'moving',
                },
                sharedDbIncarnation: _oldIncarnation,
              )
            : null;

        final outcome = await makeRunner().run();
        expect(outcome.failure, isNull);
        expect(outcome.communityAllowed, isTrue);
        expect(outcome.decision, isA<TransferResume>());
        expect((outcome.decision as TransferResume).quarantineId, _quarantineId);
        expect(storageCalls, [
          'transferFenceCommunity',
          'transferEvidence',
          'transferQuarantineMove',
          'transferQuarantineRecordKeys',
          'transferQuarantineComplete',
          'transferReleaseCommunityFence',
        ]);
        expect(storageCalls, isNot(contains('transferQuarantineBegin')));
        expect(storageArgs.last['allowSharedWork'], isTrue);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getKeys(), {'standaloneUsername'});
        final secure = await const FlutterSecureStorage().readAll();
        expect(secure['standalone_password'], 'kept-password');
        expect(secure.containsKey('community_session_v1'), isFalse);
        expect(
          secure[TransferIntakeRunner.secureQuarantineKey(
            _quarantineId,
            'community_session_v1',
          )],
          'old-secret',
        );
      },
    );

    test(
      'C2: keysRecorded T2 manifest resumes with _resetKeys + _complete and releases fence',
      () async {
        SharedPreferences.setMockInitialValues({
          'community_gate_cache_v1': '{}',
          'standaloneUsername': 'kept-user',
        });
        installSecurePlugin(
          _TransferredSecurePlugin(
            readable: {
              'community_session_v1': 'old-secret',
              'standalone_password': 'kept-password',
            },
          ),
        );
        storageAnswer = (method) => method == 'transferEvidence'
            ? _transferEvidenceWire(
                quarantine: {
                  'state': 'inProgress',
                  'id': _quarantineId,
                  'phase': 'keysRecorded',
                },
              )
            : null;

        final outcome = await makeRunner().run();
        expect(outcome.failure, isNull);
        expect(outcome.communityAllowed, isTrue);
        expect(outcome.decision, isA<TransferResume>());
        expect(storageCalls, [
          'transferFenceCommunity',
          'transferEvidence',
          'transferQuarantineComplete',
          'transferReleaseCommunityFence',
        ]);
        expect(storageCalls, isNot(contains('transferQuarantineBegin')));
        expect(storageCalls, isNot(contains('transferQuarantineMove')));
        expect(storageCalls, isNot(contains('transferQuarantineRecordKeys')));
        expect(storageArgs.last['allowSharedWork'], isTrue);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getKeys(), {'standaloneUsername'});
        final secure = await const FlutterSecureStorage().readAll();
        expect(secure, {'standalone_password': 'kept-password'});
      },
    );

    test(
      'C3: complete T2 manifest is ignored (no new quarantine), reads manifestIncarnations, returns NotTransferred, releases fence',
      () async {
        SharedPreferences.setMockInitialValues({
          'community_gate_cache_v1': '{}',
          'standaloneUsername': 'kept-user',
        });
        installSecurePlugin(_TransferredSecurePlugin());
        const manifests = [
          {'state': 'present', 'value': _oldIncarnation, 'reason': 'read'},
        ];
        storageAnswer = (method) => switch (method) {
          'transferEvidence' => _transferEvidenceWire(
            presentSharedFiles: {'databases/community.db'},
            quarantine: {
              'state': 'complete',
              'id': _quarantineId,
              'phase': null,
            },
            sharedDbIncarnation: _oldIncarnation,
          ),
          'transferManifestIncarnations' => manifests,
          _ => null,
        };

        final outcome = await makeRunner().run();
        expect(outcome.failure, isNull);
        expect(outcome.communityAllowed, isTrue);
        expect(outcome.decision, isA<NotTransferred>());
        expect(outcome.manifestIncarnations, manifests);
        expect(outcome.manifestFailure, isNull);
        expect(storageCalls, [
          'transferFenceCommunity',
          'transferEvidence',
          'transferManifestIncarnations',
          'transferReleaseCommunityFence',
        ]);
        expect(storageCalls, isNot(contains('transferQuarantineBegin')));
        expect(storageArgs.last['allowSharedWork'], isTrue);
      },
    );
  });
}
