// 이슈 151 후속 V4 확대 Step 2 UI/위젯 시험:
// - CommunityAuthService._emitStartupWait `legacy_trace_present` → evaluateForSharingSetup 연계
// - CommunityUploadPanelHost: setupOffer != null 시 SharingSetupRestartNotice 노출 + 상충 _notice 억제 + 확인 호출
// - SharingSetupScreen:
//   - V4 노출(restartNotice != null) 시 _error 숨김 + 공유 시작 버튼 비활성화
//   - _saveConsentAndStart catch AuthFenceWait('legacy_trace_present'):
//     - V4 제안 열림 → _error 숨김 + SharingSetupRestartNotice 노출
//     - C4 outstanding 차단 → 사용자 결정 새 문구 controlUnfinishedSharedHistoryText 노출
//     - 판독 실패 / Opus N4(b) reauth_required → controlUnverifiableText 노출
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/sharing_recovery_texts.dart';
import 'package:safetyreport/community/sharing_restart_service.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sharing_restart_request.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';
import 'package:safetyreport/widgets/sharing_restart_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';
import '../support/pump_until.dart';

const _restartId = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _captureId = '1f8fad5b-d9cb-469f-a165-70867728950e';
const _oldIncarnation = '11111111-2222-4333-8444-555555555555';
const _ownerA = '22222222-3333-4444-8555-666666666666';
const _loginTagA = '33333333-4444-4555-8666-777777777777';
const _newInstallId = '55555555-6666-4777-8888-999999999999';
const _refA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

class _FakeNative implements SharingRestartNative {
  _FakeNative(this.answer);
  NativeRestartEligibility answer;

  @override
  Future<NativeRestartEligibility> eligibility() async => answer;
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
  _FakeSharedHistoryChannel({
    required this.readBuilder,
    required this.store,
  });

  NativeSharedHistoryRead Function() readBuilder;
  final SharingRestartRequestStore store;
  final confirmed = Completer<void>();
  int confirmCalls = 0;
  int withCaptureCompleted = 0;
  SharingRestartRecord? lastConfirmed;

  @override
  Future<T> withCapture<T>(
    Future<T> Function(NativeSharedHistoryRead) read,
  ) async {
    final result = await read(readBuilder());
    withCaptureCompleted++;
    return result;
  }

  @override
  Future<bool> confirm(
    SharedHistoryCapture capture,
    SharingRestartRecord request,
  ) async {
    confirmCalls++;
    lastConfirmed = request;
    await store.write(request);
    if (!confirmed.isCompleted) confirmed.complete();
    return true;
  }
}

class _SetupStubAuth extends StubAuthService {
  _SetupStubAuth();

  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      const ExternalAuthSession(
        ownerId: _ownerA,
        loginInstance: _loginTagA,
        usable: true,
      );

  @override
  Future<String?> sessionUserId() async => _ownerA;
}

class _SetupFakeGate extends CommunityGate {
  _SetupFakeGate({required super.accountClient})
    : super(
        config: testAuthConfig(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'official_user_1',
      );

  Object? throwOnRefreshForStart;

  @override
  Future<bool> refreshForSharingStart() async {
    if (throwOnRefreshForStart != null) throw throwOnRefreshForStart!;
    return true;
  }

  @override
  Future<bool> refreshAfterChange() async => true;

  @override
  Future<void> recordConsentAccepted() async {}

  @override
  Future<ReconfirmationResult?> continuePendingReconfirmation() async => null;

  @override
  void startPolling() {}
}

Future<String> _createB2AuthoritySnapshot(Directory dir) async {
  final dbPath = p.join(dir.path, 'community.db');
  final seedScope = p.join(
    dir.path,
    '.seed_${DateTime.now().microsecondsSinceEpoch}',
  );
  Directory(seedScope).createSync(recursive: true);
  InstallationIdentityPort.genesisReadForTest =
      () async => const InstallationIdentityPresent(_newInstallId);
  await CommunityStore.open(
    path: dbPath,
    factory: databaseFactoryFfi,
    scopeRoot: seedScope,
    creation: const CommunityCreation(creator: 'test', operation: 'seed'),
  );
  await CommunityStore.closeForTest(dbPath);
  Directory(seedScope).deleteSync(recursive: true);

  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  try {
    await db.delete(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['db_incarnation', 'creation_receipt'],
    );
    await db.insert('meta', {'key': 'db_incarnation', 'value': _oldIncarnation});
    await db.execute(AuthCommitFence.schema);
    await db.delete('auth_authority');
    await db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': _oldIncarnation,
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': _ownerA,
      'login_instance': _loginTagA,
      'pending_op_id': null,
    });
  } finally {
    await db.close();
  }
  return dbPath;
}

Future<String> _createV275UnsharedSnapshot(
  Directory dir, {
  required String fileName,
  required bool withNeutralContextRow,
  bool withUnattributedCaptureRows = true,
}) async {
  final dbPath = p.join(dir.path, fileName);
  final seedScope = p.join(
    dir.path,
    '.seed_${DateTime.now().microsecondsSinceEpoch}',
  );
  Directory(seedScope).createSync(recursive: true);
  InstallationIdentityPort.genesisReadForTest =
      () async => const InstallationIdentityPresent(_newInstallId);
  await CommunityStore.open(
    path: dbPath,
    factory: databaseFactoryFfi,
    scopeRoot: seedScope,
    creation: const CommunityCreation(creator: 'test', operation: 'seed'),
  );
  await CommunityStore.closeForTest(dbPath);
  Directory(seedScope).deleteSync(recursive: true);

  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  try {
    await db.delete(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['db_incarnation', 'creation_receipt'],
    );
    await db.insert(
      'meta',
      {'key': 'local_dataset_id', 'value': _oldIncarnation},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'meta',
      {
        'key': 'next_revision',
        'value': withUnattributedCaptureRows ? '2' : '1',
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.execute('DROP TABLE IF EXISTS auth_authority');
    await db.delete('context');
    if (withNeutralContextRow) {
      await db.insert('context', {
        'id': 1,
        'state': 'inactive',
        'contributor_fingerprint': null,
        'dataset_key': null,
        'connection_id': null,
        'writer_epoch': null,
        'consent_grant_id': null,
        'inactive_reason': 'mode_unselected',
      });
    }
    if (withUnattributedCaptureRows) {
      final payloadSha = '0' * 64;
      await db.insert('detail_status', {
        'local_dataset_id': _oldIncarnation,
        'source_report_id': 'SPP-2026-V275-UI-1',
        'c_now_label': '처리완료',
        'observed_at': '2026-10-01T00:00:00.000Z',
      });
      await db.insert('source_journal', {
        'event_id': 'ev-v275-ui-unattributed-1',
        'project_namespace': projectNamespace(testAuthConfig().supabaseUrl),
        'local_dataset_id': _oldIncarnation,
        'dataset_key': null,
        'source_report_id': 'SPP-2026-V275-UI-1',
        'source_revision': 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-01T00:00:00.000Z',
        'capture_trigger': 'sync',
        'rebuild_run_id': null,
        'schema_version': 1,
        'parser_version': 'mobile-parser-1',
        'payload_json': '{}',
        'payload_sha256': payloadSha,
        'eligible': 1,
        'contributor_fingerprint': null,
        'connection_id': null,
        'writer_epoch': null,
        'consent_grant_id': null,
        'personal_save_state': 'saved',
        'blocked_reason': 'no_active_context',
      });
      await db.insert('report_latest', {
        'local_dataset_id': _oldIncarnation,
        'source_report_id': 'SPP-2026-V275-UI-1',
        'event_id': 'ev-v275-ui-unattributed-1',
        'payload_sha256': payloadSha,
        'eligible': 1,
        'source_generation': 0,
      });
    }
  } finally {
    await db.close();
  }
  return dbPath;
}

Future<String> _createScopedContextSnapshot(
  Directory dir, {
  required String fileName,
  required String state,
  String? inactiveReason,
  required String dataset,
  String fingerprint = '0123456789abcdef0123456789abcdef',
}) async {
  final dbPath = p.join(dir.path, fileName);
  final seedScope = p.join(
    dir.path,
    '.seed_${DateTime.now().microsecondsSinceEpoch}',
  );
  Directory(seedScope).createSync(recursive: true);
  InstallationIdentityPort.genesisReadForTest =
      () async => const InstallationIdentityPresent(_newInstallId);
  await CommunityStore.open(
    path: dbPath,
    factory: databaseFactoryFfi,
    scopeRoot: seedScope,
    creation: const CommunityCreation(creator: 'test', operation: 'seed'),
  );
  await CommunityStore.closeForTest(dbPath);
  Directory(seedScope).deleteSync(recursive: true);

  final db = await databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(singleInstance: false),
  );
  try {
    await db.delete(
      'meta',
      where: 'key IN (?, ?)',
      whereArgs: ['db_incarnation', 'creation_receipt'],
    );
    await db.insert(
      'meta',
      {'key': 'local_dataset_id', 'value': _oldIncarnation},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.insert(
      'meta',
      {'key': 'next_revision', 'value': '1'},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await db.execute('DROP TABLE IF EXISTS auth_authority');
    await db.delete('context');
    await db.insert('context', {
      'id': 1,
      'state': state,
      'contributor_fingerprint': fingerprint,
      'dataset_key': dataset,
      'connection_id': '11111111-2222-4333-8444-555555555556',
      'writer_epoch': 1,
      'consent_grant_id': 'grant-1',
      'inactive_reason': inactiveReason,
    });
  } finally {
    await db.close();
  }
  return dbPath;
}

SharingRestartFacts _healthyFacts() => const SharingRestartFacts(
  android: true,
  transferBlock: null,
  personalChange: TransferRead.absent,
  communityFile: TransferRead.present,
  dbIncarnation: RestartFactValue.present(_oldIncarnation),
  authorityDbUuid: RestartFactValue.present(_oldIncarnation),
  deletionPending: TransferRead.absent,
  officialScopePending: TransferRead.absent,
  unlink: RestartUnlinkCheck.notChecked,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('unbound-ui-v4-');
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official_user_1',
    });
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() async {
    InstallationIdentityPort.genesisReadForTest = null;
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('CommunityAuthService._emitStartupWait triggers evaluateForSharingSetup on legacy_trace_present', () async {
    final oldBootstrap = AuthCommitFenceBindings.productBootstrap;
    final oldTransitions = AuthCommitFenceBindings.sessionTransitions;
    addTearDown(() {
      AuthCommitFenceBindings.productBootstrap = oldBootstrap;
      AuthCommitFenceBindings.sessionTransitions = oldTransitions;
    });

    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.productBootstrap = () async =>
        throw const AuthControlInstallationWait('legacy_trace_present', 'test_cause');

    // Stored session exists so _emitStartupWait does not early-return as signed-out.
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': _ownerA,
        'kakao_id': '123456789',
        'display_name': '테스터',
        'has_email': false,
        'connected_at': '2026-11-01T00:00:00.000Z',
        'access_token': 'tok',
        'refresh_token': 'ref',
        'expires_at': 1893456000,
        'login_instance': _loginTagA,
      }),
    });

    final legacyTriggered = Completer<void>();
    var controlRecoveryCalls = 0;
    final auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
      onControlRecoveryWait: () async => controlRecoveryCalls++,
      onLegacyTraceWait: () async {
        if (!legacyTriggered.isCompleted) legacyTriggered.complete();
      },
    );
    addTearDown(auth.state.dispose);

    await auth.load();
    await legacyTriggered.future.timeout(const Duration(seconds: 3));
    expect(controlRecoveryCalls, 0);
    expect(auth.state.value.phase, CommunityAccountPhase.preparing);
  });

  testWidgets('CommunityUploadPanelHost shows SharingSetupRestartNotice for setupOffer, suppresses conflicting notice, and confirms 10-key request', (
    tester,
  ) async {
    final snapshotPath = await tester.runAsync(
      () => _createB2AuthoritySnapshot(tempDir),
    );
    final requests = SharingRestartRequestStore(
      noBackupRoot: p.join(tempDir.path, 'nb_panel'),
    );
    final history = _FakeSharedHistoryChannel(
      store: requests,
      readBuilder: () => SharedHistoryCapture(
        kind: SharedHistoryEvidenceKind.unboundFresh,
        sourceRef: _refA,
        captureId: _captureId,
        snapshotPath: snapshotPath,
      ),
    );
    final service = SharingRestartService(
      android: true,
      native: _FakeNative(
        const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
      ),
      sharedHistory: history,
      requests: requests,
      authConfig: testAuthConfig(),
      readSharedUpload: (_) async => SharedUploadObligations.idle,
      readFacts: () async => _healthyFacts(),
      startupDecision: () => const NotTransferred('same installation'),
      newId: () => _restartId,
      nowSec: () => 1794880000,
    );
    addTearDown(() {
      service.state.dispose();
      service.setupOffer.dispose();
      service.setupBlockedByObligations.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommunityUploadPanelHost(
              sharing: const UploadPanelSharingUnavailable(),
              loader: ({serverClient}) async => const CommunityPanelData(
                clientMode: false,
                rawBackfill: {
                  'state': 'holds',
                  'stats': {'total': 1, 'available': 1, 'holds': 1},
                },
              ),
              recover: (_) async => throw StateError('forced_retry_failure'),
              restart: service,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ExpansionTile));
    await tester.pumpAndSettle();

    // Trigger _retryRaw failure so CommunityUploadPanelHost._notice becomes non-null.
    final retryButton = find.widgetWithText(TextButton, '신고 내용 다시 보내기');
    expect(retryButton, findsOneWidget);
    await tester.tap(retryButton);
    await tester.pumpAndSettle();
    const retryNotice =
        '공유 기능을 준비하다 멈췄어요. 신고 내용은 그대로예요. 다시 누르면 이어서 준비해요. '
        "계속되면 설정의 '버그 제보하기'로 알려 주세요.";
    expect(find.text(retryNotice), findsOneWidget);
    expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);

    // Evaluate V4 setupOffer -> SharingSetupRestartNotice appears and suppresses conflicting _notice!
    final offer = await tester.runAsync(() => service.evaluateForSharingSetup());
    expect(offer, isNotNull);
    expect(service.setupOffer.value, offer);
    await tester.pumpAndSettle();

    expect(find.text(SharingSetupRestartNotice.proposal), findsOneWidget);
    expect(find.byKey(const Key('sharingSetupRestart')), findsOneWidget);
    expect(find.text(retryNotice), findsNothing);

    // Tap '공유 새로 시작' -> confirmation dialog -> tap '새로 시작' -> writes 10-key request.json.
    await tester.tap(find.byKey(const Key('sharingSetupRestart')));
    await tester.pumpAndSettle();
    expect(find.text(SharingSetupRestartNotice.confirmation), findsOneWidget);

    await tester.tap(find.text('새로 시작'));
    await tester.runAsync(() async {
      final elapsed = Stopwatch()..start();
      while (!history.confirmed.isCompleted &&
          elapsed.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await tester.pump();
      }
    });
    await tester.pumpAndSettle();

    expect(history.confirmCalls, 1);
    expect(history.lastConfirmed?.isUnboundLegacy, isTrue);
    expect(history.lastConfirmed?.toWire().length, 10);
    expect(service.setupOffer.value, isNull);
    expect(service.state.value, isA<CommunityRestartPendingRelaunch>());
    expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
    expect(find.text(retryNotice), findsNothing);
  });

  group('SharingSetupScreen V4 UI integration & Opus N4(b) screen text', () {
    Future<void> pumpToConsent(
      WidgetTester tester, {
      required _SetupStubAuth auth,
      required _SetupFakeGate gate,
      required SharingRestartService restart,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          home: SharingSetupScreen(
            auth: auth,
            gate: gate,
            restart: restart,
            officialUsername: 'official_user_1',
            dbOwner: () async => '12345',
            proofBuilder: (_) async => 'test-proof',
            recordConsent: (_) async {},
            starter: (_, {required reason}) async => null,
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.byKey(const Key('sharingSetupConsent')).evaluate().isNotEmpty,
        reason: 'consent screen reached',
      );
    }

    testWidgets('When V4 offer is active on intro/consent, _error is hidden and start button is disabled', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_active'),
      );
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => SharedHistoryCapture(
          kind: SharedHistoryEvidenceKind.unboundFresh,
          sourceRef: _refA,
          captureId: _captureId,
          snapshotPath: snapshotPath,
        ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.idle,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.disconnected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient());
      addTearDown(gate.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SharingSetupScreen(
            auth: auth,
            gate: gate,
            restart: restart,
            officialUsername: 'official_user_1',
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.byKey(const Key('sharingSetupRestart')).evaluate().isNotEmpty,
        reason: 'V4 restart notice appears on intro',
      );

      // Intro start button MUST be disabled while restartNotice != null.
      final introButton = tester.widget<FilledButton>(
        find.byKey(const Key('sharingSetupLogin')),
      );
      expect(introButton.onPressed, isNull);
    });

    testWidgets('_saveConsentAndStart catching legacy_trace_present: V4 opens -> hides _error & disables consent button', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_open'),
      );
      var allowOffer = false;
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => allowOffer
            ? SharedHistoryCapture(
                kind: SharedHistoryEvidenceKind.unboundFresh,
                sourceRef: _refA,
                captureId: _captureId,
                snapshotPath: snapshotPath,
              )
            : const SharedHistoryNotApplicable(
                NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
              ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.idle,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient())
        ..throwOnRefreshForStart = const AuthControlInstallationWait(
          'legacy_trace_present',
          'test_cause',
        );
      addTearDown(gate.dispose);

      await pumpToConsent(tester, auth: auth, gate: gate, restart: restart);

      // Now enable V4 offer right before consent tap hits legacy_trace_present.
      allowOffer = true;
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sharingSetupConsent')));
      await pumpUntil(
        tester,
        () => find.byKey(const Key('sharingSetupRestart')).evaluate().isNotEmpty,
        reason: 'V4 restart notice opens after legacy_trace_present',
      );

      expect(find.text(controlUnverifiableText), findsNothing);
      expect(find.text(controlUnfinishedSharedHistoryText), findsNothing);
      expect(find.textContaining('다시 시도해 주세요'), findsNothing);
      final consentButton = tester.widget<FilledButton>(
        find.byKey(const Key('sharingSetupConsent')),
      );
      expect(consentButton.onPressed, isNull);
    });

    testWidgets('_saveConsentAndStart catching legacy_trace_present with C4 outstanding shows controlUnfinishedSharedHistoryText', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_c4'),
      );
      var c4Blocked = false;
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => c4Blocked
            ? SharedHistoryCapture(
                kind: SharedHistoryEvidenceKind.unboundFresh,
                sourceRef: _refA,
                captureId: _captureId,
                snapshotPath: snapshotPath,
              )
            : const SharedHistoryNotApplicable(
                NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
              ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.outstanding,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient())
        ..throwOnRefreshForStart = const AuthControlInstallationWait(
          'legacy_trace_present',
          'test_cause',
        );
      addTearDown(gate.dispose);

      await pumpToConsent(tester, auth: auth, gate: gate, restart: restart);
      c4Blocked = true;
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sharingSetupConsent')));
      await pumpUntil(
        tester,
        () => find.text(controlUnfinishedSharedHistoryText).evaluate().isNotEmpty,
        reason: 'C4 blocked text displayed',
      );

      expect(restart.setupBlockedByObligations.value, isTrue);
      expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
      expect(find.text(controlUnfinishedSharedHistoryText), findsOneWidget);
      expect(find.text(controlUnverifiableText), findsNothing);
    });

    testWidgets('Seed 5: SharingSetupScreen initial entry with setupOffer == null && setupBlockedByObligations == true immediately shows controlUnfinishedSharedHistoryText and disables start button without tapping', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_seed5_init'),
      );
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => SharedHistoryCapture(
          kind: SharedHistoryEvidenceKind.unboundFresh,
          sourceRef: _refA,
          captureId: _captureId,
          snapshotPath: snapshotPath,
        ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.outstanding,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.disconnected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient());
      addTearDown(gate.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SharingSetupScreen(
            auth: auth,
            gate: gate,
            restart: restart,
            officialUsername: 'official_user_1',
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find.text(controlUnfinishedSharedHistoryText).evaluate().isNotEmpty,
        reason: 'Seed 5 initial screen immediately displays C4 blocked guidance',
      );

      expect(restart.setupOffer.value, isNull);
      expect(restart.setupBlockedByObligations.value, isTrue);
      expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
      expect(find.text(controlUnfinishedSharedHistoryText), findsOneWidget);
      expect(find.text(controlUnverifiableText), findsNothing);
      final startButton = tester.widget<FilledButton>(
        find.byKey(const Key('sharingSetupLogin')),
      );
      expect(startButton.onPressed, isNull);
    });

    testWidgets('Opus N4(b) & unreadable: reauth_required session does NOT open V4 and displays controlUnverifiableText on SharingSetupScreen', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      // Real reauth_required stored session (Opus N4(b) / M1).
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'v': 1,
          'state': 'reauth_required',
          'user_id': _ownerA,
          'kakao_id': '12345',
          'display_name': '테스터',
          'has_email': false,
          'connected_at': '2026-11-01T00:00:00.000Z',
          'access_token': '',
          'refresh_token': '',
          'expires_at': 0,
          'login_instance': _loginTagA,
        }),
      });
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_reauth'),
      );
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => SharedHistoryCapture(
          kind: SharedHistoryEvidenceKind.unboundFresh,
          sourceRef: _refA,
          captureId: _captureId,
          snapshotPath: snapshotPath,
        ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient())
        ..throwOnRefreshForStart = const AuthControlInstallationWait(
          'legacy_trace_present',
          'test_cause',
        );
      addTearDown(gate.dispose);

      await pumpToConsent(tester, auth: auth, gate: gate, restart: restart);
      expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);

      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sharingSetupConsent')));
      await pumpUntil(
        tester,
        () => find.text(controlUnverifiableText).evaluate().isNotEmpty,
        reason: 'reauth_required displays controlUnverifiableText',
      );

      expect(restart.setupOffer.value, isNull);
      expect(restart.setupBlockedByObligations.value, isFalse);
      expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
      expect(find.text(controlUnverifiableText), findsOneWidget);
      expect(find.text(controlUnfinishedSharedHistoryText), findsNothing);
      expect(find.textContaining('다시 시도해 주세요'), findsNothing);
    });

    testWidgets('R1 (D14): previously visible _error text is hidden once restartNotice becomes active', (
      tester,
    ) async {
      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_d14'),
      );
      var allowOffer = false;
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => allowOffer
            ? SharedHistoryCapture(
                kind: SharedHistoryEvidenceKind.unboundFresh,
                sourceRef: _refA,
                captureId: _captureId,
                snapshotPath: snapshotPath,
              )
            : const SharedHistoryNotApplicable(
                NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
              ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.idle,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient())
        ..throwOnRefreshForStart = const AuthControlInstallationWait(
          'legacy_trace_present',
          'test_cause',
        );
      addTearDown(gate.dispose);

      await pumpToConsent(tester, auth: auth, gate: gate, restart: restart);

      // Step 1: Produce a real visible _error on SharingSetupScreen while restartNotice is null.
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sharingSetupConsent')));
      await pumpUntil(
        tester,
        () => find.text(controlUnverifiableText).evaluate().isNotEmpty,
        reason: '_error becomes visible before restartNotice activates',
      );
      expect(find.text(controlUnverifiableText), findsOneWidget);
      expect(find.byType(SharingSetupRestartNotice), findsNothing);
      expect(find.byType(SharingRestartNotice), findsNothing);

      // Step 2: Activate V4 setup offer without clearing _error (via startup phase transition).
      allowOffer = true;
      gate.publishSharingStartup(SharingStartupPhase.preparing);
      gate.publishSharingStartup(SharingStartupPhase.ready);
      await pumpUntil(
        tester,
        () => find.byKey(const Key('sharingSetupRestart')).evaluate().isNotEmpty,
        reason: 'V4 SharingSetupRestartNotice activates while _error is non-null',
      );
      expect(find.byType(SharingSetupRestartNotice), findsOneWidget);
      expect(find.text(controlUnverifiableText), findsNothing);
      final consentButtonWithOffer = tester.widget<FilledButton>(
        find.byKey(const Key('sharingSetupConsent')),
      );
      expect(consentButtonWithOffer.onPressed, isNull);

      // Step 3: Activate CommunityRestartPendingRelaunch while _error is still non-null.
      restart.state.value = const CommunityRestartPendingRelaunch();
      await tester.pumpAndSettle();
      expect(find.byType(SharingRestartNotice), findsOneWidget);
      expect(find.text(controlUnverifiableText), findsNothing);
      final consentButtonPending = tester.widget<FilledButton>(
        find.byKey(const Key('sharingSetupConsent')),
      );
      expect(consentButtonPending.onPressed, isNull);
    });

    testWidgets('R4: user-decided C4 copy matches exact literal string in constant and rendered widget tree', (
      tester,
    ) async {
      const expectedLiteral =
          '아직 서버로 보내지 못한 공유 기록이 남아 있어 공유를 새로 시작할 수 없어요. '
          "저장된 신고는 그대로예요. 앱을 지우지 말고 설정의 '버그 제보하기'로 알려 주세요.";
      expect(controlUnfinishedSharedHistoryText, expectedLiteral);

      final snapshotPath = await tester.runAsync(
        () => _createB2AuthoritySnapshot(tempDir),
      );
      final requests = SharingRestartRequestStore(
        noBackupRoot: p.join(tempDir.path, 'nb_setup_r4_literal'),
      );
      final history = _FakeSharedHistoryChannel(
        store: requests,
        readBuilder: () => SharedHistoryCapture(
          kind: SharedHistoryEvidenceKind.unboundFresh,
          sourceRef: _refA,
          captureId: _captureId,
          snapshotPath: snapshotPath,
        ),
      );
      final restart = SharingRestartService(
        android: true,
        native: _FakeNative(
          const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
        ),
        sharedHistory: history,
        requests: requests,
        authConfig: testAuthConfig(),
        readSharedUpload: (_) async => SharedUploadObligations.outstanding,
        readFacts: () async => _healthyFacts(),
        startupDecision: () => const NotTransferred('same installation'),
      );
      addTearDown(() {
        restart.state.dispose();
        restart.setupOffer.dispose();
        restart.setupBlockedByObligations.dispose();
      });

      final auth = _SetupStubAuth()
        ..kakaoId = '12345'
        ..setPhase(CommunityAccountPhase.disconnected);
      final server = FakeAccountServer(
        status: () => statusJson(consentState: 'none'),
      );
      final gate = _SetupFakeGate(accountClient: server.accountClient());
      addTearDown(gate.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: SharingSetupScreen(
            auth: auth,
            gate: gate,
            restart: restart,
            officialUsername: 'official_user_1',
          ),
        ),
      );
      await pumpUntil(
        tester,
        () => find
            .text(
              '아직 서버로 보내지 못한 공유 기록이 남아 있어 공유를 새로 시작할 수 없어요. '
              "저장된 신고는 그대로예요. 앱을 지우지 말고 설정의 '버그 제보하기'로 알려 주세요.",
            )
            .evaluate()
            .isNotEmpty,
        reason: 'exact user-decided literal text rendered in SharingSetupScreen',
      );
      expect(
        find.text(
          '아직 서버로 보내지 못한 공유 기록이 남아 있어 공유를 새로 시작할 수 없어요. '
          "저장된 신고는 그대로예요. 앱을 지우지 말고 설정의 '버그 제보하기'로 알려 주세요.",
        ),
        findsOneWidget,
      );
    });

    for (final snapshotCase in [
      (
        label: 'v2.7.5 capture shape (neutral 1-row context + unattributed capture tables)',
        fileName: 'v275_neutral_capture.db',
        withNeutralContextRow: true,
        withUnattributedCaptureRows: true,
      ),
      (
        label: 'Seed 3 0-row context + unattributed capture tables',
        fileName: 'seed3_zero_context_capture.db',
        withNeutralContextRow: false,
        withUnattributedCaptureRows: true,
      ),
      (
        label: 'Seed 3 0-row context + empty capture tables',
        fileName: 'seed3_zero_context_empty.db',
        withNeutralContextRow: false,
        withUnattributedCaptureRows: false,
      ),
    ]) {
      testWidgets('R3 + Seed 3: SharingSetupScreen hides SharingSetupRestartNotice and keeps sharingSetupLogin enabled for ${snapshotCase.label}', (
        tester,
      ) async {
        final snapshotPath = await tester.runAsync(
          () => _createV275UnsharedSnapshot(
            tempDir,
            fileName: snapshotCase.fileName,
            withNeutralContextRow: snapshotCase.withNeutralContextRow,
            withUnattributedCaptureRows:
                snapshotCase.withUnattributedCaptureRows,
          ),
        );
        final requests = SharingRestartRequestStore(
          noBackupRoot: p.join(
            tempDir.path,
            'nb_setup_${snapshotCase.fileName}',
          ),
        );
        final history = _FakeSharedHistoryChannel(
          store: requests,
          readBuilder: () => SharedHistoryCapture(
            kind: SharedHistoryEvidenceKind.unboundFresh,
            sourceRef: _refA,
            captureId: _captureId,
            snapshotPath: snapshotPath,
          ),
        );
        final restart = SharingRestartService(
          android: true,
          native: _FakeNative(
            const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
          ),
          sharedHistory: history,
          requests: requests,
          authConfig: testAuthConfig(),
          readSharedUpload: (_) async => SharedUploadObligations.idle,
          readFacts: () async => _healthyFacts(),
          startupDecision: () => const NotTransferred('same installation'),
        );
        addTearDown(() {
          restart.state.dispose();
          restart.setupOffer.dispose();
          restart.setupBlockedByObligations.dispose();
        });

        final auth = _SetupStubAuth()
          ..kakaoId = null
          ..setPhase(CommunityAccountPhase.disconnected);
        final server = FakeAccountServer(
          status: () => statusJson(consentState: 'none'),
        );
        final gate = _SetupFakeGate(accountClient: server.accountClient());
        addTearDown(gate.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: SharingSetupScreen(
              auth: auth,
              gate: gate,
              restart: restart,
              officialUsername: 'official_user_1',
            ),
          ),
        );
        await pumpUntil(
          tester,
          () => history.withCaptureCompleted > 0,
          reason: 'evaluateForSharingSetup completed on SharingSetupScreen',
        );
        await tester.pumpAndSettle();

        expect(restart.setupOffer.value, isNull);
        expect(restart.setupBlockedByObligations.value, isFalse);
        expect(find.byType(SharingSetupRestartNotice), findsNothing);
        expect(find.byKey(const Key('sharingSetupRestart')), findsNothing);
        final introButton = tester.widget<FilledButton>(
          find.byKey(const Key('sharingSetupLogin')),
        );
        expect(introButton.onPressed, isNotNull);
      });
    }

    final scopeCases = [
      (
        label: 'matching inactive gate:config_invalid context',
        state: 'inactive',
        reason: 'gate:config_invalid',
        conflict: false,
      ),
      (
        label: 'matching active context',
        state: 'active',
        reason: null as String?,
        conflict: false,
      ),
      (
        label: 'conflicting dataset a*64',
        state: 'active',
        reason: null as String?,
        conflict: true,
      ),
    ];
    for (final (index, scopeCase) in scopeCases.indexed) {
      testWidgets(
        'Integrated Reason 2 scope: ${scopeCase.label} -> V4 ${scopeCase.conflict ? 'shown' : 'hidden'} on SharingSetupScreen',
        (tester) async {
          final dataset = scopeCase.conflict
              ? 'a' * 64
              : datasetKeyForOfficialId('official_user_1');
          final snapshotPath = await tester.runAsync(
            () => _createScopedContextSnapshot(
              tempDir,
              fileName: 'scope_$index.db',
              state: scopeCase.state,
              inactiveReason: scopeCase.reason,
              dataset: dataset,
            ),
          );
          final requests = SharingRestartRequestStore(
            noBackupRoot: p.join(tempDir.path, 'nb_scope_$index'),
          );
          final history = _FakeSharedHistoryChannel(
            store: requests,
            readBuilder: () => SharedHistoryCapture(
              kind: SharedHistoryEvidenceKind.unboundFresh,
              sourceRef: _refA,
              captureId: _captureId,
              snapshotPath: snapshotPath,
            ),
          );
          final restart = SharingRestartService(
            android: true,
            native: _FakeNative(
              const NativeEligibilityNotEligible(SharingRestartRefusal.healthy),
            ),
            sharedHistory: history,
            requests: requests,
            authConfig: testAuthConfig(),
            readSharedUpload: (_) async => SharedUploadObligations.idle,
            readFacts: () async => _healthyFacts(),
            startupDecision: () => const NotTransferred('same installation'),
          );
          addTearDown(() {
            restart.state.dispose();
            restart.setupOffer.dispose();
            restart.setupBlockedByObligations.dispose();
          });

          final auth = _SetupStubAuth()
            ..kakaoId = null
            ..setPhase(CommunityAccountPhase.disconnected);
          final server = FakeAccountServer(
            status: () => statusJson(consentState: 'none'),
          );
          final gate = _SetupFakeGate(accountClient: server.accountClient());
          addTearDown(gate.dispose);

          await tester.pumpWidget(
            MaterialApp(
              home: SharingSetupScreen(
                auth: auth,
                gate: gate,
                restart: restart,
                officialUsername: 'official_user_1',
              ),
            ),
          );
          await pumpUntil(
            tester,
            () => history.withCaptureCompleted > 0,
            reason: 'evaluateForSharingSetup completed (${scopeCase.label})',
          );
          await tester.pumpAndSettle();

          final introButton = tester.widget<FilledButton>(
            find.byKey(const Key('sharingSetupLogin')),
          );
          if (scopeCase.conflict) {
            expect(restart.setupOffer.value, isNotNull);
            expect(
              find.byKey(const Key('sharingSetupRestart')),
              findsOneWidget,
            );
            expect(introButton.onPressed, isNull);
          } else {
            expect(restart.setupOffer.value, isNull);
            expect(restart.setupBlockedByObligations.value, isFalse);
            expect(find.byType(SharingSetupRestartNotice), findsNothing);
            expect(
              find.byKey(const Key('sharingSetupRestart')),
              findsNothing,
            );
            expect(introButton.onPressed, isNotNull);
          }
        },
      );
    }
  });
}
