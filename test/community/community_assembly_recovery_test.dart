// 검수 3회차 P2: 앱 시작 때 공용 저장소(community.db)를 열지 못해도 앱 안에서 회복한다.
// 시작과 회복은 같은 조립 함수(CommunityAssembly)를 쓴다. 실제 저장소(ffi)·실제 게이트로 본다.
// - 시작 실패 → 회복: 게이트에 저장소가 붙고, 공유 판정이 설치되고, 공유 작업 시작이 1회.
// - 계속 실패: 회복하지 못했다는 typed 결과, 원래 오류 종류 진단, 아무것도 설치하지 않음.
// - 동시에 두 번: 진행 중 회복을 함께 기다려 열기·조립·작업 시작이 1회.
// - 다른 저장소가 붙은 게이트: 덮어 조립하지 않고 typed 결과로 드러낸다.
// - 중간 단계가 던지면(검수 4회차 P2): 예외가 호출자에게 가고, 다음 회복이 남은 단계를 이어
//   끝낸다(같은 저장소가 붙은 게이트는 모순이 아니다).
// - 붙인 뒤 확인은 진행 중 확인(저장소 없이 시작)에 합류하지 않는 새 확인이고, 업로드 일시정지
//   기록과 서버 대기 알림도 회복이 다시 잇는다(검수 4회차 P3).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/main.dart' show startForegroundSharingWork;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_family.g.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/services/work_log.dart';

import 'fake_account.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// `mayQuery`가 끝나기 전에 다른 조립이 범위를 가져가는 상황을 만든다.
class _DelayedSharing extends SharingStatusService {
  _DelayedSharing(this.query);
  final Future<bool> query;

  @override
  Future<bool> mayQueryServer() => query;

  @override
  Future<bool> isSharingActive() async => false;
}

/// 실제 게이트(저장소 없이 시작), 서버 확인만 대신한다.
class _Gate extends CommunityGate {  _Gate({super.store}) : super(configStatus: () => 'ok');
  int refreshes = 0;

  /// 다음 확인을 한 번 실패시킨다(붙인 뒤 확인이 던지는 경우).
  bool failNextRefresh = false;

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    if (failNextRefresh) {
      failNextRefresh = false;
      throw StateError('gate check broke');
    }
    return const GateState(state: 'ok', canEnter: true);
  }

  @override
  void startPolling() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<String> lines;
  late String storePath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('assembly-recovery-');
    await databaseFactory.setDatabasesPath(dir.path);
    storePath = '${dir.path}/$communityStoreFileName';
    // OWNER: a new community store needs its original creation record under a
    // confirmed root; a host test has no platform root (rootUnavailable). Open
    // the default store once with an explicit test root, as OWNER's own tests
    // do; the product's later CommunityStore.open() joins this same open.
    await CommunityStore.open(scopeRoot: '${dir.path}/creation-scope');
    lines = [];
    RuntimeDiagnostics.sink = lines.add;
    MainProcessTransferEvidence.resetForTest();
    SharingScope.resetForTest();
    CommunityAssembly.resetForTest();
    CloudAvailability.shared = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => null,
        );
  });

  tearDown(() async {
    // 조립(wire)이 띄운 백그라운드 확인이 끝난 뒤에 판정 연결을 푼다.
    await pumpEventQueue();
    RuntimeDiagnostics.sink = null;
    MainProcessTransferEvidence.resetForTest();
    RawBackfillRuntime.stop();
    CommunityUploadController.instance.stop();
    AuthControlSharing.unbind();
    SharingScope.resetForTest();
    CloudAvailability.shared = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    try {
      await CommunityStore.closeForTest(storePath);
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Iterable<String> errorsWithCode(String code) => lines.where(
    (l) => l.contains('"stage":"error"') && l.contains('"code":"$code"'),
  );

  Future<CommunityStore> broken() async =>
      throw const FileSystemException('disk fixture');

  CommunityGate startupGate() {
    final gate = CommunityGate(
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      auth: StubAuthService()..setPhase(CommunityAccountPhase.disconnected),
      sharingStartup: SharingStartupPhase.preparing,
    );
    addTearDown(gate.dispose);
    return gate;
  }

  Iterable<String> startupPhases() => lines
      .where((line) => line.contains('"code":"sharing_startup"'))
      .map((line) {
        final record = jsonDecode(line.substring('SR_U2 '.length)) as Map;
        return record['phase'] as String;
      });

  test('an unselected fresh install publishes preparing then ready after startup work', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.secureStorageV11Initialized: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    final auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
    );
    final previousAuth = CommunityAuthService.instance;
    CommunityAuthService.instance = auth;
    addTearDown(() => CommunityAuthService.instance = previousAuth);
    final provider = ReportProvider();
    await provider.init();
    addTearDown(provider.dispose);
    expect(provider.isConfigured, isFalse);
    final gate = CommunityGate(
      config: testAuthConfig(),
      configStatus: () => 'ok',
      appMode: () => 'unselected',
      auth: auth,
      sharingStartup: SharingStartupPhase.preparing,
    );
    addTearDown(gate.dispose);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final workLogCalls = <String>[];
    addTearDown(() {
      WorkLog.resetDiagnosticsForTest();
      WorkLog.enabledForTest = null;
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null);
      CommunityAuthLinkChannel.channel.setMethodCallHandler(null);
    });
    final cancellationEntered = Completer<void>();
    final release = Completer<void>();
    final workCalls = <String>[];
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
      call,
    ) async {
      if (call.method == 'workLogBegin' || call.method == 'workLogFinish') {
        workLogCalls.add(call.method);
        return null;
      }
      if (call.method == 'cancelWork') {
        final unique = (call.arguments as Map)['unique'] as String;
        if (unique == communityStatusTaskName) return null;
        workCalls.add(unique);
        if (!cancellationEntered.isCompleted) cancellationEntered.complete();
        await release.future;
        return null;
      }
      if (call.method == 'scheduleWork') workCalls.add(call.method);
      throw MissingPluginException();
    });
    final startup = CommunityAssembly.startForeground(
      gate: gate,
      runTransfer: (_) async =>
          const TransferIntakeOutcome(NotTransferred('no shared files')),
      startSharingWork: () async {
        // The assembly's own diagnostic scheduling is outside this producer.
        WorkLog.enabledForTest = true;
        await startForegroundSharingWork(
          onAuthLink: auth.handleCallbackLink,
          startSharingWork: provider.startSharingWork,
        );
      },
    );
    try {
      await Future.any([
        cancellationEntered.future,
        startup.then(
          (_) => fail('startup finished without cancelling upload work'),
        ),
      ]);
      expect(gate.hasStore, isTrue);
      expect(gate.sharingStartup, SharingStartupPhase.preparing);
      expect(gate.readySharedStore, isNull);
      expect(startupPhases(), ['preparing']);
      expect(await SharingScope.mayQueryServer(), isFalse);
    } finally {
      release.complete();
      await startup;
    }
    expect(gate.sharingStartup, SharingStartupPhase.ready);
    expect(gate.readySharedStore, isNotNull);
    expect(gate.state.state, 'mode_unselected');
    expect(gate.canEnter, isFalse);
    expect(workCalls, [
      communityRecoveryUniqueName,
      communityPeriodicUniqueName,
      communityMidnightUniqueName,
    ]);
    expect(workLogCalls, isEmpty);
    expect(
      (await SharedPreferences.getInstance()).get('work_log_writer_failure'),
      isNull,
    );
    expect(startupPhases(), ['preparing', 'ready']);
  });

  test('startup work failure publishes unavailable and leaves sharing closed', () async {
    final gate = startupGate();
    await CommunityAssembly.startForeground(
      gate: gate,
      runTransfer: (_) async =>
          const TransferIntakeOutcome(NotTransferred('no shared files')),
      startSharingWork: () async => throw StateError('startup work failed'),
    );

    expect(gate.hasStore, isTrue);
    expect(gate.sharingStartup, SharingStartupPhase.unavailable);
    expect(gate.readySharedStore, isNull);
    expect(gate.canEnter, isFalse);
    expect(startupPhases(), ['preparing', 'unavailable']);
    expect(errorsWithCode('community_recovery_failed'), hasLength(1));
  });

  for (final (name, failure) in <(String, Object)>[
    ('unsafe path', PlatformException(code: 'RECOVERY_SOURCE', details: 'unsafePath')),
    ('quarantine', StateError('fixture_quarantine_moving')),
  ]) {
    test('$name closes only the shared startup and preserves the original failure', () async {
      final gate = startupGate();
      var runs = 0;
      var opens = 0;
      await CommunityAssembly.startForeground(
        gate: gate,
        runTransfer: (_) async {
          runs++;
          return TransferIntakeOutcome(const TransferUnresolved('failed'), failure: failure);
        },
        open: () async { opens++; return CommunityStore.open(); },
        startSharingWork: () async => fail('closed sharing cannot start work'),
      );
      await gate.refreshPersonal();
      expect(gate.personalChecked, isTrue);
      expect(gate.isChecked, isFalse);
      expect(gate.sharingStartup, SharingStartupPhase.unavailable);
      expect(gate.readySharedStore, isNull);
      expect(MainProcessTransferEvidence.outcome, isNull);
      await gate.retrySharingStartup?.call();
      expect(runs, 1);
      expect(opens, 0);
    });
  }

  test('a changed family resumes the original assembly once', () async {
    final gate = startupGate();
    var runs = 0;
    var opens = 0;
    var starts = 0;
    await CommunityAssembly.startForeground(
      gate: gate,
      runTransfer: (_) async {
        if (++runs == 1) {
          return TransferIntakeOutcome(
            const TransferUnresolved('changed'),
            failure: PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily'),
          );
        }
        expect(gate.sharingStartup, SharingStartupPhase.changedFamily);
        return const TransferIntakeOutcome(NotTransferred('original family'));
      },
      open: () async { opens++; return CommunityStore.open(); },
      startSharingWork: () async { starts++; },
    );
    expect(gate.sharingStartup, SharingStartupPhase.ready);
    expect(gate.readySharedStore, isNotNull);
    expect(runs, 2);
    expect(opens, 1);
    expect(starts, 1);
  });

  for (final existing in [false, true]) {
    test('shared startup opens after an early user-action write (already present: $existing)', () async {
      const channel = MethodChannel('com.fentanest.app_file_storage/files');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      const key = 'user_action.items';
      final prefs = await SharedPreferences.getInstance();
      if (existing) await prefs.setString(key, '[]');
      var reads = 0;
      var opened = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'transferFenceCommunity':
            return null;
          case 'transferEvidence':
            if (++reads == 1) await prefs.setString(key, '[{}]');
            return {
              'version': 3,
              'sharedFiles': {
                for (final file in transferSharedFiles)
                  file: {'state': 'absent', 'bytes': null},
              },
              'decisive': {
                'nativeControlFamily': 'present',
                'ownerCreationRecord': 'absent',
                'attestationSequence': 'absent',
                'nativeWorkState': 'absent',
              },
              'ledger': 'bound',
              'quarantine': {'state': 'none', 'id': null, 'phase': null},
              'sharedDbIncarnation': {'state': 'absent', 'value': null, 'reason': 'noSharedDb'},
              'creationReceipt': {'state': 'absent', 'rows': null},
              'userRestart': {'state': 'none', 'id': null},
              'communityRows': {
                'state': 'absent', 'authorityTable': null, 'authority': null,
                'deletionPending': null, 'creationReceipt': null,
              },
            };
          case 'transferReleaseCommunityFence':
            expect(call.arguments, {'allowSharedWork': true});
            opened++;
            return null;
          default:
            fail('unexpected transfer mutation: ${call.method}');
        }
      });
      final gate = startupGate();
      await CommunityAssembly.startForeground(
        gate: gate,
        runTransfer: (waiting) => TransferIntakeRunner(
          channel: channel,
          android: true,
          restartRequests: SharingRestartRequestStore(noBackupRoot: dir.path),
          readPersonalChange: () async => TransferRead.absent,
          onWorkerWait: waiting,
        ).run(),
        open: () => CommunityStore.open(),
        startSharingWork: () async {},
      );
      expect(gate.sharingStartup, SharingStartupPhase.ready);
      expect(reads, existing ? 1 : 2);
      expect(opened, 1);
      expect(prefs.getString(key), '[{}]');
    });
  }

  test('repeated DB open failure leaves personal startup independently checked', () async {
    final gate = startupGate();
    var reads = 0;
    var opens = 0;
    await CommunityAssembly.startForeground(
      gate: gate,
      runTransfer: (_) async {
        reads++;
        return const TransferIntakeOutcome(NotTransferred('original family'));
      },
      open: () async { opens++; return broken(); },
      startSharingWork: () async => fail('unopened sharing cannot start work'),
    );
    await gate.refreshPersonal();
    expect(gate.personalChecked, isTrue);
    expect(gate.readySharedStore, isNull);
    expect(gate.sharingStartup, SharingStartupPhase.unavailable);
    await gate.refreshNow(silent: true);
    expect(opens, 1, reason: 'ordinary polling does not own startup');
    await gate.retrySharingStartup?.call();
    expect(opens, 2);
    expect(reads, 1);
    expect(gate.sharingStartup, SharingStartupPhase.unavailable);
  });

  test('startup only rereads an interrupted source snapshot', () async {
    final rejected = <TransferIntakeOutcome>[
      TransferIntakeOutcome(
        const TransferUnresolved('unsafe source'),
        failure: PlatformException(code: 'RECOVERY_SOURCE', details: 'unsafePath'),
      ),
      TransferIntakeOutcome(
        const TransferUnresolved('user restart failed'),
        failure: PlatformException(code: 'RECOVERY_SOURCE', details: 'changedFamily'),
        restart: const RestartStepFailed(
          SharingRestartStepFailure(SharingRestartStepFailure.stepFailed),
        ),
      ),
    ];
    var opens = 0;
    for (final outcome in rejected) {
      expect(outcome.canReobserveAtStartup, isFalse);
      MainProcessTransferEvidence.record(outcome);
      await expectLater(
        CommunityAssembly.openStartupStore(
          open: () { opens++; return CommunityStore.open(); },
        ),
        throwsA(same(outcome.failure)),
      );
      expect(MainProcessTransferEvidence.outcome, same(outcome));
    }
    expect(opens, 0);
  });

  test('a safe new startup attempt rebuilds sharing after a temporary store failure', () async {
    final gate = startupGate();
    var opens = 0;
    var works = 0;
    Future<CommunityStore> openStore() async {
      if (++opens == 1) return broken();
      return CommunityStore.open();
    }
    await CommunityAssembly.startForeground(
      gate: gate,
      runTransfer: (_) async => const TransferIntakeOutcome(NotTransferred('original local family')),
      open: openStore,
      startSharingWork: () async {
        expect(SharingScope.service, isNotNull);
        works++;
      },
    );
    expect(opens, 1);
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);
    await gate.retrySharingStartup?.call();
    expect(opens, 2);
    expect(gate.hasStore, isTrue);
    expect(gate.isChecked, isTrue);
    expect(works, 1);
    await gate.refreshNow(silent: true);
    expect(opens, 2);
    expect(works, 1);
  });

  test('closed installed cloud stops HTTP until recovery binds the new store', () async {
    final cfg = testAuthConfig();
    final priorAuth = CommunityAuthService.instance;
    CommunityAuthService.instance = StubAuthService();
    addTearDown(() => CommunityAuthService.instance = priorAuth);
    final old = await CommunityStore.open();
    final cloud = CloudAvailability(old, cfg.supabaseUrl);
    CloudAvailability.shared = cloud;
    addTearDown(cloud.dispose);
    await cloud.failed(statusCode: 503, retryAfterSeconds: 900);
    await CommunityStore.closeForTest(storePath);
    final next = await CommunityStore.open(scopeRoot: '${dir.path}/creation-scope');
    var rawRequests = 0;
    final client = CloudHttpClient(MockClient((_) async {
      rawRequests++;
      return http.Response('{}', 200);
    }));
    addTearDown(client.close);
    await expectLater(
      client.get(Uri.parse('${cfg.supabaseUrl}/auth/v1/user')),
      throwsA(isA<DatabaseException>()),
    );
    expect(rawRequests, 0);
    expect(CloudAvailability.shared, same(cloud));

    final gate = _Gate();
    addTearDown(gate.dispose);
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate, open: () async => next, startSharingWork: () async {},
      ),
      isA<CommunityRecovered>(),
    );
    expect(CloudAvailability.shared?.store, same(next));
    expect(CloudAvailability.shared?.url, cfg.supabaseUrl);
    // The replacement handle sees the same durable 503 hold.
    final waiting = await client.get(Uri.parse('${cfg.supabaseUrl}/auth/v1/user'));
    expect(waiting.statusCode, 503);
    expect(rawRequests, 0);
  });

  test('start-up open failure recovers in the app: store attached, judge '
      'installed, sharing work started once', () async {
    // 시작: 열기 실패 → null, 원래 오류 종류 진단, 시작 실패 표시.
    expect(await CommunityAssembly.openStore(open: broken), isNull);
    expect(errorsWithCode('community_db_open_failed'), hasLength(1));
    final prefs = await SharedPreferences.getInstance();
    await Future<void>.delayed(Duration.zero);
    expect(
      prefs.getString(CommunityAssembly.bootstrapFailureKey),
      'community_db_open_failed',
    );
    final gate = _Gate();
    addTearDown(gate.dispose);
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);

    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
    );
    expect(result, isA<CommunityRecovered>());
    expect(gate.hasStore, isTrue, reason: '게이트에 저장소가 붙었다');
    expect(gate.refreshes, 1, reason: '붙인 뒤 조용히 다시 확인한다');
    expect(SharingScope.service, isNotNull, reason: '공유 판정이 설치됐다');
    expect(CloudAvailability.shared, isNotNull);
    expect(works, 1, reason: '공유 작업 시작 1회');
    await Future<void>.delayed(Duration.zero);
    expect(prefs.getString(CommunityAssembly.bootstrapFailureKey), isNull);

    // 이미 회복됐으면 다시 조립하지 않는다.
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(works, 1);
    // 두 번째 붙이기는 조용히 넘어가지 않고 typed 결과로 드러난다.
    expect(
      await gate.attachStore(await CommunityStore.open()),
      GateStoreAttach.sameStore,
    );
    final other = await CommunityStore.open(
      path: '${dir.path}/other.db',
      scopeRoot: '${dir.path}/creation-scope',
    );
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/other.db'));
    expect(await gate.attachStore(other), GateStoreAttach.otherStore);
  });

  test('a store that still cannot be opened returns a typed result and '
      'records the original error kind; nothing is installed', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: broken,
    );
    expect(result, isA<CommunityStoreStillUnavailable>());
    final failed = errorsWithCode('community_db_open_failed').toList();
    expect(failed, hasLength(1));
    expect(failed.single, contains('"error":"other"'));
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);
    expect(works, 0);
  });

  test('two recoveries at once share one: opened, assembled and started '
      'once', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var opens = 0;
    var works = 0;
    Future<CommunityStore> countingOpen() async {
      opens++;
      return CommunityStore.open();
    }

    final first = CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: countingOpen,
    );
    final second = CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: countingOpen,
    );
    expect(identical(first, second), isTrue, reason: '진행 중 회복을 함께 기다린다');
    expect(await first, isA<CommunityRecovered>());
    expect(await second, isA<CommunityRecovered>());
    expect(opens, 1);
    expect(works, 1);
    expect(gate.refreshes, 1);
  });

  test('a gate that has another store is not re-assembled over', () async {
    final otherPath = '${dir.path}/other.db';
    addTearDown(() => CommunityStore.closeForTest(otherPath));
    final gate = _Gate(
      store: await CommunityStore.open(
        path: otherPath,
        scopeRoot: '${dir.path}/creation-scope',
      ),
    );
    addTearDown(gate.dispose);
    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
    );
    expect(result, isA<CommunityRecoveryGateStorePresent>());
    expect(
      errorsWithCode('community_recovery_gate_store_present'),
      hasLength(1),
    );
    expect(SharingScope.service, isNull);
    expect(works, 0);
  });

  test('a step that throws reaches the caller; the next recovery finishes '
      'the remaining steps (gate check after attach)', () async {
    final gate = _Gate()..failNextRefresh = true;
    addTearDown(gate.dispose);
    var works = 0;
    await expectLater(
      CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      throwsA(isA<StateError>()),
    );
    expect(gate.hasStore, isTrue, reason: '붙인 저장소는 맞는 값이라 남는다');
    expect(SharingScope.service, isNull);
    expect(works, 0);
    // 다음 누름: 같은 저장소는 모순이 아니라 멈춘 회복 — 남은 단계를 잇는다.
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(SharingScope.service, isNotNull);
    expect(works, 1);
    expect(errorsWithCode('community_recovery_gate_store_present'), isEmpty);
  });

  test('a failing sharing-work start reaches the caller; the next recovery '
      'starts it without assembling twice', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    var failWork = true;
    Future<void> work() async {
      if (failWork) {
        failWork = false;
        throw StateError('work start broke');
      }
      works++;
    }

    await expectLater(
      CommunityAssembly.recoverInApp(gate: gate, startSharingWork: work),
      throwsA(isA<StateError>()),
    );
    final installed = SharingScope.service;
    expect(installed, isNotNull, reason: '조립은 끝났다');
    expect(works, 0);
    expect(
      await CommunityAssembly.recoverInApp(gate: gate, startSharingWork: work),
      isA<CommunityRecovered>(),
    );
    expect(works, 1, reason: '다음 회복이 작업 시작을 잇는다');
    expect(
      identical(SharingScope.service, installed),
      isTrue,
      reason: '조립을 다시 하지 않는다',
    );
  });

  test('recovery reads the stored upload pause before starting work and '
      'lets cloud waits wake the gate', () async {
    final store = await CommunityStore.open();
    await store.setMeta(
      UploadPause.metaKey,
      jsonEncode({'paused': true, 'source': 'status'}),
    );
    final gate = _Gate();
    addTearDown(gate.dispose);
    UploadPause? pauseAtWork;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => pauseAtWork = UploadPause.current.value,
    );
    expect(result, isA<CommunityRecovered>());
    expect(pauseAtWork?.paused, isTrue, reason: '저장된 일시정지를 읽었다');
    final before = gate.refreshes;
    await CloudAvailability.shared!.failed(statusCode: 503);
    expect(gate.refreshes, before + 1, reason: '서버 대기 변화가 붙인 게이트의 확인을 깨운다');
  });

  test('the check after attach is a new check that sees the store, not the '
      'one already running without it', () async {
    // 저장소를 시작 시점에 한 번 읽는 게이트 확인은, 서버 상태를 받은 뒤 그 저장소에 상태
    // 기록(ingest_status)을 남긴다. 저장소 없이 시작한 확인은 남기지 못한다.
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    auth.connectedAt = DateTime.now().toUtc().toIso8601String();
    final server = FakeAccountServer(status: () => statusJson());
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      accountClient: CommunityAccountClient(
        supabaseUrl: 'https://proj.supabase.test',
        publishableKey: 'sb_publishable_test',
        client: server.client,
        statusReads: StatusReadCache(),
      ),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(gate.dispose);
    final store = await CommunityStore.open();
    // 저장소 없이 시작한 확인이 진행 중일 때(기다림 없이 바로) 붙인다.
    final running = gate.refreshNow(silent: true);
    final attached = gate.attachStore(store);
    await running;
    expect(await attached, GateStoreAttach.attached);
    expect(
      await store.meta('ingest_status'),
      isNotNull,
      reason: '붙인 뒤의 새 확인이 저장소에 서버 상태를 남겼다',
    );
  });

  // 통합 보고(재전송 미연결 throw 누수): 공유 작업 시작(startSharingWork)은 판정이 활성일 때만
  // 재전송을 부른다. 판정 설치와 재전송 연결이 한 동기 구간이면 "판정은 보이는데 재전송은
  // 미연결"인 순간이 없다 — 미연결 throw(resend_fine_estimate_unwired)가 날 순서가 없다.
  test('the sharing judge becomes visible only together with the resend '
      'wiring (no unwired window)', () async {
    final store = await CommunityStore.open();
    final gate = _Gate(store: store);
    addTearDown(gate.dispose);
    CommunityUploadHooks.resendFineEstimate = null;
    addTearDown(() => CommunityUploadHooks.resendFineEstimate = null);
    final assembling = CommunityAssembly.assembleSharing(
      store: store,
      gate: gate,
    );
    // 조립의 동기 구간이 끝난 지점(다른 작업이 끼어들 수 있는 첫 지점).
    expect(SharingScope.service, isNotNull);
    expect(
      CommunityUploadHooks.resendFineEstimate,
      isNotNull,
      reason: '판정이 보이는 순간 재전송도 연결돼 있다',
    );
    await assembling;
  });

  // 5회차 P3①: 조립 완료 표시는 wire가 돌아온 같은 동기 구간에서 선다 — 그 뒤에 던질 단계가
  // 끼어 다음 회복이 wire를 다시 도는 길이 없다.
  test('assembly is marked complete in the same step as wiring; a retry '
      'never re-wires', () async {
    final store = await CommunityStore.open();
    final gate = _Gate(store: store);
    addTearDown(gate.dispose);
    final assembling = CommunityAssembly.assembleSharing(
      store: store,
      gate: gate,
    );
    final wired = CommunityUploadHooks.resendFineEstimate;
    var opens = 0;
    var works = 0;
    // 조립의 동기 구간 직후 바로 회복을 부른다.
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: () async {
        opens++;
        return store;
      },
    );
    await assembling;
    expect(result, isA<CommunityRecovered>());
    expect(opens, 0, reason: '이미 조립됐으면 다시 열지 않는다');
    expect(works, 0);
    expect(
      identical(CommunityUploadHooks.resendFineEstimate, wired),
      isTrue,
      reason: 'wire 1회',
    );
  });

  // 5회차 P3①: wire가 도중에 멈춰 판정만 설치된 상태에서 다시 조립하면, 같은 판정을 그대로
  // 써서 앞 wire의 백그라운드 확인이 판정 교체를 만나지 않는다(처리되지 않은 오류 0).
  test('a wire stopped part-way is completed with the same judge (no judge '
      'swap, no unhandled error)', () async {
    final store = await CommunityStore.open();
    final gate = _Gate();
    addTearDown(gate.dispose);
    final partial = assembleSharingStatus(
      store: store,
      requireFreshSharing: () => gate.requireFresh(),
    );
    // 앞 조립의 wire가 판정 설치·배선 뒤 완료 표시 전에 멈춘 상태.
    CommunityWiring.wire(
      communityGate: gate,
      store: store,
      assembledSharingStatus: partial,
    );
    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
    );
    await pumpEventQueue();
    expect(result, isA<CommunityRecovered>());
    expect(
      identical(SharingScope.service, partial),
      isTrue,
      reason: '판정을 바꾸지 않는다',
    );
    expect(CommunityUploadHooks.resendFineEstimate, isNotNull);
    expect(works, 1);
  });

  // 이슈 181: wire가 띄운 확인이 mayQuery await 중일 때 새 조립이 범위를
  // 가져가면 옛 확인은 AuthFenceWait('sharing_scope_changed')를 만난다.
  // 그 실패는 unawaited Future 밖으로 새지 않아야 한다(다른 오류는 그대로).
  test('a probe that loses the sharing scope during mayQuery is not an '
      'unhandled error', () async {
    final store = await CommunityStore.open();
    final gate = _Gate();
    addTearDown(gate.dispose);
    final delayed = Completer<bool>();
    final unhandled = <Object>[];
    await runZonedGuarded(() async {
      final first = _DelayedSharing(delayed.future);
      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: first,
        deferStartupDiagnostics: true,
      );
      // 첫 확인이 mayQuery에서 기다리는 동안 새 조립이 범위를 가져간다.
      await pumpEventQueue();
      final second = _DelayedSharing(Future<bool>.value(false));
      CommunityWiring.wire(
        communityGate: gate,
        store: store,
        assembledSharingStatus: second,
        deferStartupDiagnostics: true,
      );
      delayed.complete(false);
      await pumpEventQueue();
      await pumpEventQueue();
    }, (error, stack) {
      unhandled.add(error);
    });
    expect(unhandled, isEmpty, reason: '$unhandled');
  });

  // 5회차 P3②: 서버 대기 기록을 읽지 못하면(준비 단계 실패) 예외가 호출자에게 가고, 다음 회복이
  // 처음부터 이어 끝낸다. 실제 저장소의 기록 표를 잠시 못 읽게 해서 만든다.
  test('a failing store-services step reaches the caller; the next recovery '
      'finishes', () async {
    final store = await CommunityStore.open();
    await store.db.execute('ALTER TABLE meta RENAME TO meta_hidden');
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    await expectLater(
      CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      throwsA(isA<DatabaseException>()),
    );
    expect(CloudAvailability.shared, isNull, reason: '읽지 못하면 설치하지 않는다');
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);
    await store.db.execute('ALTER TABLE meta_hidden RENAME TO meta');
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(CloudAvailability.shared, isNotNull);
    expect(gate.hasStore, isTrue);
    expect(SharingScope.service, isNotNull);
    expect(works, 1);
  });

  // 업로드 일시정지 읽기는 계약상 던지지 않는다(깨진·못 읽은 기록은 "없음", upload_pause.dart).
  // 회복은 그 단계에서 멈추지 않고 끝난다.
  test('a broken upload-pause record does not stop the recovery', () async {
    final store = await CommunityStore.open();
    await store.setMeta(UploadPause.metaKey, '{not json');
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(UploadPause.current.value, isNull);
    expect(works, 1);
  });

  // OWNER's typed creation-scope failures and the F6 fence are not one generic
  // open failure: each keeps its own diagnostic code, and the start-up failure
  // mark carries that same code (not a fixed string).
  group('typed open failures keep their own code', () {
    final cases = <(Object, String)>[
      for (final failure in CreationScopeFailure.values)
        (
          CreationScopeException(failure),
          CommunityAssembly.openFailureCode(CreationScopeException(failure)),
        ),
      (
        const TransferQuarantinePending(),
        'community_transfer_quarantine_pending',
      ),
      (const FileSystemException('disk fixture'), 'community_db_open_failed'),
    ];
    test('every creation-scope failure has its own code', () {
      final codes = {
        for (final f in CreationScopeFailure.values)
          CommunityAssembly.openFailureCode(CreationScopeException(f)),
      };
      expect(codes, hasLength(CreationScopeFailure.values.length));
      expect(codes, isNot(contains('community_db_open_failed')));
      expect(
        CommunityAssembly.openFailureCode(
          const CreationScopeException(CreationScopeFailure.recordMalformed),
        ),
        'community_creation_record_malformed',
      );
    });
    for (final (error, code) in cases) {
      test('$error → $code (diagnostic and start-up mark)', () async {
        expect(
          await CommunityAssembly.openStore(
            open: () => Future<CommunityStore>.error(error),
          ),
          isNull,
        );
        expect(errorsWithCode(code), hasLength(1));
        await Future<void>.delayed(Duration.zero);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString(CommunityAssembly.bootstrapFailureKey), code);
      });
    }
  });
}
