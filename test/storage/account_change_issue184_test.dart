// 이슈 184 종단·단위·차단 회귀 시험:
// - 실제 ControllerSessionTransitions.apply(login/logout, explicitRecovery: true)
// - 실제 CommunityGate.evaluate() / deactivateContext
// - 실제 transitions.officialScope 중단(AccountChangeGuard.afterFenceForTest)
// - 실제 CommunityWiring.sharedScopeReaderFor + LocalDbService.readLocalSharedEvidence (Opus C4)
// - Opus C1 (닫힌 사유 목록 없음 + state='inactive' + 10개 계약 열 완전 일치)
// - Opus C3(a) / C5-5 (자기 officialScope transitioning 안전 종결 + authorityFromRows/recoverAtStartup/judgeRestartOffer)
// - §2.3 + §6 Option B (206↔로컬, 로컬→206 승격, 서로 다른 두 206 userId X→Y에서 X 귀속 보존·Y 오귀속 차단)
// - Neon 조건 1/3/4 (4개 사전 검사, target_descriptor 원형 일치, adopt_fence 재평가, completed 범위 축소, R ack 유실 승격)
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/pending_account_change.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing_restart_state.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/shared_history_upload_obligations.dart';
import 'package:safetyreport/services/sharing_restart_facts.dart';
import 'package:safetyreport/services/sharing_restart_judge.dart';
import 'package:safetyreport/services/sharing_restart_native.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/auth/auth_fence_fixture.dart' show ProtectionPort;
import '../community/fake_account.dart'
    show FakeAccountServer, StubAuthService, ownerOk, pcGateOk, testAuthConfig;
import '../support/darwin_host_storage.dart';

class _DenyHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('blocked: issue 184 recovery must not call HTTP');
}

class _HexStubAuthService extends StubAuthService {
  _HexStubAuthService(this._fp);
  final String _fp;
  @override
  Future<String?> sessionFingerprint() async =>
      state.value.phase == CommunityAccountPhase.disconnected ? null : _fp;
}

/// Real secure-storage-backed session state driven through real
/// `ControllerSessionTransitions.apply(login/logout)` and `officialScope`.
class _Issue184Harness {
  static const kakaoId = '910001';
  static const ownerX = '11111111-1111-4111-8111-111111111111';
  static const ownerY = '22222222-2222-4222-8222-222222222222';
  static const datasetKeyX =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  static const connectionIdX = '33333333-3333-4333-8333-333333333333';
  static const grantIdX = '44444444-4444-4444-8444-444444444444';
  static const policySha =
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  static const targetA = 'account-a';
  static const targetB = 'account-b';
  static const projectNamespace = 'https://proj.supabase.test';

  late String dbUuid;

  late Directory dir;
  late String scopeRoot;
  late CommunityStore store;
  late AuthCommitFence fence;
  late ProtectionPort protection;
  late AuthTransitionController controller;
  late ControllerSessionTransitions transitions;
  late CommunityAuthService auth;
  late String initialDataset;

  final realKakao = LocalDbService.currentKakaoId;
  final realIdentity = LocalDbService.accountChangeIdentity;
  final realBackup = LocalDbService.accountBackupDirectory;
  final realAuthInstance = CommunityAuthService.configuredProvider;

  int releaseCalls = 0;
  int remoteResetCalls = 0;
  String? latchHeld;
  int loginCounter = 0;
  String? currentUserId;
  String? currentLoginInstance;
  String? currentConnectedAt;
  bool sessionUsable = false;
  SharedSessionKind? overrideSessionKind;
  String? overrideSessionOwnerId;
  String? overrideSessionLoginInstance;
  List<SharedHistoryEvidence> sessionHistory = const [];
  bool selectionMayQuery = true;
  bool selectionHadConsent = false;
  SharedOwnedActivity ownedActivity = SharedOwnedActivity.none;
  Future<void> Function()? onSessionInspect;

  String get targetDigestB => officialChangeTargetDigest(targetB);
  String get fpX => sharedScopeOwnerFingerprint(ownerX);
  String get fpY => sharedScopeOwnerFingerprint(ownerY);
  String get localFp => LocalDbService.localOwnerFingerprint(kakaoId);

  Future<void> setUp() async {
    configureDarwinHostForTest();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    HttpOverrides.global = _DenyHttp();
    dir = await Directory.systemTemp.createTemp('sr-issue184-');
    scopeRoot = '${dir.path}/scope';
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.sharingSelected: true,
    });
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());

    LocalDbService.currentKakaoId = () async => kakaoId;
    LocalDbService.accountBackupDirectory = () => dir;
    LocalDbService.onAccountChangePrepared = null;
    AccountChangeGuard.afterFenceForTest = null;

    store = await CommunityStore.open(scopeRoot: scopeRoot);
    dbUuid = (await store.meta('db_incarnation'))!;
    fence = AuthCommitFence(store: store, dbUuid: dbUuid);
    protection = ProtectionPort();
    controller = AuthTransitionController(fence: fence, protection: protection);
    transitions = ControllerSessionTransitions(controller);
    AuthCommitFenceBindings.sessionTransitions = transitions;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          final id = (call.arguments as Map?)?['lease_id'] as String?;
          if (call.method == 'authLockSessionAcquire') {
            if (latchHeld != null && latchHeld != id) return false;
            latchHeld = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            if (latchHeld == id) latchHeld = null;
            return null;
          }
          throw MissingPluginException();
        });

    auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
      sessionTransitions: transitions,
    );
    CommunityAuthService.instance = auth;

    SharingScope.install(
      SharingStatusService(
        serverCheck: () async =>
            throw StateError('blocked: sharing server check'),
      ),
    );

    LocalDbService.accountChangeIdentity = () async {
      if (sessionUsable &&
          currentUserId != null &&
          currentConnectedAt != null) {
        return (
          kakaoId: kakaoId,
          fingerprint: sharedScopeOwnerFingerprint(currentUserId!),
          connectedAt: currentConnectedAt!,
        );
      }
      return null;
    };

    // Seed personal DB owner + sample data for account-a.
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, kakaoId);
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': 'report-1',
      'category': 'traffic',
      '신고번호': 'SPP-184',
      '신고내용': '이슈 184 시험 데이터',
    });
    await db.insert('report_override', {
      'ID': 'report-1',
      'column_name': '신고내용',
      'value': '수정값',
      'updated_at': 1,
    });
    await LocalDbService.setMeta('watchlist', 'SPP-184');
    initialDataset = await store.localDatasetId();
  }

  Future<void> tearDown() async {
    AccountChangeGuard.afterFenceForTest = null;
    LocalDbService.onAccountChangePrepared = null;
    LocalDbService.currentKakaoId = realKakao;
    LocalDbService.accountChangeIdentity = realIdentity;
    LocalDbService.accountBackupDirectory = realBackup;
    if (realAuthInstance != null) {
      CommunityAuthService.instance = realAuthInstance!;
    }
    AuthCommitFenceBindings.sessionTransitions = null;
    SharingScope.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    HttpOverrides.global = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  }

  Future<void> writeStoredSession({
    required String? userId,
    required String? loginInstance,
    required String? connectedAt,
    required String state,
    int expiresAt = 4102444800,
  }) async {
    const storage = FlutterSecureStorage();
    if (userId == null) {
      await storage.delete(key: CommunityAuthService.sessionKey);
      currentUserId = null;
      currentLoginInstance = null;
      currentConnectedAt = null;
      sessionUsable = false;
      auth.state.value = const CommunityAuthState(
        CommunityAccountPhase.disconnected,
      );
      return;
    }
    final accessToken =
        'fixture.${base64Url.encode(utf8.encode(jsonEncode({'iss': '$projectNamespace/auth/v1', 'sub': userId})))}.fixture';
    final payload = jsonEncode({
      'v': 1,
      'user_id': userId,
      'login_instance': loginInstance,
      'access_token': accessToken,
      'refresh_token': 'ref-$loginInstance',
      'expires_at': expiresAt,
      'state': state,
      'display_name': '테스터',
      'has_email': false,
      'connected_at': connectedAt,
      'kakao_id': kakaoId,
    });
    await storage.write(key: CommunityAuthService.sessionKey, value: payload);
    currentUserId = userId;
    currentLoginInstance = loginInstance;
    currentConnectedAt = connectedAt;
    sessionUsable = state == 'active' && expiresAt > 0;
    auth.state.value = CommunityAuthState(
      sessionUsable
          ? CommunityAccountPhase.connected
          : CommunityAccountPhase.reauthRequired,
      account: const CommunityAccountInfo(displayName: '테스터'),
    );
  }

  Future<ExternalAuthSession?> readExternalSession() async {
    if (currentUserId == null || currentLoginInstance == null) return null;
    return ExternalAuthSession(
      ownerId: currentUserId,
      loginInstance: currentLoginInstance,
      usable: sessionUsable,
    );
  }

  /// Real login through `ControllerSessionTransitions.apply(login)`.
  Future<void> applyRealLogin({
    String userId = ownerX,
    bool explicitRecovery = false,
  }) async {
    loginCounter++;
    final loginInstance = 'login-$userId-$loginCounter';
    final connectedAt =
        '2026-10-21T00:00:${loginCounter.toString().padLeft(2, '0')}.000Z';
    await transitions.apply(
      AuthSessionChange(
        AuthTransitionTarget.login(userId, loginInstance),
        explicitRecovery: explicitRecovery,
      ),
      effect: () => writeStoredSession(
        userId: userId,
        loginInstance: loginInstance,
        connectedAt: connectedAt,
        state: 'active',
      ),
      readSession: readExternalSession,
    );
  }

  /// Real logout through `ControllerSessionTransitions.apply(logout)`.
  Future<void> applyRealLogout({bool explicitRecovery = false}) async {
    await transitions.apply(
      AuthSessionChange(
        AuthTransitionTarget.logout(),
        explicitRecovery: explicitRecovery,
      ),
      effect: () => writeStoredSession(
        userId: null,
        loginInstance: null,
        connectedAt: null,
        state: 'disconnected',
      ),
      readSession: readExternalSession,
    );
  }

  /// Real reauth transition through `ControllerSessionTransitions.apply(reauth)`.
  Future<void> applyRealReauthRequired({bool explicitRecovery = false}) async {
    final uid = currentUserId!;
    final li = currentLoginInstance!;
    final ca = currentConnectedAt!;
    await transitions.apply(
      AuthSessionChange(
        AuthTransitionTarget.reauth(uid, li),
        explicitRecovery: explicitRecovery,
      ),
      effect: () => writeStoredSession(
        userId: uid,
        loginInstance: li,
        connectedAt: ca,
        state: 'reauth_required',
        expiresAt: 0,
      ),
      readSession: readExternalSession,
    );
  }

  Future<void> seedActiveContext({String owner = ownerX}) async {
    await store.setContext({
      'contributor_fingerprint': sharedScopeOwnerFingerprint(owner),
      'connection_id': connectionIdX,
      'writer_epoch': 1,
      'consent_grant_id': grantIdX,
      'dataset_key': datasetKeyX,
      'policy_version': '2026-10-01',
      'consent_text_sha256': policySha,
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
  }

  /// Runs real `CommunityGate.evaluate()` (`refreshNow`), which writes either
  /// `official_account_change_required` (unfenced) or `gate:verification_required`
  /// (already fenced with pending disposition).
  Future<String> runRealGateEvaluate() async {
    final stubAuth = _HexStubAuthService(fpX)
      ..setPhase(
        sessionUsable
            ? CommunityAccountPhase.connected
            : CommunityAccountPhase.disconnected,
      );
    final server = FakeAccountServer();
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      checkAccountChangeComplete: LocalDbService.requireAccountChangeComplete,
      serverGate: pcGateOk,
      config: testAuthConfig(),
      auth: stubAuth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => targetA,
    );
    try {
      final state = await gate.refreshNow();
      expect(
        state.state,
        anyOf('official_account_change_required', 'verification_required'),
      );
      return state.state;
    } finally {
      gate.dispose();
    }
  }

  SharedScopeReader Function(CommunityStore) scopeReaderFactory() {
    final sessionReader = _HarnessSessionReader(this);
    return (CommunityStore s) => SharedScopeReader(
      store: s,
      sessions: sessionReader,
      readLocal: LocalDbService.readLocalSharedEvidence,
      readSelection: () async => SharedSelectionEvidence(
        mayQueryServer: selectionMayQuery,
        hadValidConsent: selectionHadConsent,
      ),
      readOwnedActivity: () async => ownedActivity,
    );
  }

  Future<bool> runAccountChange({
    String target = targetB,
    bool resetRequired = true,
    bool allowCompletedRecovery = false,
    bool useRealWiring = false,
    Future<void> Function({AccountChangeGuard? guard})? releaseBinding,
  }) {
    return LocalDbService.prepareOfficialAccountChange(
      resetRequired: resetRequired,
      targetUsername: target,
      allowCompletedRecovery: allowCompletedRecovery,
      confirmReset: () async => true,
      remoteResetRequired: () async {
        remoteResetCalls++;
        return true;
      },
      releaseBinding:
          releaseBinding ??
          ({guard}) async {
            releaseCalls++;
            if (guard != null) {
              await guard.write('release_binding', (tx) async {
                await guard.deactivate(tx);
              });
            }
          },
      scopeReader: useRealWiring
          ? (s) => CommunityWiring.sharedScopeReaderFor(
              s,
              readLocal: LocalDbService.readLocalSharedEvidence,
              auth: auth,
            )
          : scopeReaderFactory(),
      scopeRoot: scopeRoot,
    );
  }

  Future<Map<String, dynamic>?> readPhase() async {
    final raw = await LocalDbService.getMeta(
      LocalDbService.officialChangePhaseKey,
    );
    return raw == null
        ? null
        : (jsonDecode(raw) as Map).cast<String, dynamic>();
  }

  Future<Map<String, Object?>?> readFenceRecord() async {
    final raw = await store.meta(sharedScopeChangeRecordKey);
    return raw == null
        ? null
        : (jsonDecode(raw) as Map).cast<String, Object?>();
  }

  Future<void> expectCompleted({
    required String expectedDataset,
    bool expectSharingBlocked = true,
  }) async {
    final p = (await readPhase())!;
    expect(p['stage'], 'completed');
    expect(
      await LocalDbService.getMeta(LocalDbService.officialChangePendingKey),
      isNull,
    );
    expect(
      await LocalDbService.getMeta(LocalDbService.officialRestartKey),
      'true',
    );
    final backupPath = p['backup'] as String;
    if (await AccountRecoveryFiles.ownsPath(
      File(backupPath),
      rootOverride: dir,
    )) {
      expect(File(backupPath).existsSync(), isFalse);
    }
    final db = await LocalDbService.db;
    expect(await db.query('reports'), isEmpty);
    expect(await db.query('report_override'), isEmpty);
    expect(await LocalDbService.getMeta('watchlist'), isNull);
    expect(await store.localDatasetId(), expectedDataset);
    if (expectSharingBlocked) {
      expect(await SharingWorkAdmission.read(store), isNull);
    }
  }
}

class _HarnessSessionReader implements SharedScopeSessionReader {
  _HarnessSessionReader(this.h);
  final _Issue184Harness h;

  @override
  Future<SharedSessionInspection> inspectSharedSessionStrict() async {
    await h.onSessionInspect?.call();
    final kind =
        h.overrideSessionKind ??
        (h.currentUserId == null
            ? SharedSessionKind.absent
            : (h.sessionUsable
                  ? SharedSessionKind.usable
                  : SharedSessionKind.inactive));
    final ownerId = h.overrideSessionOwnerId ?? h.currentUserId;
    final loginInstance =
        h.overrideSessionLoginInstance ?? h.currentLoginInstance;
    return SharedSessionInspection(
      kind: kind,
      sourceStamp: sha256
          .convert(
            utf8.encode(
              '${kind.name}|$ownerId|$loginInstance|${h.currentConnectedAt}|${h.sessionHistory.length}',
            ),
          )
          .toString(),
      ownerId: ownerId,
      loginInstance: loginInstance,
      kakaoMemberId: ownerId == null ? null : _Issue184Harness.kakaoId,
      connectedAt: h.currentConnectedAt,
      projectNamespace: ownerId == null
          ? null
          : _Issue184Harness.projectNamespace,
      history: h.sessionHistory,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. All stages survive real re-login + gate deactivation (Opus C1)', () {
    test(
      'prepared (local fence) completes after real re-login + CommunityGate.evaluate',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        // Force local fence start via expired/inactive session.
        await h.applyRealReauthRequired();

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('injected_crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final mid = (await h.readPhase())!;
        expect(mid['stage'], 'prepared');
        final toDataset = mid['to_dataset'] as String;

        // Real re-login (changes connected_at & login_instance, writes auth_identity_transition)
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );
        expect(
          (await h.store.context())?['inactive_reason'],
          'auth_identity_transition',
        );
        // Real gate evaluate runs with pending disposition (returns verification_required;
        // context stays inactive with auth_identity_transition or gate:verification_required).
        final gateState = await h.runRealGateEvaluate();
        expect(gateState, 'verification_required');
        expect(
          (await h.store.context())?['inactive_reason'],
          anyOf('auth_identity_transition', 'gate:verification_required'),
        );

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);
        await h.expectCompleted(expectedDataset: toDataset);
      },
    );

    test(
      'prepared (sharedMode officialScope with active context) completes after real re-login + gate',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('injected_crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final mid = (await h.readPhase())!;
        expect(mid['stage'], 'prepared');
        expect((mid['context_before'] as Map)['state'], 'active');
        expect(mid['auth_owner_id'], _Issue184Harness.ownerX);
        expect(await h.readFenceRecord(), isNull);
        final toDataset = mid['to_dataset'] as String;

        // Real re-login recovers transitioning authority & overwrites inactive_reason.
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );
        await h.runRealGateEvaluate();

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);
        final fence = (await h.readFenceRecord())!;
        expect(fence['remote_disposition'], 'pending');
        await h.expectCompleted(expectedDataset: toDataset);
      },
    );

    for (final afterR in [false, true]) {
      test(
        'central_released (afterR=$afterR) completes after real re-login + gate',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if ((!afterR && step == 'C') || (afterR && step == 'R')) {
              throw AccountChangeFailure('injected_crash_$step');
            }
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;

          final mid = (await h.readPhase())!;
          expect(mid['stage'], 'central_released');
          final toDataset = mid['to_dataset'] as String;
          expect(
            await h.store.localDatasetId(),
            afterR ? toDataset : h.initialDataset,
          );

          await h.applyRealLogin(
            userId: _Issue184Harness.ownerX,
            explicitRecovery: true,
          );
          await h.runRealGateEvaluate();

          h.releaseCalls = 0;
          h.remoteResetCalls = 0;
          expect(await h.runAccountChange(), isTrue);
          expect(h.releaseCalls, 0);
          expect(h.remoteResetCalls, 0);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );

      test(
        'local_revoked (afterR=$afterR) completes after real re-login + gate',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();
          await h.applyRealReauthRequired();

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if ((!afterR && step == 'C') || (afterR && step == 'R')) {
              throw AccountChangeFailure('injected_crash_$step');
            }
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;

          final mid = (await h.readPhase())!;
          expect(mid['stage'], 'local_revoked');
          final toDataset = mid['to_dataset'] as String;

          await h.applyRealLogin(
            userId: _Issue184Harness.ownerX,
            explicitRecovery: true,
          );
          await h.runRealGateEvaluate();

          h.releaseCalls = 0;
          h.remoteResetCalls = 0;
          expect(await h.runAccountChange(), isTrue);
          expect(h.releaseCalls, 0);
          expect(h.remoteResetCalls, 0);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    }

    test('personal_reset completes after real re-login + gate', () async {
      final h = _Issue184Harness();
      await h.setUp();
      addTearDown(h.tearDown);

      await h.applyRealLogin(userId: _Issue184Harness.ownerX);
      await h.seedActiveContext();

      AccountChangeGuard.afterFenceForTest = (step, _) async {
        if (step == 'W') throw const AccountChangeFailure('injected_crash_W');
      };
      await expectLater(
        h.runAccountChange(),
        throwsA(isA<AccountChangeFailure>()),
      );
      AccountChangeGuard.afterFenceForTest = null;

      final mid = (await h.readPhase())!;
      expect(mid['stage'], 'personal_reset');
      final toDataset = mid['to_dataset'] as String;

      await h.applyRealLogin(
        userId: _Issue184Harness.ownerX,
        explicitRecovery: true,
      );
      await h.runRealGateEvaluate();

      h.releaseCalls = 0;
      h.remoteResetCalls = 0;
      expect(await h.runAccountChange(), isTrue);
      expect(h.releaseCalls, 0);
      expect(h.remoteResetCalls, 0);
      await h.expectCompleted(expectedDataset: toDataset);
    });

    test(
      'completed (allowCompletedRecovery) completes after real re-login + gate without writing fake fence',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        expect(await h.runAccountChange(), isTrue);

        final done = (await h.readPhase())!;
        expect(done['stage'], 'completed');
        final toDataset = done['to_dataset'] as String;

        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );
        await h.store.deactivateContext('official_account_change_required');

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(allowCompletedRecovery: true), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);
        expect(await h.readFenceRecord(), isNull);
        expect(await h.store.meta('access_explicit_denial_v1'), isNull);
        expect(await h.store.localDatasetId(), toDataset);
      },
    );

    for (final reason in [
      'update_required',
      'gate:verification_required',
      'sharing_unselected',
      'gate:official_account_change_required',
      'official_account_mismatch',
    ]) {
      test(
        'Opus C1: arbitrary gate inactive_reason ($reason) with identical 10 scope cols completes',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();
          await h.applyRealReauthRequired();

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'P') throw const AccountChangeFailure('crash_P');
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;
          final toDataset = (await h.readPhase())!['to_dataset'] as String;

          await h.applyRealLogin(
            userId: _Issue184Harness.ownerX,
            explicitRecovery: true,
          );
          await h.store.deactivateContext(reason);
          expect((await h.store.context())?['inactive_reason'], reason);

          expect(await h.runAccountChange(), isTrue);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    }
  });

  group(
    '2. Interrupted own officialScope transitioning safe closure (Opus C3 / C5-5)',
    () {
      for (final crashStep in ['P', 'C', 'R', 'W', 'F']) {
        test(
          'direct resume after officialScope crash at $crashStep closes transitioning row safely',
          () async {
            final h = _Issue184Harness();
            await h.setUp();
            addTearDown(h.tearDown);

            await h.applyRealLogin(userId: _Issue184Harness.ownerX);
            await h.seedActiveContext();

            AccountChangeGuard.afterFenceForTest = (step, _) async {
              if (step == crashStep) {
                throw AccountChangeFailure('official_scope_crash_$step');
              }
            };
            await expectLater(
              h.runAccountChange(),
              throwsA(isA<AccountChangeFailure>()),
            );
            AccountChangeGuard.afterFenceForTest = null;

            final mid = (await h.readPhase())!;
            final toDataset = mid['to_dataset'] as String;
            final beforeAuth = (await h.fence.readAuthority())!;
            expect(beforeAuth.phase, AuthPhase.transitioning);
            expect(beforeAuth.row['transition_kind'], 'officialScope');
            expect(beforeAuth.pendingOpId, mid['operation_id']);
            expect(
              beforeAuth.row['target_descriptor'],
              AuthTransitionTarget.officialScope(
                beforeAuth.ownerId!,
                beforeAuth.loginInstance!,
                h.targetDigestB,
              ).descriptor,
            );
            // External callers still see identity_transition_pending before resume.
            final preAssess = await h.scopeReaderFactory()(h.store).assess();
            expect(preAssess.kind, SharedScopeKind.pending);
            expect(preAssess.reason, 'identity_transition_pending');

            // Direct resume WITHOUT re-login (same connected_at & login_instance).
            h.releaseCalls = 0;
            h.remoteResetCalls = 0;
            expect(
              await h.runAccountChange(
                allowCompletedRecovery: crashStep == 'F',
              ),
              isTrue,
            );
            expect(h.releaseCalls, 0);
            expect(h.remoteResetCalls, 0);

            // Verify CAS row shape and Opus C5-5 consumers.
            final rows = await h.store.db.query('auth_authority');
            final afterAuth = AuthCommitFence.authorityFromRows(
              tablePresent: true,
              rows: rows,
            )!;
            expect(afterAuth.phase, AuthPhase.reauthRequired);
            expect(afterAuth.generation, beforeAuth.generation + 1);
            expect(afterAuth.pendingOpId, isNull);
            expect(afterAuth.row['transition_kind'], isNull);
            expect(afterAuth.row['target_descriptor'], isNull);

            // recoverAtStartup no longer sees pending officialScope.
            expect(
              await h.transitions.recoverAtStartup(
                readSession: h.readExternalSession,
              ),
              AuthStartupRecovery.none,
            );

            // judgeRestartOffer is no longer blocked by officialScopePending
            // (derived through the product helper officialScopePendingFrom).
            expect(
              officialScopePendingFrom(beforeAuth),
              TransferRead.present,
            );
            final officialPendingFact = officialScopePendingFrom(afterAuth);
            expect(officialPendingFact, TransferRead.absent);
            final offer = judgeRestartOffer(
              const NativeEligibilityTarget(
                SharingRestartVerdict.damagedAfterRecovery,
              ),
              SharingRestartFacts(
                android: true,
                transferBlock: null,
                personalChange: TransferRead.absent,
                communityFile: TransferRead.present,
                dbIncarnation: RestartFactValue.present(h.dbUuid),
                authorityDbUuid: RestartFactValue.present(afterAuth.dbUuid),
                deletionPending: TransferRead.absent,
                officialScopePending: officialPendingFact,
                unlink: RestartUnlinkCheck.linked,
              ),
            );
            expect(offer, isA<RestartOffered>());

            if (crashStep == 'F') {
              // §2.6: completed stage must NOT write fake pending fence or denial.
              expect(await h.readFenceRecord(), isNull);
              expect(await h.store.meta('access_explicit_denial_v1'), isNull);
              expect(await h.store.localDatasetId(), toDataset);
            } else {
              expect(
                (await h.readFenceRecord())?['remote_disposition'],
                'pending',
              );
              await h.expectCompleted(expectedDataset: toDataset);
            }
          },
        );
      }

      test(
        'officialScope crash followed by explicitRecovery logout completes via local path',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'P') throw const AccountChangeFailure('crash_P');
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;
          final toDataset = (await h.readPhase())!['to_dataset'] as String;

          await h.applyRealLogout(explicitRecovery: true);
          expect((await h.fence.readAuthority())!.phase, AuthPhase.loggedOut);

          h.releaseCalls = 0;
          h.remoteResetCalls = 0;
          expect(await h.runAccountChange(), isTrue);
          expect(h.releaseCalls, 0);
          expect(h.remoteResetCalls, 0);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    },
  );

  group(
    '3. Opus C4: real CommunityWiring.sharedScopeReaderFor inside _withFileExclusive',
    () {
      test(
        'real CommunityWiring.sharedScopeReaderFor + readLocalSharedEvidence completes without deadlock',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'P') throw const AccountChangeFailure('crash_P');
          };
          await expectLater(
            h.runAccountChange(useRealWiring: true),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;
          final toDataset = (await h.readPhase())!['to_dataset'] as String;

          await h.applyRealLogin(
            userId: _Issue184Harness.ownerX,
            explicitRecovery: true,
          );
          await h.runRealGateEvaluate();

          // Exercises prepareLocalOfficialScopeChange INSIDE LocalDbService._withFileExclusive
          // using the REAL CommunityWiring.sharedScopeReaderFor + LocalDbService.readLocalSharedEvidence.
          expect(await h.runAccountChange(useRealWiring: true), isTrue);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    },
  );

  group('4. Kind-aware fingerprint, not_applicable upgrade & Option B (X -> Y)', () {
    test(
      '206 session -> logout/reauthRequired completes all interrupted stages with HTTP 0',
      () async {
        for (final step in ['P', 'C', 'W']) {
          final h = _Issue184Harness();
          await h.setUp();
          try {
            await h.applyRealLogin(userId: _Issue184Harness.ownerX);
            await h.seedActiveContext();

            AccountChangeGuard.afterFenceForTest = (s, _) async {
              if (s == step) throw AccountChangeFailure('crash_$s');
            };
            await expectLater(
              h.runAccountChange(),
              throwsA(isA<AccountChangeFailure>()),
            );
            AccountChangeGuard.afterFenceForTest = null;
            final toDataset = (await h.readPhase())!['to_dataset'] as String;

            if (step == 'P') {
              await h.applyRealLogout(explicitRecovery: true);
            } else {
              await h.applyRealReauthRequired(explicitRecovery: true);
            }

            h.releaseCalls = 0;
            h.remoteResetCalls = 0;
            expect(await h.runAccountChange(), isTrue);
            expect(h.releaseCalls, 0);
            expect(h.remoteResetCalls, 0);
            await h.expectCompleted(expectedDataset: toDataset);
          } finally {
            await h.tearDown();
          }
        }
      },
    );

    test(
      'local provenAbsent (not_applicable) stays local and passes F without identity_changed',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        // No 206 session, no auth_authority, no context -> provenAbsent.
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final mid = (await h.readPhase())!;
        expect(mid['stage'], 'prepared');
        expect(mid['fingerprint'], h.localFp);
        expect(
          (await h.readFenceRecord())?['remote_disposition'],
          'not_applicable',
        );
        final toDataset = mid['to_dataset'] as String;

        // Resume still local: F moves pending -> provenAbsent without identity_changed.
        expect(await h.runAccountChange(), isTrue);
        expect(
          (await h.readFenceRecord())?['remote_disposition'],
          'not_applicable',
        );
        expect(await h.store.meta('access_explicit_denial_v1'), isNull);
        await h.expectCompleted(
          expectedDataset: toDataset,
          expectSharingBlocked: false,
        );
      },
    );

    for (final crashStep in ['P', 'R']) {
      test(
        'local not_applicable interrupted at $crashStep -> real 206 login upgrades to pending',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == crashStep) throw AccountChangeFailure('crash_$step');
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;

          final mid = (await h.readPhase())!;
          final toDataset = mid['to_dataset'] as String;
          expect(
            (await h.readFenceRecord())?['remote_disposition'],
            'not_applicable',
          );
          if (crashStep == 'R') {
            expect(mid['stage'], 'local_revoked');
            expect(mid['remote_disposition'], 'not_applicable');
            expect(await h.store.localDatasetId(), toDataset);
          }

          // Real 206 login happens before resuming.
          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          expect((await h.fence.readAuthority())!.phase, AuthPhase.stable);

          h.releaseCalls = 0;
          h.remoteResetCalls = 0;
          expect(await h.runAccountChange(), isTrue);
          expect(h.releaseCalls, 0);
          expect(h.remoteResetCalls, 0);

          final fence = (await h.readFenceRecord())!;
          expect(fence['remote_disposition'], 'pending');
          expect(
            (await h.fence.readAuthority())!.phase,
            AuthPhase.reauthRequired,
          );
          expect(
            await h.store.meta('access_explicit_denial_v1'),
            'reauth_required',
          );
          final done = (await h.readPhase())!;
          expect(done['remote_disposition'], 'pending');
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    }

    test(
      'Option B (i): already-fenced X resumed after Y login preserves owner X and blocks Y',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext(owner: _Issue184Harness.ownerX);
        await h.applyRealReauthRequired();

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'C') throw const AccountChangeFailure('crash_C');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;
        final toDataset = (await h.readPhase())!['to_dataset'] as String;

        // Now user logs in with DIFFERENT 206 userId Y (same Kakao member).
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerY,
          explicitRecovery: true,
        );

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);

        final fence = (await h.readFenceRecord())!;
        expect(fence['remote_disposition'], 'pending');
        final scopes = fence['remote_scopes'] as List;
        expect(scopes, hasLength(1));
        expect((scopes.single as Map)['owner'], _Issue184Harness.ownerX);
        expect(
          (scopes.single as Map)['owner'],
          isNot(_Issue184Harness.ownerY),
        );
        await h.expectCompleted(expectedDataset: toDataset);
      },
    );

    test(
      'Option B (ii): 2.8.0+ unfenced X (with auth_owner_id) resumed after Y login preserves owner X, filters Y history, rejects Y PendingAccountChangeSource',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext(owner: _Issue184Harness.ownerX);

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final mid = (await h.readPhase())!;
        expect(mid['auth_owner_id'], _Issue184Harness.ownerX);
        expect(await h.readFenceRecord(), isNull);
        final toDataset = mid['to_dataset'] as String;

        // User re-registers with different 206 userId Y (same Kakao member) and has Y history.
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerY,
          explicitRecovery: true,
        );
        h.sessionHistory = [
          SharedHistoryEvidence(
            accountFingerprint: h.fpX,
            localMemberId: _Issue184Harness.kakaoId,
            grantId: _Issue184Harness.grantIdX,
            datasetKey: _Issue184Harness.datasetKeyX,
          ),
          SharedHistoryEvidence(
            accountFingerprint: h.fpY,
            localMemberId: _Issue184Harness.kakaoId,
            grantId: '66666666-6666-4666-8666-666666666666',
            datasetKey:
                'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
          ),
        ];

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);

        final rawFence = (await h.store.meta(sharedScopeChangeRecordKey))!;
        final fence = jsonDecode(rawFence) as Map<String, Object?>;
        expect(fence['remote_disposition'], 'pending');
        final scopes = fence['remote_scopes'] as List;
        expect(scopes, hasLength(1));
        final scope = scopes.single as Map;
        expect(scope['owner'], _Issue184Harness.ownerX);
        expect(scope['owner'], isNot(_Issue184Harness.ownerY));
        final recordedHistory = scope['history'] as List;
        expect(recordedHistory, hasLength(1));
        expect((recordedHistory.single as Map)['account'], h.fpX);
        expect(
          recordedHistory.any((e) => (e as Map)['account'] == h.fpY),
          isFalse,
        );

        // Canonical PendingAccountChangeSource.parse contrast using the exact
        // emitted remote_scopes owner/history: owner X passes while owner Y is
        // rejected (note: the live DB receipts include dataset_rotated from R,
        // which PendingAccountChangeSource.parse separately rejects on both).
        final canonicalCtx = Map<String, Object?>.of(
          scope['context'] as Map<String, Object?>,
        )..['inactive_reason'] = 'official_account_change';
        final canonicalFence = jsonEncode({
          ...fence,
          'remote_scopes': [
            {
              'owner': scope['owner'],
              'namespace': scope['namespace'],
              'context': canonicalCtx,
              'history': recordedHistory,
            },
          ],
        });
        const canonicalOpId = '77777777-7777-4777-8777-777777777771';
        const canonicalLease = '88888888-8888-4888-8888-888888888881';
        final canonicalReceipts = {
          'official_account_change_receipt:$canonicalOpId': jsonEncode({
            'v': 1,
            'operation_id': canonicalOpId,
            'owner': canonicalLease,
            'generation': '0',
            'effects': [
              {
                'effect': 'deactivated',
                'before': canonicalCtx,
                'after': canonicalCtx,
                'before_dataset': toDataset,
                'after_dataset': toDataset,
              },
            ],
          }),
        };
        final parsedForX = PendingAccountChangeSource.parse(
          fence: canonicalFence,
          receipts: canonicalReceipts,
          context: canonicalCtx,
          owner: _Issue184Harness.ownerX,
          project: _Issue184Harness.projectNamespace,
          member: _Issue184Harness.kakaoId,
          target: h.targetDigestB,
          localDataset: toDataset,
          generation: '0',
        );
        expect(parsedForX.changeId, fence['change_id']);
        expect(
          () => PendingAccountChangeSource.parse(
            fence: canonicalFence,
            receipts: canonicalReceipts,
            context: canonicalCtx,
            owner: _Issue184Harness.ownerY,
            project: _Issue184Harness.projectNamespace,
            member: _Issue184Harness.kakaoId,
            target: h.targetDigestB,
            localDataset: toDataset,
            generation: '0',
          ),
          throwsA(isA<FormatException>()),
        );
        await h.expectCompleted(expectedDataset: toDataset);
      },
    );

    test(
      'Option B (iii): pre-2.8.0 unfenced X (no auth_owner_id) resumed after Y login records owner null, preserves X context, passes stored value contract, rejects Y parse',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext(owner: _Issue184Harness.ownerX);

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        // Simulate pre-2.8.0 unfenced phase without `auth_owner_id`.
        final mid = Map<String, dynamic>.of((await h.readPhase())!)
          ..remove('auth_owner_id');
        await LocalDbService.setMeta(
          LocalDbService.officialChangePhaseKey,
          jsonEncode(mid),
        );
        final toDataset = mid['to_dataset'] as String;

        // Y logs in and overwrites auth_authority.owner_id and session.
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerY,
          explicitRecovery: true,
        );
        h.sessionHistory = [
          SharedHistoryEvidence(
            accountFingerprint: h.fpY,
            localMemberId: _Issue184Harness.kakaoId,
            grantId: '66666666-6666-4666-8666-666666666666',
            datasetKey:
                'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
          ),
        ];

        h.releaseCalls = 0;
        h.remoteResetCalls = 0;
        expect(await h.runAccountChange(), isTrue);
        expect(h.releaseCalls, 0);
        expect(h.remoteResetCalls, 0);

        final rawFence = (await h.store.meta(sharedScopeChangeRecordKey))!;
        final fence = jsonDecode(rawFence) as Map<String, Object?>;
        expect(fence['remote_disposition'], 'pending');
        final scope = (fence['remote_scopes'] as List).single as Map;
        expect(scope.keys.toSet(), {'owner', 'namespace', 'context', 'history'});
        expect(scope['owner'], isNull);
        expect((scope['context'] as Map)['contributor_fingerprint'], h.fpX);
        expect(scope['history'], isEmpty);

        // Must pass `_officialFence` stored-value contract in
        // `shared_history_stored_values.dart` (returns `outstanding`, not `unknown`).
        final verifyDir = Directory('${h.dir.path}/verify_fence')
          ..createSync(recursive: true);
        final verifyPath = '${verifyDir.path}/community.db';
        final verifyStore = await CommunityStore.open(
          scopeRoot: '${h.dir.path}/verify_fence_scope',
          path: verifyPath,
          factory: databaseFactoryFfi,
        );
        try {
          await verifyStore.setMeta(sharedScopeChangeRecordKey, rawFence);
        } finally {
          await CommunityStore.closeForTest(verifyPath);
        }
        // Validate rawFence in isolation against stored-value contract.
        final savedSession = await const FlutterSecureStorage().read(
          key: CommunityAuthService.sessionKey,
        );
        await const FlutterSecureStorage().delete(
          key: CommunityAuthService.sessionKey,
        );
        try {
          final obligations = await readSharedUploadObligations(
            verifyPath,
            const FlutterSecureStorage(),
          );
          expect(obligations, SharedUploadObligations.outstanding);
        } finally {
          if (savedSession != null) {
            await const FlutterSecureStorage().write(
              key: CommunityAuthService.sessionKey,
              value: savedSession,
            );
          }
        }

        // Even with a canonical deactivated receipt, owner: null in remote_scopes
        // prevents Y (or any account) from claiming X's legacy scope via
        // PendingAccountChangeSource.parse (must stay pending until resolved).
        final canonicalCtx = Map<String, Object?>.of(
          scope['context'] as Map<String, Object?>,
        )..['inactive_reason'] = 'official_account_change';
        final canonicalFence = jsonEncode({
          ...fence,
          'remote_scopes': [
            {
              'owner': scope['owner'], // null (never Y)
              'namespace': scope['namespace'],
              'context': canonicalCtx,
              'history': scope['history'],
            },
          ],
        });
        const canonicalOpId = '77777777-7777-4777-8777-777777777772';
        const canonicalLease = '88888888-8888-4888-8888-888888888882';
        final canonicalReceipts = {
          'official_account_change_receipt:$canonicalOpId': jsonEncode({
            'v': 1,
            'operation_id': canonicalOpId,
            'owner': canonicalLease,
            'generation': '0',
            'effects': [
              {
                'effect': 'deactivated',
                'before': canonicalCtx,
                'after': canonicalCtx,
                'before_dataset': toDataset,
                'after_dataset': toDataset,
              },
            ],
          }),
        };
        expect(
          () => PendingAccountChangeSource.parse(
            fence: canonicalFence,
            receipts: canonicalReceipts,
            context: canonicalCtx,
            owner: _Issue184Harness.ownerY,
            project: _Issue184Harness.projectNamespace,
            member: _Issue184Harness.kakaoId,
            target: h.targetDigestB,
            localDataset: toDataset,
            generation: '0',
          ),
          throwsA(isA<FormatException>()),
        );
        await h.expectCompleted(expectedDataset: toDataset);
      },
    );
  });

  group(
    '5. Unfenced prepared presence branching, completed !sharedMode & <2.7.6 legacy adopt_fence',
    () {
      test(
        'unfenced prepared with shared evidence records local_revoked(pending) and never fake central_released',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.seedActiveContext();
          const toDataset = '77777777-7777-4777-8777-777777777777';
          final attempt = await AccountRecoveryFiles.beginAttempt(
            rootOverride: h.dir,
          );
          await attempt.file.writeAsBytes(utf8.encode('backup'));
          final backupPath = await AccountRecoveryFiles.phasePath(
            attempt.file,
            rootOverride: h.dir,
          );
          await attempt.close();

          await LocalDbService.setMeta(
            LocalDbService.officialChangePendingKey,
            'true',
          );
          await LocalDbService.setMeta(
            LocalDbService.officialChangePhaseKey,
            jsonEncode({
              'v': 1,
              'stage': 'prepared',
              'fingerprint': h.fpX,
              'connected_at': '2026-10-01T00:00:00Z',
              'context_before': await h.store.context(),
              'owner': _Issue184Harness.kakaoId,
              'target': h.targetDigestB,
              'operation_id': 'legacy-op-present',
              'receipt_key': 'official_account_change_receipt:legacy-op-present',
              'receipt_owner': 'legacy-lease',
              'receipt_generation': '0',
              'backup': backupPath,
              'from_dataset': h.initialDataset,
              'to_dataset': toDataset,
            }),
          );

          String? stageAtC;
          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'C') {
              stageAtC = (await h.readPhase())?['stage'] as String?;
            }
          };

          expect(await h.runAccountChange(), isTrue);
          expect(stageAtC, 'local_revoked');
          expect((await h.readPhase())?['remote_disposition'], 'pending');
          expect(
            (await h.readFenceRecord())?['remote_disposition'],
            'pending',
          );
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );

      test(
        'unfenced prepared with provenAbsent records local_revoked(not_applicable)',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          const toDataset = '88888888-8888-4888-8888-888888888888';
          final attempt = await AccountRecoveryFiles.beginAttempt(
            rootOverride: h.dir,
          );
          await attempt.file.writeAsBytes(utf8.encode('backup'));
          final backupPath = await AccountRecoveryFiles.phasePath(
            attempt.file,
            rootOverride: h.dir,
          );
          await attempt.close();

          await LocalDbService.setMeta(
            LocalDbService.officialChangePendingKey,
            'true',
          );
          await LocalDbService.setMeta(
            LocalDbService.officialChangePhaseKey,
            jsonEncode({
              'v': 1,
              'stage': 'prepared',
              'fingerprint': h.localFp,
              'connected_at': h.localFp,
              'context_before': null,
              'owner': _Issue184Harness.kakaoId,
              'target': h.targetDigestB,
              'operation_id': 'legacy-op-absent',
              'receipt_key': 'official_account_change_receipt:legacy-op-absent',
              'receipt_owner': 'legacy-lease',
              'receipt_generation': '0',
              'backup': backupPath,
              'from_dataset': h.initialDataset,
              'to_dataset': toDataset,
            }),
          );

          expect(await h.runAccountChange(), isTrue);
          expect(
            (await h.readPhase())?['remote_disposition'],
            'not_applicable',
          );
          expect(
            (await h.readFenceRecord())?['remote_disposition'],
            'not_applicable',
          );
          expect(await h.store.meta('access_explicit_denial_v1'), isNull);
          await h.expectCompleted(
            expectedDataset: toDataset,
            expectSharingBlocked: false,
          );
        },
      );

      test(
        'completed !sharedMode resume (after session cleared) writes neither fence nor denial',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.applyRealLogin(userId: _Issue184Harness.ownerX);
          await h.seedActiveContext();
          expect(await h.runAccountChange(), isTrue);
          final toDataset = (await h.readPhase())!['to_dataset'] as String;

          await h.applyRealLogout();
          expect(
            await h.runAccountChange(allowCompletedRecovery: true),
            isTrue,
          );
          expect(await h.readFenceRecord(), isNull);
          expect(await h.store.meta('access_explicit_denial_v1'), isNull);
          expect(await h.store.localDatasetId(), toDataset);
        },
      );

      test(
        '<2.7.6 legacy adopt_fence completes and survives crash right after adopt_fence',
        () async {
          final h = _Issue184Harness();
          await h.setUp();
          addTearDown(h.tearDown);

          await h.seedActiveContext();
          const toDataset = '99999999-9999-4999-8999-999999999999';
          final attempt = await AccountRecoveryFiles.beginAttempt(
            rootOverride: h.dir,
          );
          await attempt.file.writeAsBytes(utf8.encode('backup'));
          final backupPath = await AccountRecoveryFiles.phasePath(
            attempt.file,
            rootOverride: h.dir,
          );
          await attempt.close();

          await LocalDbService.setMeta(
            LocalDbService.officialChangePendingKey,
            'true',
          );
          await LocalDbService.setMeta(
            LocalDbService.officialChangePhaseKey,
            jsonEncode({
              'v': 1,
              'stage': 'prepared',
              'fingerprint': h.fpX,
              'connected_at': 'old-session',
              'context_before': await h.store.context(),
              'owner': _Issue184Harness.kakaoId,
              'target': h.targetDigestB,
              'operation_id': 'legacy-adopt-op',
              'receipt_key': 'official_account_change_receipt:legacy-adopt-op',
              'receipt_owner': 'legacy-lease',
              'receipt_generation': '0',
              'backup': backupPath,
              'from_dataset': h.initialDataset,
              'to_dataset': toDataset,
            }),
          );

          // Inject crash immediately after adopt_fence commits.
          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'adopt_fence') {
              throw const AccountChangeFailure('crash_after_adopt_fence');
            }
          };
          await expectLater(
            h.runAccountChange(),
            throwsA(isA<AccountChangeFailure>()),
          );
          AccountChangeGuard.afterFenceForTest = null;

          final adopted = (await h.readPhase())!;
          final adoptedId = adopted['fence_change_id'] as String?;
          expect(adoptedId, isNotNull);
          expect(adoptedId, isNotEmpty);
          expect(await h.readFenceRecord(), isNull);

          // Second resume uses adopted fence_change_id without another adopt_fence.
          var adoptCalls = 0;
          AccountChangeGuard.afterFenceForTest = (step, _) async {
            if (step == 'adopt_fence') adoptCalls++;
          };
          expect(await h.runAccountChange(), isTrue);
          expect(adoptCalls, 0);
          expect((await h.readFenceRecord())?['change_id'], adoptedId);
          await h.expectCompleted(expectedDataset: toDataset);
        },
      );
    },
  );

  group('6. Negative controls & fail-closed rejection (DB untouched)', () {
    test(
      'tampered context.state==active or altered contract column fails with recovery_receipt without touching DB',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        await h.applyRealReauthRequired();

        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'C') throw const AccountChangeFailure('crash_C');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final authBefore = (await h.fence.readAuthority())!.stamp;
        final fenceBefore = await h.store.meta(sharedScopeChangeRecordKey);

        // (a) Tamper context back to active at local_revoked.
        await h.store.db.update(
          'context',
          {'state': 'active', 'inactive_reason': null},
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_receipt',
            ),
          ),
        );
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        expect(await h.store.meta(sharedScopeChangeRecordKey), fenceBefore);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));

        // (b) Tamper one of the 10 contract columns while state=='inactive'.
        await h.store.db.update(
          'context',
          {
            'state': 'inactive',
            'inactive_reason': 'auth_identity_transition',
            'connection_id': 'tampered-connection-id',
          },
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_receipt',
            ),
          ),
        );
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        expect(await h.store.meta(sharedScopeChangeRecordKey), fenceBefore);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );

    test(
      'owner mismatch, target mismatch, and missing private backup fail with recovery_scope without touching community.db',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );

        final origPhase = (await h.readPhase())!;
        final authBefore = (await h.fence.readAuthority())!.stamp;

        // Owner mismatch
        await LocalDbService.setMeta(
          LocalDbService.officialChangePhaseKey,
          jsonEncode({...origPhase, 'owner': '999999'}),
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);

        // Target mismatch
        await LocalDbService.setMeta(
          LocalDbService.officialChangePhaseKey,
          jsonEncode(origPhase),
        );
        await expectLater(
          h.runAccountChange(target: 'account-c'),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);

        // Missing private backup
        await File(origPhase['backup'] as String).delete();
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_scope',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
      },
    );

    test(
      'unrelated transitioning kind, pending_op_id, or target_descriptor blocks with local_scope_transition_pending',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        final origRow = Map<String, Object?>.of(
          (await h.store.db.query('auth_authority', where: 'id=1')).single,
        );

        // (a) Different transition_kind ('login')
        await h.store.db.update(
          'auth_authority',
          {'transition_kind': 'login'},
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );

        // (b) Different pending_op_id
        await h.store.db.update(
          'auth_authority',
          {'transition_kind': 'officialScope', 'pending_op_id': 'other-op-id'},
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );

        // (c) Non-canonical / tampered target_descriptor (Neon condition 3)
        await h.store.db.update(
          'auth_authority',
          {
            ...origRow,
            'target_descriptor': jsonEncode({
              'v': 1,
              'kind': 'officialScope',
              'phase': 'stable',
              'owner': _Issue184Harness.ownerY,
              'login': origRow['login_instance'],
              'scope': h.targetDigestB,
            }),
          },
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
      },
    );

    test(
      'Neon condition 1 & 4: revoke_pending, auth_transition_preparation mismatch, ownerId/loginInstance mismatch block unfenced recovery without touching DB',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'P') throw const AccountChangeFailure('crash_P');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );
        final authBefore = (await h.fence.readAuthority())!.stamp;

        // (1) revoke_pending != null
        await h.store.setMeta('revoke_pending', '{"at":"2026-10-21"}');
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        await h.store.db.delete(
          'meta',
          where: 'key=?',
          whereArgs: ['revoke_pending'],
        );

        // (2) auth_transition_preparation mismatch
        await h.store.db.update(
          'auth_transition_preparation',
          {'operation_id': 'stale-prep-op'},
          where: 'id=1',
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        // Restore preparation match
        final authRow = (await h.fence.readAuthority())!.row;
        await h.store.db.update(
          'auth_transition_preparation',
          {'operation_id': authRow['last_completed_op_id']},
          where: 'id=1',
        );

        // (3) session.ownerId != auth.ownerId
        h.overrideSessionOwnerId = _Issue184Harness.ownerY;
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'shared_scope_inconsistent',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        h.overrideSessionOwnerId = null;

        // (4) session.kind == usable && auth.phase == stable && loginInstance mismatch
        h.overrideSessionLoginInstance = 'different-login-instance';
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'shared_scope_inconsistent',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        h.overrideSessionLoginInstance = null;
      },
    );

    test(
      'local_revoked missing sharedScopeChangeRecordKey fails with local_scope_transition_pending',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        await h.applyRealReauthRequired();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'C') throw const AccountChangeFailure('crash_C');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;

        // Delete the fence record while phase is local_revoked.
        await h.store.db.delete(
          'meta',
          where: 'key=?',
          whereArgs: [sharedScopeChangeRecordKey],
        );
        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AuthFenceWait>().having(
              (e) => e.code,
              'code',
              'local_scope_transition_pending',
            ),
          ),
        );
        expect(await h.readFenceRecord(), isNull);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );

    test(
      'in-run session swap during legacy/unfenced resume fails with identity_changed (refresh protection)',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        const toDataset = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
        final attempt = await AccountRecoveryFiles.beginAttempt(
          rootOverride: h.dir,
        );
        await attempt.file.writeAsBytes(utf8.encode('backup'));
        final backupPath = await AccountRecoveryFiles.phasePath(
          attempt.file,
          rootOverride: h.dir,
        );
        await attempt.close();

        await LocalDbService.setMeta(
          LocalDbService.officialChangePendingKey,
          'true',
        );
        await LocalDbService.setMeta(
          LocalDbService.officialChangePhaseKey,
          jsonEncode({
            'v': 1,
            'stage': 'prepared',
            'fingerprint': h.fpX,
            'connected_at': 'old-session',
            'context_before': await h.store.context(),
            'owner': _Issue184Harness.kakaoId,
            'target': h.targetDigestB,
            'operation_id': 'legacy-swap-op',
            'receipt_key': 'official_account_change_receipt:legacy-swap-op',
            'receipt_owner': 'legacy-lease',
            'receipt_generation': '0',
            'backup': backupPath,
            'from_dataset': h.initialDataset,
            'to_dataset': toDataset,
          }),
        );

        var inspections = 0;
        h.onSessionInspect = () async {
          inspections++;
          // Swap session loginInstance mid-run (after initial gateAssessment).
          if (inspections >= 3) {
            h.overrideSessionLoginInstance = 'swapped-mid-run';
          }
        };

        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              anyOf('identity_changed', 'scope_changed'),
            ),
          ),
        );
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );

    test(
      'personal_reset with newly inserted report fails with recovery_data_changed without touching community.db',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        AccountChangeGuard.afterFenceForTest = (step, _) async {
          if (step == 'W') throw const AccountChangeFailure('crash_W');
        };
        await expectLater(
          h.runAccountChange(),
          throwsA(isA<AccountChangeFailure>()),
        );
        AccountChangeGuard.afterFenceForTest = null;
        await h.applyRealLogin(
          userId: _Issue184Harness.ownerX,
          explicitRecovery: true,
        );

        // Insert a brand-new report row during personal_reset.
        await (await LocalDbService.db).insert('reports', {
          'ID': 'new-report',
          'category': 'traffic',
          '신고번호': 'SPP-NEW',
          '신고내용': '새 신고',
        });
        final authBefore = (await h.fence.readAuthority())!.stamp;

        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'recovery_data_changed',
            ),
          ),
        );
        // Step 1 ran BEFORE Step 2 fence -> community.db untouched!
        expect(await h.readFenceRecord(), isNull);
        expect((await h.fence.readAuthority())!.stamp, authBefore);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );

    test(
      'single-run connected_at change between needsPreparation and P still fails with preparation_changed',
      () async {
        final h = _Issue184Harness();
        await h.setUp();
        addTearDown(h.tearDown);

        await h.applyRealLogin(userId: _Issue184Harness.ownerX);
        await h.seedActiveContext();
        await h.applyRealReauthRequired();
        // Provide a live identity whose connectedAt mutates between preparation and P.
        var connected = 'session-1';
        LocalDbService.accountChangeIdentity = () async => (
          kakaoId: _Issue184Harness.kakaoId,
          fingerprint: h.fpX,
          connectedAt: connected,
        );
        LocalDbService.onAccountChangePrepared = (_) async {
          connected = 'session-2';
        };

        await expectLater(
          h.runAccountChange(),
          throwsA(
            isA<AccountChangeFailure>().having(
              (e) => e.reason,
              'reason',
              'preparation_changed',
            ),
          ),
        );
        expect(await h.readPhase(), isNull);
        expect(await (await LocalDbService.db).query('reports'), hasLength(1));
      },
    );
  });
}
