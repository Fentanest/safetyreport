// 상태 전환 §6: 막혔던 사용자의 안내 1회·확인·영속 의도·재시도, 철회 전환,
// 원격 해제 오프라인 분리. 실제 저장소를 쓴다(일반 async 시험).
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_recovery.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';

import 'fake_account.dart';
import '../support/auth_protocol_adapter.dart';
import '../support/default_community_store.dart';
class _FakeGate extends CommunityGate {
  _FakeGate({required super.accountClient, super.store})
    : super(
        config: testAuthConfig(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'user1',
      );

  bool enter = false;
  bool personal = true;
  CommunityAccountStatus? cannedStatus;

  /// 막혔을 때의 게이트 상태(기본: 서버 동의 없음).
  String blockedState = 'consent_required';

  /// 비일시적 쓰기 연결 실패 code(없으면 null).
  String? writerBlock;

  @override
  bool get canEnter => enter;

  /// 게이트가 아직 확인 중인 상태(이슈 157).
  @override
  bool localCheckPending = false;
  @override
  bool isChecking = false;

  @override
  GateState get state =>
      GateState(state: enter ? 'ok' : blockedState, canEnter: enter);

  @override
  String? get writerConnectionBlockCode => writerBlock;

  @override
  bool get personalAllowed => personal;

  @override
  CommunityAccountStatus? get lastStatus => cannedStatus;

  bool readFails = false;

  @override
  Future<bool> refreshAfterChange() async {
    if (readFails) return false;
    cannedStatus ??= CommunityAccountStatus.parse(statusJson());
    return true;
  }

  @override
  Future<GateState> requireFresh({
    Duration maxAge = communityGateFreshMaxAge,
  }) async =>
      GateState(state: enter ? 'ok' : 'verification_required', canEnter: enter);

  CaptureOriginRecordResult captureResult =
      CaptureOriginRecordResult.alreadyValid;

  @override
  Future<CaptureOriginRecordResult> recordConfirmedCaptureOrigin(
    CommunityStore store,
    ShareUploadScope scope, {
    CaptureConsentAttempt? consent,
    bool Function()? flowCurrent,
  }) async => captureResult;

  @override
  Future<void> recordConsentAccepted() async {}

  @override
  void startPolling() {}
}

ShareUploadProgress _progress(ShareUploadScope scope) => ShareUploadProgress(
  scope: scope,
  phase: ShareUploadPhase.collecting,
  checkedReports: 10,
  completedReports: 4,
  pendingReports: 6,
  collectionComplete: false,
  updatedAt: DateTime.utc(2026, 11, 14),
);

Future<void> _resetPersonalDb() async {
  await LocalDbService.closeDb();
  final path = await LocalDbService.getDbPath();
  await deleteDatabase(path);
  for (final ext in ['-wal', '-shm', '-journal']) {
    final f = File('$path$ext');
    if (f.existsSync()) await f.delete();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late _FakeGate gate;
  late List<(ShareUploadScope, ShareUploadStartReason)> starts;
  late Map<String, ShareUploadProgress> jobs;
  late Directory personalDir;

  Future<ShareUploadProgress?> starter(
    ShareUploadScope scope, {
    required ShareUploadStartReason reason,
  }) async {
    starts.add((scope, reason));
    return jobs.putIfAbsent(scope.consentGrantId, () => _progress(scope));
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    SharingScope.install(SharingStatusService());
    personalDir = await Directory.systemTemp.createTemp('recovery-personal-');
    await databaseFactory.setDatabasesPath(personalDir.path);
    await prepareDefaultCommunityStore();
    await _resetPersonalDb();
    dir = await Directory.systemTemp.createTemp('recovery-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    final server = FakeAccountServer(status: () => statusJson());
    gate = _FakeGate(accountClient: server.accountClient(), store: store);
    addTearDown(gate.dispose);
    starts = [];
    jobs = {};
    SharingStarter.install(starter: starter);
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
    await _resetPersonalDb();
    try {
      await personalDir.delete(recursive: true);
    } catch (_) {}
    SharingStarter.resetForTest();
  });

  Future<bool> show() => SharingRecovery.shouldShow(
    gate: gate,
    store: store,
    sessionFingerprint: () async => 'fp-32hex',
    sessionOwnerId: () async => 'user-uuid-1',
    dbOwner: () async => '12345',
    officialUsername: 'user1',
  );

  Future<SharingRecoveryOutcome> doConfirm({
    String member = 'fp-32hex',
    String owner = '12345',
  }) => SharingRecovery.confirm(
    gate: gate,
    store: store,
    officialUsername: 'user1',
    starter: starter,
    sessionFingerprint: () async => member,
    sessionOwnerId: () async => 'user-uuid-1',
  );

  Future<void> seedConsentHistory() async {
    await ConsentHistory(store).event(
      'fp-32hex',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
      },
      grant: 'grant-1',
    );
  }

  group('notice', () {
    test('personal denied hides it', () async {
      gate.personal = false;
      await seedConsentHistory();
      expect(await show(), isFalse);
    });

    test('no past consent hides it', () async {
      expect(await show(), isFalse);
    });

    test('past consent without sharing shows it', () async {
      await seedConsentHistory();
      expect(await show(), isTrue);
    });

    // 업데이트 직후 게이트가 아직 확인 중이면 과거 동의 이력만으로 띄우지 않는다(이슈 157).
    test('a gate still checking hides it despite past consent', () async {
      gate.localCheckPending = true;
      await seedConsentHistory();
      expect(await show(), isFalse);
    });

    test('a gate isChecking hides it despite past consent', () async {
      gate.isChecking = true;
      await seedConsentHistory();
      expect(await show(), isFalse);
    });

    test('confirmed once hides it', () async {
      await seedConsentHistory();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(SharingRecovery.confirmedKey, true);
      expect(await show(), isFalse);
    });

    test('started grant hides it', () async {
      await seedConsentHistory();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(SharingRecovery.grantKey, 'grant-1');
      expect(await show(), isFalse);
    });

    test('sharing complete hides it', () async {
      await seedConsentHistory();
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      SharingStarter.install(
        progressReader: (scope) async => ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.complete,
          checkedReports: 10,
          completedReports: 10,
          pendingReports: 0,
          collectionComplete: true,
          updatedAt: DateTime.utc(2026, 11, 14),
        ),
      );
      expect(await show(), isFalse);
    });

    test('sharing incomplete keeps it', () async {
      await seedConsentHistory();
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      SharingStarter.install(progressReader: (scope) async => _progress(scope));
      expect(await show(), isTrue);
    });
  });

  group('confirm', () {
    test('confirm starts the recovery job and records the grant', () async {
      gate.enter = true;
      final outcome = await doConfirm();
      expect(outcome, SharingRecoveryOutcome.started);
      expect(starts, hasLength(1));
      expect(
        starts.single.$2,
        ShareUploadStartReason.existingConsentRecoveryConfirmed,
      );
      expect(starts.single.$1.consentGrantId, 'grant-1');
      expect(starts.single.$1.ownerId, isNotEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(SharingRecovery.confirmedKey), isTrue);
      expect(prefs.getString(SharingRecovery.grantKey), 'grant-1');
      expect(await show(), isFalse);
    });

    test(
      'refused origin cannot start a sharing job or save the once grant',
      () async {
        gate.enter = true;
        gate.captureResult = CaptureOriginRecordResult.refused;
        expect(await doConfirm(), SharingRecoveryOutcome.failed);
        expect(starts, isEmpty);
        expect(
          (await SharedPreferences.getInstance()).getString(
            SharingRecovery.grantKey,
          ),
          isNull,
        );
      },
    );

    test('confirm without server consent needs consent', () async {
      // 가짜 gate는 서버 동의 없음(consent_required)으로 막혀 있다.
      final outcome = await doConfirm();
      expect(outcome, SharingRecoveryOutcome.needsConsent);
      expect(starts, isEmpty);
    });

    // 막힌 이유를 하나로 합치지 않는다: 동의 외의 막힘은 그 이유를, 서버를 못 읽으면 다시
    // 확인을, 쓰기 연결이 막혔으면 동의가 유효해도 시작하지 않고 그 이유를 돌려준다.
    test('a gate blocked for another reason returns that reason', () async {
      gate.blockedState = 'official_account_taken';
      expect(
        await doConfirm(),
        const SharingRecoveryBlocked('official_account_taken'),
      );
      expect(starts, isEmpty);
    });

    test('an unread server check asks to check again', () async {
      gate.readFails = true;
      expect(await doConfirm(), SharingRecoveryOutcome.checkFailed);
      expect(starts, isEmpty);
    });

    test('a blocked upload connection is not reported as started even with '
        'valid consent', () async {
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      gate.writerBlock = 'official_account_required';
      final lines = <String>[];
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = null);
      expect(await doConfirm(), SharingRecoveryOutcome.needsOfficialLogin);
      expect(starts, isEmpty, reason: '연결이 없으면 공유를 시작했다고 끝내지 않는다');
      expect(
        lines.where((l) => l.contains('"code":"sharing_recovery_blocked"')),
        hasLength(1),
      );
      gate.writerBlock = 'writer_conflict';
      expect(
        await doConfirm(),
        const SharingRecoveryBlocked('writer_conflict'),
      );
      expect(starts, isEmpty);
    });

    test('an unscoped legacy confirmation cannot recreate a job', () async {
      gate.enter = true;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(SharingRecovery.confirmedKey, true);
      await SharingRecovery.retryIfConfirmed(
        gate: gate,
        store: store,
        officialUsername: 'user1',
      );
      expect(starts, isEmpty);
      expect(prefs.getString(SharingRecovery.grantKey), isNull);
      expect(jobs, isEmpty);
    });

    test('retry does nothing without confirmation', () async {
      await SharingRecovery.retryIfConfirmed(
        gate: gate,
        store: store,
        officialUsername: 'user1',
      );
      expect(starts, isEmpty);
    });

    test('re-consent after revocation starts a new-grant job', () async {
      // 옛 grant로 시작한 기록이 있어도 새 동의(새 grant)는 새 작업을 만든다.
      // 옛 grant의 ACK·미전송을 새 허가로 재사용하지 않는다.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(SharingRecovery.grantKey, 'grant-old');
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(
        statusJson(),
      );
      await seedConsentHistory();
      final outcome = await doConfirm(member: '12345', owner: '12345');
      expect(outcome, SharingRecoveryOutcome.started);
      expect(starts, hasLength(1));
      expect(starts.single.$1.consentGrantId, 'grant-1');
      expect(starts.single.$1.consentGrantId, isNot('grant-old'));
      expect(prefs.getString(SharingRecovery.grantKey), 'grant-1');
    });
  });

  group('silent migration (D200)', () {
    Future<ShareUploadProgress> completeFor(ShareUploadScope scope) async =>
        ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.complete,
          checkedReports: 10,
          completedReports: 10,
          pendingReports: 0,
          collectionComplete: true,
          updatedAt: DateTime.utc(2026, 11, 14),
        );

    Future<void> migrate({ShareProgressReader? reader}) {
      return SharingRecovery.migrateSilentlyIfNeeded(
          gate: gate,
          store: store,
          officialUsername: 'user1',
          sessionFingerprint: () async => 'fp-32hex',
          sessionOwnerId: () async => 'user-uuid-1',
          progressReader: reader,
        );
    }

    test('completed collection migrates silently once', () async {
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      await seedConsentHistory();
      await migrate(reader: completeFor);
      expect(starts, hasLength(1));
      expect(
        starts.single.$2,
        ShareUploadStartReason.existingConsentRecoveryConfirmed,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SharingRecovery.grantKey), isNotNull);
      await migrate(reader: completeFor);
      expect(starts, hasLength(1), reason: 'once 표식 뒤에는 다시 만들지 않는다');
    });

    test('incomplete collection is left to the notice', () async {
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      await seedConsentHistory();
      await migrate(reader: (scope) async => _progress(scope));
      expect(starts, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SharingRecovery.grantKey), isNull);
    });

    test('no evidence means no migration', () async {
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      await migrate(reader: completeFor);
      expect(starts, isEmpty);
    });
  });

  group('revocation transition', () {
    test('consent loss stops sharing jobs, personal continues', () async {
      installAuthProtocolAdapter();
      addTearDown(clearAuthProtocolAdapter);
      final auth = StubAuthService()
        ..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer(status: () => statusJson());
      final realGate = CommunityGate(
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'user1',
        mayQuerySharingOverride: () async => true,
      );
      addTearDown(realGate.dispose);
      // 개인 사용 조건을 갖춘다: 공식 세션 + 주인.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
      await prefs.setString('official_session_epoch', 'e1');
      const storage = FlutterSecureStorage();
      await storage.write(
        key: 'official_session_v1',
        value: const OfficialSession(
          token: 't',
          username: 'user1',
          epoch: 'e1',
          cookies: {'JSESSIONID': 'j'},
        ).encode(),
      );
      await LocalDbService.adoptOwnerIfEmpty('910001');
      var cancels = 0;
      CommunityUploadHooks.cancelBackgroundJobs = () async {
        cancels++;
      };
      addTearDown(() {
        CommunityUploadHooks.cancelBackgroundJobs = null;
      });

      var state = await realGate.refreshNow();
      expect(state.canEnter, isTrue);
      server.statusFn = () => statusJson(consentState: 'revoked');
      state = await realGate.refreshNow();
      expect(state.canEnter, isFalse);
      expect(cancels, 1);
      // 개인 사용은 계속된다. 철회 때 206 세션이 끊기면 조용한 재확인이
      // 끝난 뒤 개인 접근이 돌아온다.
      for (var i = 0; i < 100 && !realGate.personalAllowed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(realGate.personalAllowed, isTrue);
      expect(realGate.canBrowse, isTrue);
      expect(await realGate.requireLocalAccess(), isTrue);
    });
  });

  group('remote reset offline separation', () {
    test('official account change proceeds when 206 is unreachable', () async {
      installAuthProtocolAdapter();
      addTearDown(clearAuthProtocolAdapter);
      final provider = ReportProvider();
      addTearDown(provider.dispose);
      await provider.init();
      // 로컬 주인 확인은 OWNER 갈래의 공급자를 대신한다.
      final oldKakao = LocalDbService.currentKakaoId;
      final oldIdentity = LocalDbService.accountChangeIdentity;
      LocalDbService.currentKakaoId = () async => '910001';
      LocalDbService.accountChangeIdentity = () async => (
        kakaoId: '910001',
        fingerprint: 'fp',
        connectedAt: 't',
      );
      addTearDown(() {
        LocalDbService.currentKakaoId = oldKakao;
        LocalDbService.accountChangeIdentity = oldIdentity;
      });
      provider.officialAccountNeedsReset = (_) async {
        throw const CommunityAccountError(
          code: 'cloud_unavailable',
          message: 'server down',
          transient: true,
        );
      };
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(AppPrefsKeys.appMode, 'standalone');
      await prefs.setString(AppPrefsKeys.standaloneUsername, 'user1');
      // 같은 계정: 로컬 reset 없이 통과해야 한다(원격 의무는 분리).
      await provider.prepareStandaloneAccount('user1');
    });
  });
}
