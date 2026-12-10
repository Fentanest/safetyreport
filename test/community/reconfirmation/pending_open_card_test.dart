import 'dart:async';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/sharing_reconfirmation_view.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart'
    show
        NotTransferred,
        TransferEvidence,
        TransferLedger,
        TransferQuarantineState,
        TransferRead;
import 'package:safetyreport/services/transfer_intake_runner.dart'
    show TransferIntakeOutcome;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/d422_host_fixture.dart';
import '../../support/kakao_owner.dart' show stampOwner;

class _TestReportProvider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;

  @override
  String get standaloneUsername => D422HostFixture.user;
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

const _u1 = '11111111-1111-4111-8111-111111111111';
const _u2 = '22222222-2222-4222-8222-222222222222';
const _u3 = '33333333-3333-4333-8333-333333333333';
const _u4 = '44444444-4444-4444-8444-444444444444';
const _u5 = '55555555-5555-4555-8555-555555555555';
const _u6 = '66666666-6666-4666-8666-666666666666';

Map<String, Object?> _nativeIntake() => {
  'version': 1,
  'reads': {
    'nativeValidControlRow': 'absent',
    'creatorReceipt': 'absent',
    'activationTrace': 'malformed',
    'currentGenerationTrace': 'absent',
  },
};

Map<String, Object?> _completionSession() => {
  'sessionId': _u5,
  'engineId': _u3,
  'kind': 'engine',
  'runId': null,
};

Map<String, Object?> _statusReply() => {
  'code': 'Recovering',
  'grant': false,
  'health': 'Recovering',
  'ledgerEpoch': _u1,
  'processEpoch': _u2,
  'engineId': _u3,
  'rootId': _u4,
  'generation': 1,
  'boundDbUuid': null,
  'resetState': 'Ready',
  'capacityWait': false,
  'producerCapability': 'cap-fixture',
  'nextIntentOrdinal': {'work': 1, 'settle': 1},
  'lanes': {
    'work': {
      'acceptedThrough': 0,
      'nextSeq': 1,
      'headState': 'empty',
      'sequenceExhausted': false,
    },
    'settle': {
      'acceptedThrough': 0,
      'nextSeq': 1,
      'headState': 'empty',
      'sequenceExhausted': false,
    },
  },
  'completionSession': _completionSession(),
};

Map<String, Object?> _observeReply() => {
  'kind': 'controlRecovery',
  'protocol': 2,
  'completionSession': _completionSession(),
  'state': 'idle',
  'phase': 'none',
  'reason': 'none',
  'recoveryId': null,
  'candidateEpoch': null,
  'challenge': null,
  'recoveryConsumerOwner': null,
  'sourceCheckId': null,
  'origin': 'none',
  'nativeIntake': _nativeIntake(),
};

Map<String, Object?> _aliasReply() => {
  'kind': 'android_d370_alias_recheck_v1',
  'challenge': _u6,
  'originalNativeRead': _nativeIntake(),
  'evaluationNativeRead': {
    'version': 1,
    'reads': {
      'nativeValidControlRow': 'absent',
      'creatorReceipt': 'absent',
      'activationTrace': 'present',
      'currentGenerationTrace': 'absent',
    },
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;
  late String prevDbPath;
  late PathProviderPlatform prevPathProvider;
  CommunityAuthService? prevAuth;

  setUp(() async {
    prevAuth = CommunityAuthService.configuredProvider;
    tempDir = await Directory.systemTemp.createTemp('sr_pending_open_183_');
    prevDbPath = await databaseFactory.getDatabasesPath();
    await databaseFactory.setDatabasesPath(tempDir.path);
    prevPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(tempDir.path);
    SharedPreferences.setMockInitialValues({'app_mode': 'standalone'});
    FlutterSecureStorage.setMockInitialValues({});
    LocalDbService.beforeOpenForTest = null;
    await LocalDbService.closeDb();
  });

  tearDown(() async {
    LocalDbService.beforeOpenForTest = null;
    MainProcessTransferEvidence.resetForTest();
    OwnershipBroker.resetEngineForTest();
    if (prevAuth != null) CommunityAuthService.instance = prevAuth!;
    await LocalDbService.closeDb();
    PathProviderPlatform.instance = prevPathProvider;
    await databaseFactory.setDatabasesPath(prevDbPath);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'withStorageExchange distinguishes pending open from active background work and waitForPendingOpen waits on _initFuture',
    () async {
      // Seed personal DB once, then close it so the next access goes through _open().
      await LocalDbService.db;
      final path = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();

      final openEntered = Completer<void>();
      final openGate = Completer<void>();
      LocalDbService.beforeOpenForTest = () async {
        if (!openEntered.isCompleted) openEntered.complete();
        await openGate.future;
      };

      final opening = LocalDbService.db;
      await openEntered.future;
      expect(LocalDbService.openingInProgress, isTrue);

      // While opening: withStorageExchange refuses with pending_open reason.
      DatabaseStorageBusy? openBusy;
      try {
        await LocalDbService.withStorageExchange(
          path,
          () async {},
          waitForDrain: false,
        );
      } on DatabaseStorageBusy catch (e) {
        openBusy = e;
      }
      expect(openBusy, isNotNull);
      expect(openBusy!.detail?['reason'], LocalDbService.pendingOpenBusyReason);

      var waitDone = false;
      final waiting = LocalDbService.waitForPendingOpen().then((_) {
        waitDone = true;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(waitDone, isFalse);

      openGate.complete();
      await opening;
      await waiting;
      expect(waitDone, isTrue);
      expect(LocalDbService.openingInProgress, isFalse);

      // Exchange succeeds immediately once the open has completed.
      var enteredExchange = false;
      await LocalDbService.withStorageExchange(path, () async {
        enteredExchange = true;
      }, waitForDrain: false);
      expect(enteredExchange, isTrue);

      // Contrast: real background work is NOT marked pending_open.
      final bgEntered = Completer<void>();
      final bgGate = Completer<void>();
      final bg = LocalDbService.runBackgroundWork(() async {
        bgEntered.complete();
        await bgGate.future;
      });
      await bgEntered.future;
      DatabaseStorageBusy? bgBusy;
      try {
        await LocalDbService.withStorageExchange(
          path,
          () async {},
          waitForDrain: false,
        );
      } on DatabaseStorageBusy catch (e) {
        bgBusy = e;
      } finally {
        bgGate.complete();
        await bg;
      }
      expect(bgBusy, isNotNull);
      expect(bgBusy!.detail?['reason'], isNot(LocalDbService.pendingOpenBusyReason));
    },
  );

  test(
    'retryStorage waits for pending_open past the contention budget, but still bounds real background contention',
    () async {
      await LocalDbService.db;
      final path = await LocalDbService.getDbPath();
      await LocalDbService.closeDb();

      final provider = _TestReportProvider();
      addTearDown(provider.dispose);
      final flow = OfficialAccountReconfirmation(provider: provider);

      // 1) Delayed open longer than the retry budget must still succeed via waitForPendingOpen.
      final openEntered = Completer<void>();
      final openGate = Completer<void>();
      LocalDbService.beforeOpenForTest = () async {
        if (!openEntered.isCompleted) openEntered.complete();
        await openGate.future;
      };
      final opening = LocalDbService.db;
      await openEntered.future;

      // Release open well after the 60ms contention budget.
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 180), () {
          if (!openGate.isCompleted) openGate.complete();
        }),
      );

      var attempts = 0;
      final ok = await flow.retryStorageForTest(
        () => true,
        () async {
          attempts++;
          return LocalDbService.withStorageExchange(
            path,
            () async => true,
            waitForDrain: false,
          );
        },
        budget: const Duration(milliseconds: 60),
      );
      await opening;
      expect(ok, isTrue);
      expect(attempts, 2);

      // 2) Real background contention must NOT bypass the retry budget.
      final bgEntered = Completer<void>();
      final bgGate = Completer<void>();
      final bg = LocalDbService.runBackgroundWork(() async {
        bgEntered.complete();
        await bgGate.future;
      });
      await bgEntered.future;
      try {
        await expectLater(
          flow.retryStorageForTest(
            () => true,
            () => LocalDbService.withStorageExchange(
              path,
              () async => true,
              waitForDrain: false,
            ),
            budget: const Duration(milliseconds: 60),
          ),
          throwsA(isA<DatabaseStorageBusy>()),
        );
      } finally {
        bgGate.complete();
        await bg;
      }
    },
  );

  testWidgets(
    'SharingReconfirmationCard still renders when concurrent DB open exceeds the 2.5s retry budget',
    (tester) async {
      await tester.runAsync(() async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const controlChannel = MethodChannel(campaignControlV2ChannelName);
        const installId = '77777777-7777-4777-8777-777777777777';
        final pinValue = 'a' * 64;

        messenger.setMockMethodCallHandler(reconfirmationChannel, (call) async {
          if (call.method == 'inspectExistingInstallation') {
            return {'status': 'present', 'installId': installId};
          }
          if (call.method == 'readReconfirmationOriginPin') {
            return pinValue;
          }
          if (call.method == 'authLockSessionAcquire') return true;
          if (call.method == 'authLockSessionRelease') return null;
          return null;
        });
        messenger.setMockMethodCallHandler(controlChannel, (call) async {
          if (call.method == 'status') return _statusReply();
          if (call.method == 'recoverControl') {
            final args = Map<Object?, Object?>.from(call.arguments as Map);
            if (args['action'] == 'observe') return _observeReply();
            if (args['action'] == 'd370AliasPropose') return _aliasReply();
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(reconfirmationChannel, null);
          messenger.setMockMethodCallHandler(controlChannel, null);
        });

        final sharedPath = p.join(tempDir.path, communityStoreFileName);
        final scopeRoot = p.join(tempDir.path, 'scope');
        MainProcessTransferEvidence.record(
          const TransferIntakeOutcome(
            NotTransferred('none'),
            evidence: TransferEvidence(
              sharedFiles: {},
              sharedPrefsKeys: TransferRead.absent,
              nativeControlFamily: TransferRead.absent,
              ownerCreationRecord: TransferRead.absent,
              attestationSequence: TransferRead.absent,
              nativeWorkState: TransferRead.absent,
              ledger: TransferLedger.neverBound,
              cRowMismatch: TransferRead.absent,
              personalAccountChange: TransferRead.absent,
              quarantine: TransferQuarantineState.none,
            ),
          ),
        );
        final store = await CommunityStore.open(
          path: sharedPath,
          scopeRoot: scopeRoot,
        );
        addTearDown(() => CommunityStore.closeForTest(sharedPath));
        await store.db.delete(
          'meta',
          where: "key IN ('creation_receipt','db_incarnation')",
        );
        final d422 = D422HostFixture();
        await d422.seed(store);
        await d422.seedPersonalSource(store);
        await d422.auth.load();
        final personalDb = await LocalDbService.db;
        await stampOwner(personalDb, owner: D422HostFixture.member);
        final personalPath = await LocalDbService.getDbPath();
        await CommunityStore.closeForTest(sharedPath);
        final slotFile = await CreationScopeRecord.fileFor(
          sharedPath,
          scopeRoot: scopeRoot,
        );
        if (await slotFile.exists()) await slotFile.delete();
        await LocalDbService.closeDb();

        final provider = _TestReportProvider();
        addTearDown(provider.dispose);
        final docsDir = await Directory(p.join(tempDir.path, 'docs')).create();
        final exchangeDir = await Directory(
          p.join(tempDir.path, 'exchange'),
        ).create();
        final flow = OfficialAccountReconfirmation.forAndroidHost(
          provider: provider,
          reader: OwnerLegacyIntakeReader(
            personalDbPath: personalPath,
            documentsDir: docsDir.path,
            accountRecoveryRoot: exchangeDir,
            authConfig: d422.config,
          ),
          directOwner: DirectKakaoOwner.instance,
          scopeRoot: scopeRoot,
        );

        // Hold LocalDbService._open() past the unmodified 2,500ms retry budget.
        final openEntered = Completer<void>();
        final openGate = Completer<void>();
        LocalDbService.beforeOpenForTest = () async {
          if (!openEntered.isCompleted) openEntered.complete();
          await openGate.future;
        };
        final concurrentOpen = LocalDbService.db;
        await openEntered.future;

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ReportProvider>.value(value: provider),
              Provider<OfficialAccountReconfirmation>.value(value: flow),
            ],
            child: const MaterialApp(
              home: Scaffold(body: SharingReconfirmationCard()),
            ),
          ),
        );
        await tester.pump();
        // Start the release timer AFTER candidate() has started so the open
        // strictly outlives the 2,500ms _retryStorage contention budget.
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 2800), () {
            if (!openGate.isCompleted) openGate.complete();
          }),
        );
        final candidateFuture = tester
            .widget<FutureBuilder<ReconfirmationCandidate?>>(
              find.descendant(
                of: find.byType(SharingReconfirmationCard),
                matching: find.byType(FutureBuilder<ReconfirmationCandidate?>),
              ),
            )
            .future;
        expect(candidateFuture, isNotNull);
        final candidate = await candidateFuture;
        await concurrentOpen;
        await tester.pump();

        expect(candidate, isNotNull);
        expect(find.text('계정 확인하기'), findsOneWidget);
      });
    },
  );
}
