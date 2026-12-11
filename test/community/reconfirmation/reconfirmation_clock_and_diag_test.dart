// 이슈 175 및 d370 시험 시계 주입·진단 마스킹·미커밋 대기 회귀 시험.
//
// 1) The 60-second reconfirmation freshness decision must follow the injected
//    test clock, while production keeps the status reader's monotonic
//    Stopwatch. The test proves the boundary at 59s vs 61s and that
//    `validate()` refuses at 61s without touching native/files.
// 2) A real `AuthFenceWait` code must stay visible in diagnostics instead of
//    collapsing to `code: other`, with a sanitized `error_type`.
// 3) `_bindAdoptedLegacySession` must not turn a pre-`T_begin` fence wait into
//    a connected session when no authority row exists.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/attestation/session_contract.dart'
    show IssuedTakeoverProof;
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart'
    show controlV2Canonical;
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/d370_alias_evidence.dart'
    show d370AliasIntakeFormat, d370Digest, decodeD370OwnerEnvelope;
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart'
    show LegacyOwnerLogin;
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/reconfirmation/cloud_writer_recovery.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';

import '../auth/auth_fence_fixture.dart' show ProtectionPort;
import '../fake_account.dart' show takeoverFixtureTarget;
import '../../support/control_v2_test_native.dart';
import '../../support/d422_host_fixture.dart';

const _binding = (
  owner: '550e8400-e29b-41d4-a716-446655440000',
  dataset: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  connection: '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8',
  grant: 'e6e2fbb3-04ae-49b3-8ab0-1be4b4738152',
  epoch: 316,
  sourceApp: 'safetyreport-mobile',
  sourceMode: 'standalone',
  policy: '2026-10-21.1',
  policyHash:
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
);

Map<String, Object?> _statusJson() => {
  'protocol': 1,
  'gate': <String, Object?>{
    'kakao': true,
    'consent': true,
    'can_enter': true,
  },
  'account': {
    'fingerprint': normalContributor(_binding.owner),
    'display_name': 'fixture',
    'hidden_reason': [],
    'recovery_required': false,
    'recovery_epoch': null,
    'consent_epoch': 1,
    'eligibility_revision': '0',
  },
  'contributor': {'status': 'active'},
  'policy': {
    'required_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'consent': {
    'state': 'active',
    'grant_id': _binding.grant,
    'policy_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'official_account': {'dataset_key': _binding.dataset},
  'connection': <String, Object?>{
    'status': 'active',
    'bound_to_current_session': true,
    'writer_epoch': _binding.epoch,
    'dataset_key': _binding.dataset,
    'source_app': _binding.sourceApp,
    'source_mode': _binding.sourceMode,
  },
  'server_time': '2026-11-27T00:52:17.450Z',
  'ingest': <String, Object?>{
    'contracts': [2, 3],
    'paused': false,
  },
  'account_upload': {
    'state': 'allowed',
    'reason': null,
    'inquiry_id': null,
    'revision': '0',
    'blocked_at': null,
  },
  'upload_allowed': {
    'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
    'can_upload_batch': {'allowed': false, 'code': 'upload_session_required'},
  },
};

ReconfirmationStatusReader _reader(DateTime Function()? now) =>
    ReconfirmationStatusReader(
      origin: 'https://fixture.example',
      publicKey: 'fixture-key',
      client: MockClient(
        (_) async => http.Response(jsonEncode(_statusJson()), 200),
      ),
      timeout: const Duration(seconds: 1),
      now: now,
    );

String _hash(String seed) => reconfirmationDigest('test_$seed', seed);

Map<String, Object?> _recordFields() {
  const confirmedAt = '2026-11-26T00:00:00.000Z';
  final fields = <String, Object?>{
    'v': 1,
    'purpose': reconfirmationKey,
    'confirmation_id': '11111111-1111-4111-8111-111111111111',
    'action': 'keep_current_connection',
    'confirmed_at': confirmedAt,
    'original': <String, Object?>{
      'change_id': '22222222-2222-4222-8222-222222222222',
      'operation_id': '33333333-3333-4333-8333-333333333333',
      'fence': _hash('fence'),
      'receipt_key': _hash('receipt_key'),
      'receipt': _hash('receipt'),
      'scope': _hash('scope'),
    },
    'subject': <String, Object?>{
      'installation': '550e8400-e29b-41d4-a716-446655440001',
      'native_pin': _hash('pin'),
      'files': _hash('files'),
      'personal': _hash('personal'),
      'login': _hash('login'),
      'target': _hash('target'),
      'dataset': _hash('dataset'),
      'local_dataset': '550e8400-e29b-41d4-a716-446655440002',
      'db_incarnation': '550e8400-e29b-41d4-a716-446655440003',
      'work_generation': '0',
      'source_generation': '0',
      'journal': _hash('journal'),
    },
    'baseline': <String, Object?>{
      'external': _hash('external'),
      'sql': _hash('sql'),
      'denial_reason': 'kakao_required',
    },
    'server': <String, Object?>{
      'origin': _hash('origin'),
      'connection': _hash('connection'),
      'permissions': _hash('permissions'),
      'session': _hash('login'),
      'server_time': '2026-11-26T00:01:00.000Z',
      'received_at': '2026-11-26T00:01:00.000Z',
    },
  };
  fields['seal'] = <String, Object?>{
    'v': 1,
    'digest': reconfirmationDigest('seal', fields),
    'mac': _hash('mac'),
  };
  return fields;
}

ReconfirmationRecord _record() =>
    ReconfirmationRecord.parse(jsonEncode(_recordFields()));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late List<String> lines;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('reconfirmation-clock-');
    lines = [];
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = lines.add;
    RecentFailureBuffer.resetForTest();
    CommunityAccountClient.versionForTest = '2.7.8';
  });

  tearDown(() async {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
    RecentFailureBuffer.resetForTest();
    CommunityAccountClient.versionForTest = null;
    await temp.delete(recursive: true);
  });

  Map<String, Object?> record(String line) =>
      (jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1)) as Map)
          .cast<String, Object?>();

  test('injected clock moves the 60s evidence boundary at 59s and 61s', () async {
    final t0 = DateTime.utc(2026, 12, 11, 12);
    var clock = t0;
    final status = await _reader(() => clock).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    final proof = (
      status: status,
      expiresAt: t0.add(const Duration(minutes: 5)),
      sessionCurrent: () async => true,
    );

    expect(status.age, Duration.zero);
    clock = t0.add(const Duration(seconds: 59));
    expect(
      reconfirmationExecutionIsFresh(proof: proof, now: () => clock),
      isTrue,
      reason: '59s is still inside the 60s freshness window',
    );
    expect(status.age, const Duration(seconds: 59));

    clock = t0.add(const Duration(seconds: 61));
    expect(status.age, const Duration(seconds: 61));
    expect(
      reconfirmationExecutionIsFresh(proof: proof, now: () => clock),
      isFalse,
      reason: '61s must expire the evidence',
    );
    expect(
      reconfirmationEvidenceIsFresh(
        age: status.age,
        expiresAt: proof.expiresAt,
        now: clock,
      ),
      isFalse,
    );
  });

  test('production reader keeps monotonic age without an injected clock', () async {
    final status = await _reader(null).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    // The server timestamp is 2026-11-27: a wall-clock age would be days, the
    // monotonic Stopwatch age is the few milliseconds this read took.
    expect(status.age.isNegative, isFalse);
    expect(status.age, lessThan(const Duration(seconds: 5)));
    expect(
      status.receivedAt.difference(DateTime.now().toUtc()).abs(),
      lessThan(const Duration(seconds: 5)),
    );
  });

  test('production gate forwards no wall clock to the status reader', () async {
    final config = CommunityAuthConfig.validate(
      url: 'https://proj.supabase.test',
      key: 'sb_publishable_test',
    );
    CommunityAuthService service() => CommunityAuthService(
      config: config,
      client: MockClient((_) async => http.Response('{}', 200)),
    );

    final production = CommunityGate(
      config: config,
      auth: service(),
      configStatus: () => 'ok',
      appMode: () => 'demo',
    );
    addTearDown(production.dispose);
    expect(
      production.reconfirmationClockForTest,
      isNull,
      reason: 'storage-free production gate must not inject a wall clock',
    );

    DateTime injected() => DateTime.utc(2026, 12, 11, 12);
    final testing = CommunityGate(
      config: config,
      auth: service(),
      configStatus: () => 'ok',
      appMode: () => 'demo',
      statusClock: injected,
    );
    addTearDown(testing.dispose);
    expect(testing.reconfirmationClockForTest, same(injected));

    // The production `null` reaches the reader unchanged: the age stays on the
    // monotonic Stopwatch instead of a wall-clock gap from the server
    // timestamp, which would be days and expire the evidence immediately.
    final status = await _reader(production.reconfirmationClockForTest).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    expect(status.age.isNegative, isFalse);
    expect(status.age, lessThan(const Duration(seconds: 5)));
  });

  test('61s refuses validate() with reconfirmation_changed', () async {
    final t0 = DateTime.utc(2026, 12, 11, 12);
    var clock = t0;
    final shared = File('${temp.path}/community.db')..writeAsStringSync('');
    final personal = File('${temp.path}/personal.db')..writeAsStringSync('');
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.standaloneUsername: 'tester',
    });
    final execution = await ReconfirmationExecution.open(
      shared: shared.path,
      record: _record(),
      reader: OwnerLegacyIntakeReader(personalDbPath: personal.path),
      now: () => clock,
    );
    final status = await _reader(() => clock).read(
      bearer: 'fixture-bearer',
      binding: _binding,
      current: () async => true,
    );
    execution.proofForTest = (
      status: status,
      expiresAt: t0.add(const Duration(minutes: 5)),
      sessionCurrent: () async => true,
    );

    clock = t0.add(const Duration(seconds: 59));
    expect(execution.fresh, isTrue);

    clock = t0.add(const Duration(seconds: 61));
    expect(execution.fresh, isFalse);
    await expectLater(
      execution.validate(),
      throwsA(
        isA<AuthFenceWait>().having(
          (error) => error.code,
          'code',
          'reconfirmation_changed',
        ),
      ),
    );
  });

  test('a closed fence code is not masked as other in diagnostics', () {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const AuthFenceWait('reconfirmation_changed'),
    );
    final row = record(lines.single);
    expect(row['code'], 'reconfirmation_changed');
    expect(row['error_type'], 'AuthFenceWait');
    expect(row.containsKey('code_ref'), isFalse);

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'session_latch_busy',
      error: const AuthFenceWait('session_latch_busy'),
    );
    expect(record(lines.last)['code'], 'session_latch_busy');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: '/data/user/0/secret-account',
      error: StateError('/data/user/0/secret-account'),
    );
    final unknown = record(lines.last);
    expect(unknown['code'], 'other');
    expect(unknown['error_type'], 'StateError');
    expect(
      unknown['code_ref'],
      matches(r'^h:[0-9a-f]{16}$'),
    );
    expect(lines.last, isNot(contains('secret-account')));
  });

  test('storage/timeout/io failures keep their own error class', () {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const DatabaseStorageBusy(),
    );
    expect(record(lines.last)['error'], 'sqlite_busy');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: TimeoutException('synthetic'),
    );
    expect(record(lines.last)['error'], 'timeout');

    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.authTransition,
      RuntimeDiagStage.error,
      code: 'reconfirmation_changed',
      error: const FileSystemException('synthetic'),
    );
    expect(record(lines.last)['error'], 'io');
  });

  test('a pre-begin fence wait without an authority row is rethrown', () {
    const wait = AuthFenceWait('reconfirmation_changed');
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        wait,
        hasAuthority: false,
      ),
      throwsA(isA<AuthFenceWait>()),
    );
    // A committed row or no wait at all keeps the old "observe and return"
    // behaviour.
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        wait,
        hasAuthority: true,
      ),
      returnsNormally,
    );
    expect(
      () => CommunityAuthService.rethrowUncommittedLegacyWait(
        null,
        hasAuthority: false,
      ),
      returnsNormally,
    );
  });

  test(
    'CommunityAuthService surfaces pre-T_begin legacy AuthFenceWait as preparing wait with diagnostics',
    () async {
      const dbUuid = '11111111-1111-4111-8111-111111111111';
      const opUuid = '22222222-2222-4222-8222-222222222222';
      const installUuid = '33333333-3333-4333-8333-333333333333';
      const ledgerEpoch = '44444444-4444-4444-8444-444444444444';
      const localDatasetId = '55555555-5555-4555-8555-555555555555';
      const username = 'tester';
      const kakaoMember = '910001';
      final datasetKey = datasetKeyForOfficialId(username);
      final fingerprint = normalContributor(_binding.owner);
      final config = CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      );
      final dbDir = Directory(p.join(temp.path, 'databases'))..createSync();
      final scopeRoot = p.join(temp.path, 'creation-scope');
      Directory(scopeRoot).createSync();
      final docsDir = Directory(p.join(temp.path, 'docs'))..createSync();

      final previousPathProvider = PathProviderPlatform.instance;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const attestation = MethodChannel(
        'com.fentanest.mysafetyreport/attestation',
      );
      var latchBusy = true;
      CommunityStore? store;
      CommunityAuthService? auth;
      addTearDown(() async {
        auth?.state.dispose();
        await LocalDbService.closeDb();
        if (store != null) {
          await CommunityStore.closeForTest(store.path);
        }
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(attestation, null);
        messenger.setMockMethodCallHandler(
          AuthSessionWriterLatch.channel,
          null,
        );
        PathProviderPlatform.instance = previousPathProvider;
      });

      PathProviderPlatform.instance = _TestPathProvider(docsDir.path);
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(dbDir.path);

      // Personal DB with matching Kakao member and no account-change trace.
      final personalPath = p.join(dbDir.path, 'standalone_reports.db');
      final personalDb = await databaseFactory.openDatabase(
        personalPath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE sync_meta(key TEXT PRIMARY KEY, value TEXT)',
            );
          },
        ),
      );
      await personalDb.insert('sync_meta', {
        'key': LocalDbService.kakaoMemberMetaKey,
        'value': kakaoMember,
      });
      await personalDb.close();

      // Legacy-adopted community.db with no auth_authority row yet.
      final storePath = p.join(dbDir.path, communityStoreFileName);
      store = await CommunityStore.open(path: storePath, scopeRoot: scopeRoot);
      final canonicalStore = await CreationScopeRecord.canonicalize(storePath);
      final activationJson = jsonEncode({
        'kind': 'never_bound_ledger',
        'ledgerEpoch': ledgerEpoch,
        'creationOperationId': opUuid,
        'dbUuid': dbUuid,
      });
      await store.setMeta('db_incarnation', dbUuid);
      await store.setMeta('local_dataset_id', localDatasetId);
      await store.setMeta(
        'creation_receipt',
        jsonEncode({
          'v': 2,
          'creator': 'legacy-adoption',
          'operation': 'legacy_empty_exception',
          'created_at': '2026-12-11T00:00:00.000Z',
          'creationOperationId': opUuid,
          'installationId': installUuid,
          'dbUuid': dbUuid,
          'logicalStore': canonicalStore,
          'phase': 'activated',
          'revision': 1,
          'activation': activationJson,
        }),
      );
      await store.db.insert('context', {
        'id': 1,
        'state': 'active',
        'dataset_key': datasetKey,
        'connection_id': _binding.connection,
        'consent_grant_id': _binding.grant,
        'contributor_fingerprint': fingerprint,
        'writer_epoch': _binding.epoch,
        'policy_version': _binding.policy,
        'consent_text_sha256': _binding.policyHash,
        'source_app': _binding.sourceApp,
        'source_mode': _binding.sourceMode,
        'verified_at': '2026-12-11T00:00:00.000Z',
        'inactive_reason': null,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      final recordFile = await CreationScopeRecord.fileFor(
        canonicalStore,
        scopeRoot: scopeRoot,
      );
      await recordFile.writeAsString(
        CreationScopeRecord.encode(
          creationOperationId: opUuid,
          logicalStore: canonicalStore,
          stage: 'COMMITTED',
          dbUuid: dbUuid,
          creator: 'legacy-adoption',
          operation: 'legacy_empty_exception',
          installationId: installUuid,
          origin: 'legacy_empty_exception',
          phase: 'ACTIVATED',
          activation: activationJson,
        ),
      );

      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.standaloneUsername: username,
      });
      final jwtPayload = base64Url
          .encode(
            utf8.encode(
              jsonEncode({
                'iss': '${config.supabaseUrl}/auth/v1',
                'sub': _binding.owner,
                'session_id': '66666666-6666-4666-8666-666666666666',
              }),
            ),
          )
          .replaceAll('=', '');
      final legacyJwt = 'eyJhbGciOiJIUzI1NiJ9.$jwtPayload.sig';
      FlutterSecureStorage.setMockInitialValues({
        CommunityAuthService.sessionKey: jsonEncode({
          'v': 1,
          'user_id': _binding.owner,
          'access_token': legacyJwt,
          'refresh_token': 'synthetic-refresh',
          'expires_at': 4102444800,
          'state': 'active',
          'display_name': 'fixture',
          'kakao_id': kakaoMember,
          'connected_at': '2026-10-01T00:00:00Z',
        }),
      });
      String? heldLease;
      messenger.setMockMethodCallHandler(attestation, (call) async {
        if (call.method == 'inspectExistingInstallation') {
          return {'status': 'present', 'installId': installUuid};
        }
        if (call.method == 'authLockSessionAcquire') {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (latchBusy) return false;
          if (heldLease != null && heldLease != id) return false;
          heldLease = id;
          return true;
        }
        if (call.method == 'authLockSessionRelease') {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (heldLease == id) heldLease = null;
          return null;
        }
        return null;
      });

      final fence = AuthCommitFence(store: store, dbUuid: dbUuid);
      final protection = ProtectionPort();
      final controller = AuthTransitionController(
        fence: fence,
        protection: protection,
        sessionLatch: AuthSessionWriterLatch(
          waitLimit: const Duration(milliseconds: 50),
        ),
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      AuthCommitFenceBindings.sessionTransitions = ControllerSessionTransitions(
        controller,
      );
      auth = CommunityAuthService(
        config: config,
        client: MockClient((_) async => http.Response('{}', 200)),
      );

      final identity = FileCreationIdentityReader(
        logicalStore: store.path,
        scopeRoot: store.creationScopeRoot,
      );
      expect(await identity.readActivatedLegacy(dbUuid), isNotNull);
      final intake = await OwnerLegacyIntakeReader(
        authConfig: config,
      ).read(store.path, forLoginBinding: true);
      expect(
        intake.ownerEvidence,
        isNotNull,
        reason: 'reads=${intake.adoptionReads}',
      );

      await auth.recheckPreparation();

      expect(auth.state.value.phase, CommunityAccountPhase.preparing);
      expect(
        auth.state.value.notice,
        '연결 준비를 확인하지 못했어요. 다시 확인해 주세요.',
      );
      expect(auth.verifiedGateSession, isNull);
      expect(await fence.readAuthority(), isNull);
      final decoded = lines.map(record).toList();
      expect(
        decoded.any(
          (row) =>
              row['event'] == 'authTransition' &&
              row['stage'] == 'error' &&
              row['code'] == 'session_latch_busy' &&
              row['error_type'] == 'AuthFenceWait',
        ),
        isTrue,
        reason: 'pre-T_begin wait must preserve its closed fence code',
      );
      expect(
        decoded.any(
          (row) =>
              row['event'] == 'authRecovery' &&
              row['stage'] == 'observed' &&
              row['code'] == 'session_latch_busy',
        ),
        isTrue,
        reason: 'recheckPreparation must emit authRecovery.observed for the wait',
      );

      // Once the latch clears, retrying preparation commits the legacy binding
      // and transitions to connected.
      latchBusy = false;
      await auth.recheckPreparation();
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(auth.state.value.notice, isNull);
      final bound = await fence.readAuthority();
      expect(bound?.phase, AuthPhase.stable);
      expect(bound?.ownerId, _binding.owner);
      expect(bound?.loginInstance, isNotNull);
    },
  );

  test(
    'a vanished legacy session does not surface a pre-T_begin startup wait',
    () async {
      final fixture = await _openLegacyPrepFixture(temp);
      fixture.latch.onAcquired = () async {
        await const FlutterSecureStorage().delete(
          key: CommunityAuthService.sessionKey,
        );
      };
      await fixture.auth.recheckPreparation();
      final decoded = lines.map(record).toList();
      expect(
        decoded.any(
          (row) =>
              row['event'] == 'authRecovery' &&
              row['stage'] == 'observed' &&
              row['code'] == 'auth_transition_cancelled',
        ),
        isFalse,
        reason:
            'a session that disappeared during T_begin must fall through to '
            'the logout path instead of emitting the startup wait',
      );
      expect(
        fixture.auth.state.value.phase,
        isNot(CommunityAccountPhase.preparing),
      );
    },
  );

  test(
    'a producer swap does not surface a pre-T_begin startup wait',
    () async {
      final fixture = await _openLegacyPrepFixture(temp);
      fixture.latch.onAcquired = () async {
        AuthCommitFenceBindings.sessionTransitions =
            ControllerSessionTransitions(fixture.controller);
      };
      await fixture.auth.recheckPreparation();
      final decoded = lines.map(record).toList();
      expect(
        decoded.any(
          (row) =>
              row['event'] == 'authRecovery' &&
              row['stage'] == 'observed' &&
              row['code'] == 'auth_transition_cancelled',
        ),
        isFalse,
        reason: 'a replaced producer must not surface the startup wait',
      );
      expect(
        fixture.auth.state.value.phase,
        isNot(CommunityAccountPhase.preparing),
      );
    },
  );

  test(
    'the production post-bind writer refresh forwards no wall clock',
    () async {
      final fixture = await _openCompletedPostBind(
        inactiveReason: 'gate:kakao_required',
      );
      final personal = await CreationScopeRecord.canonicalizeOwnerDb(
        fixture.personalPath,
      );
      final session = await fixture.auth.readPostBindReapprovalSession(
        checkPending: true,
      );
      expect(session, isNotNull);
      // A stale proof (upload not verified) is what makes the real maintenance
      // reader return a candidate instead of "current access is already valid".
      await _writePostBindProof(fixture, session!, uploadVerified: false);
      final reader = _postBindReader(fixture, personal);
      final candidate = await PostBindReapproval.read(
        store: fixture.store,
        auth: fixture.auth,
        record: fixture.record,
        username: _user,
        personal: personal,
        reader: reader,
      );
      expect(candidate, isNotNull, reason: lines.join('\n'));
      expect(candidate!.isMaintenance, isTrue);

      final production = _postBindGate(fixture);
      addTearDown(production.dispose);
      expect(
        production.reconfirmationClockForTest,
        isNull,
        reason: 'the storage-backed gate must keep the production clock null',
      );
      fixture.auth.recordedNows.clear();
      await production.refreshPostBindReapprovedWriter(
        candidate,
        attemptId: 'w65-post-bind-probe',
        reader: reader,
        currentView: () => true,
      );
      expect(fixture.auth.recordedNows, hasLength(1));
      expect(fixture.auth.recordedNows.single, isNull);

      DateTime injected() => DateTime.utc(2026, 12, 11, 12, 30);
      final testing = _postBindGate(fixture, statusClock: injected);
      addTearDown(testing.dispose);
      expect(testing.reconfirmationClockForTest, same(injected));
      fixture.auth.recordedNows.clear();
      await testing.refreshPostBindReapprovedWriter(
        candidate,
        attemptId: 'w65-post-bind-probe',
        reader: reader,
        currentView: () => true,
      );
      expect(fixture.auth.recordedNows, hasLength(1));
      expect(
        identical(fixture.auth.recordedNows.single, injected),
        isTrue,
        reason: 'the injected clock must reach readReconfirmationStatus',
      );
    },
  );

  test(
    'retained cloud writer recovery forwards the optional clock unchanged',
    () async {
      final fixture = await _openCompletedPostBind(
        inactiveReason: 'cloud_unavailable',
      );
      final session = await fixture.auth.readPostBindReapprovalSession(
        checkPending: true,
      );
      expect(session, isNotNull);
      await _writePostBindProof(fixture, session!, cloud: true);
      expect(
        await mayRecoverRetainedCloudWriter(fixture.store),
        isTrue,
        reason: lines.join('\n'),
      );

      fixture.auth.recordedNows.clear();
      await recoverRetainedCloudWriter(
        fixture.store,
        auth: fixture.auth,
        live: () => true,
      );
      expect(
        fixture.auth.recordedNows,
        hasLength(1),
        reason: lines.join('\n'),
      );
      expect(fixture.auth.recordedNows.single, isNull);

      DateTime injected() => DateTime.utc(2026, 12, 11, 12, 45);
      fixture.auth.recordedNows.clear();
      await recoverRetainedCloudWriter(
        fixture.store,
        auth: fixture.auth,
        live: () => true,
        now: injected,
      );
      expect(fixture.auth.recordedNows, hasLength(1));
      expect(identical(fixture.auth.recordedNows.single, injected), isTrue);
    },
  );

  test(
    'the production gate refresh reaches cloud recovery with no wall clock',
    () async {
      final fixture = await _openCompletedPostBind(
        inactiveReason: 'cloud_unavailable',
      );
      final session = await fixture.auth.readPostBindReapprovalSession(
        checkPending: true,
      );
      expect(session, isNotNull);
      await _writePostBindProof(fixture, session!, cloud: true);

      final production = _postBindGate(fixture);
      addTearDown(production.dispose);
      expect(production.reconfirmationClockForTest, isNull);
      fixture.auth.recordedNows.clear();
      await production.refreshNow();
      expect(
        fixture.auth.recordedNows,
        isNotEmpty,
        reason: 'refreshNow must enter retained cloud writer recovery',
      );
      expect(fixture.auth.recordedNows.first, isNull);
    },
  );

  test(
    'the production gate refresh forwards no wall clock on official save recovery',
    () async {
      // Active context skips the retained cloud path, so the only recovery the
      // gate can enter is `recoverOfficialSaveWriter`. A stored proof one
      // generation behind the settings is exactly the completed official save
      // shape: the reader accepts it, but the old proof no longer counts as
      // current access, so the refresh must fall through to the recovery block.
      final fixture = await _openCompletedPostBind(
        inactiveReason: 'gate:kakao_required',
      );
      final session = await fixture.auth.readPostBindReapprovalSession(
        checkPending: true,
      );
      expect(session, isNotNull);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      await prefs.setInt('native_config_generation', 1);
      await _writePostBindProof(fixture, session!);
      await prefs.setInt('native_config_generation', 2);
      expect(
        await mayRecoverRetainedCloudWriter(fixture.store),
        isFalse,
        reason: lines.join('\n'),
      );
      expect(
        await readOfficialSaveCandidate(fixture.store, auth: fixture.auth),
        isNotNull,
        reason: lines.join('\n'),
      );

      final production = _postBindGate(fixture);
      addTearDown(production.dispose);
      expect(
        production.reconfirmationClockForTest,
        isNull,
        reason: 'the storage-backed gate must keep the production clock null',
      );
      fixture.auth.recordedNows.clear();
      await production.refreshNow();
      expect(
        fixture.auth.recordedNows,
        hasLength(1),
        reason: lines.join('\n'),
      );
      expect(
        fixture.auth.recordedNows.single,
        isNull,
        reason: 'official save recovery must forward no wall clock',
      );

      DateTime injected() => DateTime.utc(2026, 12, 11, 13, 15);
      final testing = _postBindGate(fixture, statusClock: injected);
      addTearDown(testing.dispose);
      fixture.auth.recordedNows.clear();
      await testing.refreshNow();
      expect(fixture.auth.recordedNows, hasLength(1));
      expect(
        identical(fixture.auth.recordedNows.single, injected),
        isTrue,
        reason: 'the injected clock must reach official save recovery',
      );
    },
  );

  test(
    'a live pending login keeps preparation out of the pre-T_begin wait',
    () async {
      final fixture = await _openLegacyPrepFixture(temp);
      final pending = jsonEncode({
        'v': 1,
        'attempt_id': 'w65-pending-login',
        'verifier': 'A' * 43,
        'started_at': DateTime.now().millisecondsSinceEpoch,
      });
      // Start the login attempt only after the pre-T_begin binding obtained the
      // writer latch. The next check then sees a busy login and the binding
      // must fall through to the normal session path instead of the startup
      // wait.
      fixture.latch.onAcquired = () async {
        await const FlutterSecureStorage().write(
          key: CommunityAuthService.pendingLoginKey,
          value: pending,
        );
      };

      await fixture.auth.recheckPreparation();

      final decoded = lines.map(record).toList();
      expect(
        decoded.any(
          (row) =>
              row['event'] == 'authRecovery' && row['stage'] == 'observed',
        ),
        isFalse,
        reason:
            'a live login attempt must not surface the pre-T_begin startup wait',
      );
      expect(
        decoded.any((row) => row['code'] == 'auth_transition_cancelled'),
        isFalse,
      );
      expect(
        fixture.auth.state.value.phase,
        isNot(CommunityAccountPhase.preparing),
      );
      expect(
        fixture.auth.state.value.phase,
        CommunityAccountPhase.connected,
      );
    },
  );
}

class _LegacyPrepLatch {
  bool busy = false;
  String? heldLease;
  Future<void> Function()? onAcquired;

  Future<void> acquired() async {
    final callback = onAcquired;
    onAcquired = null;
    if (callback != null) await callback();
  }
}

typedef _LegacyPrepFixture = ({
  CommunityStore store,
  CommunityAuthService auth,
  AuthCommitFence fence,
  AuthTransitionController controller,
  _LegacyPrepLatch latch,
});

Future<_LegacyPrepFixture> _openLegacyPrepFixture(Directory temp) async {
  const dbUuid = '11111111-1111-4111-8111-111111111111';
  const opUuid = '22222222-2222-4222-8222-222222222222';
  const installUuid = '33333333-3333-4333-8333-333333333333';
  const ledgerEpoch = '44444444-4444-4444-8444-444444444444';
  const localDatasetId = '55555555-5555-4555-8555-555555555555';
  const username = 'tester';
  const kakaoMember = '910001';
  final datasetKey = datasetKeyForOfficialId(username);
  final fingerprint = normalContributor(_binding.owner);
  final config = CommunityAuthConfig.validate(
    url: 'https://proj.supabase.test',
    key: 'sb_publishable_test',
  );
  final dbDir = Directory(p.join(temp.path, 'databases'))..createSync();
  final scopeRoot = p.join(temp.path, 'creation-scope');
  Directory(scopeRoot).createSync();
  final docsDir = Directory(p.join(temp.path, 'docs'))..createSync();

  final previousPathProvider = PathProviderPlatform.instance;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const attestation = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  final latch = _LegacyPrepLatch();
  CommunityStore? openStore;
  CommunityAuthService? openAuth;
  addTearDown(() async {
    openAuth?.state.dispose();
    await LocalDbService.closeDb();
    if (openStore != null) await CommunityStore.closeForTest(openStore.path);
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(attestation, null);
    messenger.setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    PathProviderPlatform.instance = previousPathProvider;
  });

  PathProviderPlatform.instance = _TestPathProvider(docsDir.path);
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(dbDir.path);

  // Personal DB with matching Kakao member and no account-change trace.
  final personalPath = p.join(dbDir.path, 'standalone_reports.db');
  final personalDb = await databaseFactory.openDatabase(
    personalPath,
    options: OpenDatabaseOptions(
      version: 1,
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE sync_meta(key TEXT PRIMARY KEY, value TEXT)',
        );
      },
    ),
  );
  await personalDb.insert('sync_meta', {
    'key': LocalDbService.kakaoMemberMetaKey,
    'value': kakaoMember,
  });
  await personalDb.close();

  // Legacy-adopted community.db with no auth_authority row yet.
  final storePath = p.join(dbDir.path, communityStoreFileName);
  final store = await CommunityStore.open(path: storePath, scopeRoot: scopeRoot);
  openStore = store;
  final canonicalStore = await CreationScopeRecord.canonicalize(storePath);
  final activationJson = jsonEncode({
    'kind': 'never_bound_ledger',
    'ledgerEpoch': ledgerEpoch,
    'creationOperationId': opUuid,
    'dbUuid': dbUuid,
  });
  await store.setMeta('db_incarnation', dbUuid);
  await store.setMeta('local_dataset_id', localDatasetId);
  await store.setMeta(
    'creation_receipt',
    jsonEncode({
      'v': 2,
      'creator': 'legacy-adoption',
      'operation': 'legacy_empty_exception',
      'created_at': '2026-12-11T00:00:00.000Z',
      'creationOperationId': opUuid,
      'installationId': installUuid,
      'dbUuid': dbUuid,
      'logicalStore': canonicalStore,
      'phase': 'activated',
      'revision': 1,
      'activation': activationJson,
    }),
  );
  await store.db.insert('context', {
    'id': 1,
    'state': 'active',
    'dataset_key': datasetKey,
    'connection_id': _binding.connection,
    'consent_grant_id': _binding.grant,
    'contributor_fingerprint': fingerprint,
    'writer_epoch': _binding.epoch,
    'policy_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
    'source_app': _binding.sourceApp,
    'source_mode': _binding.sourceMode,
    'verified_at': '2026-12-11T00:00:00.000Z',
    'inactive_reason': null,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  final recordFile = await CreationScopeRecord.fileFor(
    canonicalStore,
    scopeRoot: scopeRoot,
  );
  await recordFile.writeAsString(
    CreationScopeRecord.encode(
      creationOperationId: opUuid,
      logicalStore: canonicalStore,
      stage: 'COMMITTED',
      dbUuid: dbUuid,
      creator: 'legacy-adoption',
      operation: 'legacy_empty_exception',
      installationId: installUuid,
      origin: 'legacy_empty_exception',
      phase: 'ACTIVATED',
      activation: activationJson,
    ),
  );

  SharedPreferences.setMockInitialValues({
    AppPrefsKeys.standaloneUsername: username,
  });
  final jwtPayload = base64Url
      .encode(
        utf8.encode(
          jsonEncode({
            'iss': '${config.supabaseUrl}/auth/v1',
            'sub': _binding.owner,
            'session_id': '66666666-6666-4666-8666-666666666666',
          }),
        ),
      )
      .replaceAll('=', '');
  final legacyJwt = 'eyJhbGciOiJIUzI1NiJ9.$jwtPayload.sig';
  FlutterSecureStorage.setMockInitialValues({
    CommunityAuthService.sessionKey: jsonEncode({
      'v': 1,
      'user_id': _binding.owner,
      'access_token': legacyJwt,
      'refresh_token': 'synthetic-refresh',
      'expires_at': 4102444800,
      'state': 'active',
      'display_name': 'fixture',
      'kakao_id': kakaoMember,
      'connected_at': '2026-10-01T00:00:00Z',
    }),
  });
  messenger.setMockMethodCallHandler(attestation, (call) async {
    if (call.method == 'inspectExistingInstallation') {
      return {'status': 'present', 'installId': installUuid};
    }
    if (call.method == 'authLockSessionAcquire') {
      final id = (call.arguments as Map)['lease_id'] as String;
      if (latch.busy) return false;
      if (latch.heldLease != null && latch.heldLease != id) return false;
      latch.heldLease = id;
      await latch.acquired();
      return true;
    }
    if (call.method == 'authLockSessionRelease') {
      final id = (call.arguments as Map)['lease_id'] as String;
      if (latch.heldLease == id) latch.heldLease = null;
      return null;
    }
    return null;
  });

  final fence = AuthCommitFence(store: store, dbUuid: dbUuid);
  final protection = ProtectionPort();
  final controller = AuthTransitionController(
    fence: fence,
    protection: protection,
    sessionLatch: AuthSessionWriterLatch(
      waitLimit: const Duration(milliseconds: 50),
    ),
  );
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  AuthCommitFenceBindings.sessionTransitions = ControllerSessionTransitions(
    controller,
  );
  final auth = CommunityAuthService(
    config: config,
    client: MockClient((_) async => http.Response('{}', 200)),
  );
  openAuth = auth;

  final identity = FileCreationIdentityReader(
    logicalStore: store.path,
    scopeRoot: store.creationScopeRoot,
  );
  expect(await identity.readActivatedLegacy(dbUuid), isNotNull);
  final intake = await OwnerLegacyIntakeReader(
    authConfig: config,
  ).read(store.path, forLoginBinding: true);
  expect(intake.ownerEvidence, isNotNull);

  return (
    store: store,
    auth: auth,
    fence: fence,
    controller: controller,
    latch: latch,
  );
}

Future<_W65PostBindFixture> _openCompletedPostBind({
  required String inactiveReason,
}) async {
  databaseFactory = databaseFactoryFfiNoIsolate;
  final fixture = _W65PostBindFixture();
  addTearDown(fixture.tearDown);
  await fixture.setUp(
    inactiveReason: inactiveReason,
    explicitDenial: null,
    prefsSuperseded: false,
  );
  // The default post-bind reader resolves the account recovery root through
  // path_provider; point it at the fixture directory.
  final previousPathProvider = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _TestPathProvider(fixture.dir.path);
  addTearDown(() {
    PathProviderPlatform.instance = previousPathProvider;
  });
  if (inactiveReason != 'cloud_unavailable') {
    // A plain maintenance read keeps the live writer active; the sealed record
    // still carries the original kakao_required closure.
    await fixture.store.db.update('context', {
      'state': 'active',
      'inactive_reason': null,
    });
  }

  // The denial revision is the same local stamp the real status check writes.
  const revision = '10';
  await fixture.store.setMeta('access_denial_revision_v1', revision);
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  await prefs.setString(accessRevisionKey, revision);

  // Main's F6 startup evidence: this device was not transferred.
  MainProcessTransferEvidence.record(
    TransferIntakeOutcome(
      const NotTransferred('decisive_present'),
      evidence: TransferEvidence(
        sharedFiles: const {'databases/community.db': TransferRead.present},
        sharedPrefsKeys: TransferRead.absent,
        nativeControlFamily: TransferRead.present,
        ownerCreationRecord: TransferRead.present,
        attestationSequence: TransferRead.absent,
        nativeWorkState: TransferRead.absent,
        ledger: TransferLedger.bound,
        cRowMismatch: TransferRead.absent,
        personalAccountChange: TransferRead.absent,
        quarantine: TransferQuarantineState.none,
        sharedDbIncarnation: TransferIncarnation(
          TransferRead.present,
          fixture.dbUuid,
          'read',
        ),
      ),
    ),
  );
  OwnershipBroker.resetEngineForTest();
  final native = ControlV2TestNative()..boundDbUuid = fixture.dbUuid;
  OwnershipBroker.engine.controlTransport(invoke: native.invoke);

  StandaloneAuthService.passwordReaderOverride =
      () async => 'fixture-password';
  StandaloneApiService.httpClientFactoryForTest = () => MockClient(
    (_) async => http.Response(
      jsonEncode({
        'totalCnt': 1,
        'result': [
          {'C_NO': 'fixture-report'},
        ],
      }),
      200,
    ),
  );
  addTearDown(() {
    MainProcessTransferEvidence.resetForTest();
    OwnershipBroker.resetEngineForTest();
    StandaloneAuthService.passwordReaderOverride = null;
    StandaloneApiService.httpClientFactoryForTest = null;
  });
  return fixture;
}

OwnerLegacyIntakeReader _postBindReader(
  _W65PostBindFixture fixture,
  String personal,
) => OwnerLegacyIntakeReader(
  personalDbPath: personal,
  authConfig: fixture.config,
  documentsDir: fixture.dir.path,
  accountRecoveryRoot: Directory('${fixture.dir.path}/account-recovery'),
);

CommunityGate _postBindGate(
  _W65PostBindFixture fixture, {
  DateTime Function()? statusClock,
}) {
  final gate = CommunityGate(
    config: fixture.config,
    auth: fixture.auth,
    store: fixture.store,
    secureStorage: fixture.storage,
    httpClient: fixture.httpClient,
    appMode: () => 'standalone',
    officialAccountId: () async => _user,
    checkDataOwner: (_) async => 'ok',
    mayQuerySharingOverride: () async => true,
    deviceLabel: () => 'S20 Ultra',
    platformName: () => 'android',
    statusClock: statusClock,
  );
  return gate;
}

/// Publishes the AccessEvidence proof the real post-bind reader expects. The
/// proof mirrors what a real successful status check writes: the active
/// context, the sealed reconfirmation id and the current denial revision.
Future<void> _writePostBindProof(
  _W65PostBindFixture fixture,
  ({
    LegacyOwnerLogin login,
    String connectionId,
    String dataset,
    int epoch,
    String project,
    String storageDigest,
    String? consentGrant,
  })
  session, {
  bool cloud = false,
  bool uploadVerified = true,
}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final revision =
      (await fixture.store.meta('access_denial_revision_v1')) ?? '10';
  await prefs.setString(accessRevisionKey, revision);
  final configuration = prefs.getInt('native_config_generation') ?? 0;
  final context = (await fixture.store.context())!;
  final proofContext = <String, Object?>{
    ...context,
    'state': 'active',
    'inactive_reason': null,
  };
  final binding = AccessBinding(
    namespace: session.login.project,
    owner: _fp,
    memberKey: sha256
        .convert(utf8.encode(jsonEncode(session.login.member)))
        .toString(),
    dataset: _dataset,
    local: _local,
    database: fixture.dbUuid,
    login: session.login.tag!,
    configuration: configuration,
    context: proofContext,
  );
  final proof = <String, Object?>{
    'version': 1,
    'access_revision': revision,
    'namespace': binding.namespace,
    'owner': binding.owner,
    'queue_owner': binding.owner,
    'identity': binding.identity,
    'member_key': binding.memberKey,
    'dataset': binding.dataset,
    'local': binding.local,
    'database': binding.database,
    'login': binding.login,
    'native_generation': binding.configuration,
    'last_success_at': DateTime.now().millisecondsSinceEpoch,
    'context': proofContext,
    'upload_verified': uploadVerified,
    'reconfirmation_id': fixture.record.confirmationId,
    'reconfirmation_denial': revision,
  };
  await prefs.setString(processingIdentityKey, jsonEncode(proof));
  if (cloud) {
    await fixture.store.setMeta(
      'offline_capture',
      jsonEncode({
        'account': _fp,
        'dataset_key': _dataset,
        'local_dataset_id': _local,
        'context': proofContext,
        'blocked_reason': null,
      }),
    );
  }
}

class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this._dir);
  final String _dir;

  @override
  Future<String?> getApplicationDocumentsPath() async => _dir;

  @override
  Future<String?> getApplicationSupportPath() async => _dir;

  @override
  Future<String?> getTemporaryPath() async => _dir;
}
// ---- W6-5 post-bind fixture (adapted from the D422 reclaim fixture) ----
const _origin = 'https://fixture.example';
const _user = 'fixture_user';
const _member = '12345';
const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _install = 'd02a5e21-7b39-4b86-8ffb-f2a69069251c';
const _creationOp = '3c2f8890-8114-4d06-a5f8-446655440001';
const _ledgerEpoch = '22222222-2222-4222-8222-222222222222';
const _local = '8f0cb022-70e1-43c5-8425-121609431017';
const _oldConnection = '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8';
const _newConnection = '70000000-0000-4000-8000-000000000012';
const _oldGrant = '8149eddd-04ae-49b3-8ab0-1be4b4738152';
const _newGrant = 'c57e8446-9f2c-4c34-a311-9be4b4738222';
const _change = '4fbe1e31-4043-4efd-ae9a-01ae6cbfca11';
const _op = '0f8fad5b-d9cb-469f-a165-70867728950e';
const _confirmationId = '6b9e7724-3ef1-4c28-92aa-3194e8701122';
const _loginTag = '9d6a5431-1e22-4b78-a111-776655443322';
const _session = 'be24186f-12bf-4fe3-b8bb-be42d145cd8a';
const _at = '2026-11-27T11:43:00.000Z';
const _oldPolicy = '2026-10-21.1';
const _newPolicy = '2026-12-08.1';
final _oldPolicyHash = 'a' * 64;
final _newPolicyHash = 'b' * 64;
final _pinHash = 'c' * 64;
final _dataset = datasetKeyForOfficialId(_user);
final _fp = normalContributor(_owner);
final _namespace = projectNamespace(_origin);

/// Minimal subclass that publishes the stored session as verified without
final class _W65PostBindAuth extends CommunityAuthService {
  _W65PostBindAuth({
    required super.config,
    required super.client,
    required super.storage,
  });

  @override
  ({CommunityAccountPhase phase, bool restored, bool storageOnly})?
  get verifiedGateSession => (
    phase: CommunityAccountPhase.connected,
    restored: true,
    storageOnly: false,
  );

  @override
  Future<CommunityAccountPhase> savedSessionPhase() async =>
      CommunityAccountPhase.connected;

  void publishConnected() {
    state.value = const CommunityAuthState(
      CommunityAccountPhase.connected,
      account: CommunityAccountInfo(displayName: 'Fixture'),
    );
  }

  /// Records the optional clock the product forwards into the status reader.
  /// The probe aborts before any network call but after the argument is bound.
  final List<DateTime Function()?> recordedNows = [];

  @override
  Future<ReconfirmationAuthProof> readReconfirmationStatus({
    required LegacyOwnerLogin login,
    KakaoOwnerCandidate? direct,
    ReconfirmationExecution? existingApproval,
    PostBindReapproval? postBindApproval,
    required ReconfirmationBinding binding,
    required Future<bool> Function() current,
    void Function(Future<http.Response>)? onActualRequest,
    DateTime Function()? now,
  }) async {
    recordedNows.add(now);
    throw const AuthFenceWait('reconfirmation_changed');
  }
}

/// Pure-Dart fixture reproducing a completed D422 (`keep_current_connection`)
/// installation with real SQLite databases, sealed MAC, CreationScopeRecord
/// slot, AuthCommitFence stable row, and programmable server status/takeover.
final class _W65PostBindFixture {
  static int _seq = 0;
  final String dbUuid =
      '490accca-4ebd-40ff-a16b-${(++_seq).toString().padLeft(12, '0')}';
  late Directory dir;
  late String scopeRoot;
  late String personalPath;
  late String sharedPath;
  late CommunityStore store;
  late _W65PostBindAuth auth;
  late ReconfirmationRecord record;
  final config = CommunityAuthConfig.validate(url: _origin, key: 'fixture');
  final storage = D422FixtureStorage();
  final requests = <String>[];

  /// Fingerprint sealed into the completed D422 record and its old context.
  /// Tests that must isolate the record-vs-session fingerprint guard set this
  /// apart from the live session fingerprint.
  String recordFingerprint = _fp;

  // Programmable server state
  String requiredPolicy = _newPolicy;
  String requiredPolicyHash = _newPolicyHash;
  String consentState = 'active';
  String consentGrant = _newGrant;
  String consentPolicy = _newPolicy;
  String consentPolicyHash = _newPolicyHash;
  String serverFingerprint = _fp;
  String? serverDataset = _dataset;
  String activeConnection = _oldConnection;
  int activeEpoch = 5;
  bool otherDeviceActive = true;
  String? minMobileVersion;
  int registrations = 0;

  late final MockClient httpClient = MockClient((request) async {
    final path = request.url.path;
    requests.add(path);
    if (path == '/auth/v1/user') {
      return http.Response(
        jsonEncode({
          'id': _owner,
          'identities': [
            {
              'provider': 'kakao',
              'identity_data': {'sub': _member},
            },
          ],
        }),
        200,
      );
    }
    if (path == '/functions/v1/community-account/connections') {
      registrations++;
      final body = jsonDecode(request.body) as Map;
      if (body['takeover'] == true) {
        activeConnection = _newConnection;
        activeEpoch = 7;
        otherDeviceActive = false;
      }
      return http.Response(
        jsonEncode({
          'protocol': 3,
          'connection_id': activeConnection,
          'writer_epoch': activeEpoch,
          'superseded_previous': body['takeover'] == true,
        }),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    if (path == '/functions/v1/community-account/binding-check') {
      final body = jsonDecode(request.body) as Map;
      return http.Response(
        jsonEncode({'protocol': body['protocol'] ?? 2, 'state': 'mine'}),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    if (path == '/functions/v1/community-account/policy') {
      return http.Response(
        jsonEncode({
          'version': requiredPolicy,
          'consent_text_sha256': requiredPolicyHash,
          'title': '지도 공유 동의',
          'body': '동의 본문',
        }),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    if (path == '/functions/v1/community-account/status') {
      final consentValid =
          consentState == 'active' &&
          consentPolicy == requiredPolicy &&
          consentPolicyHash == requiredPolicyHash;
      final body = <String, Object?>{
        'protocol': 1,
        'gate': {
          'kakao': true,
          'consent': consentValid,
          'can_enter': consentValid,
          'reasons': consentValid ? [] : ['consent_outdated'],
        },
        'policy': {
          'required_version': requiredPolicy,
          'consent_text_sha256': requiredPolicyHash,
        },
        'consent': {
          'state': consentState,
          'grant_id': consentGrant,
          'policy_version': consentPolicy,
          'consent_text_sha256': consentPolicyHash,
          'granted_at': _at,
        },
        'contributor': {'status': 'active'},
        'official_account': {'dataset_key': serverDataset},
        if (otherDeviceActive)
          'active_writer': {'target_token': takeoverFixtureTarget},
        'connection': {
          'connection_id': activeConnection,
          'status': otherDeviceActive ? 'superseded' : 'active',
          'writer_epoch': activeEpoch,
          'bound_to_current_session': true,
          'last_accepted_revision': 10,
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        },
        'account': {
          'fingerprint': serverFingerprint,
          'hidden_reason': [],
          'recovery_required': false,
          'recovery_epoch': null,
          'eligibility_revision': '0',
          'consent_epoch': 2,
        },
        'server_time': DateTime.now().toUtc().toIso8601String(),
        if (minMobileVersion != null)
          'client_requirement': {
            'min_version': {'pc': null, 'mobile': minMobileVersion},
            'url': {'pc': null, 'mobile': playStoreUrl},
            'message': '지도 공유 동의문이 바뀌었어요. 업데이트해 주세요.',
            'enforce_from': '2026-12-08T00:00:00.000Z',
          },
        'ingest': {
          'contracts': [2, 3],
          'paused': false,
        },
        'account_upload': {
          'state': 'allowed',
          'reason': null,
          'inquiry_id': null,
          'revision': '0',
          'blocked_at': null,
        },
        'upload_allowed': {
          'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
          'can_upload_batch': {
            'allowed': false,
            'code': 'upload_session_required',
          },
        },
      };
      return http.Response(
        jsonEncode(body),
        200,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    }
    return http.Response('{"error":"unexpected:$path"}', 404);
  });

  Future<void> setUp({
    required String inactiveReason,
    required String? explicitDenial,
    required bool prefsSuperseded,
    String? originGrant = _oldGrant,
  }) async {
    dir = await Directory.systemTemp.createTemp('d422_reclaim_policy_');
    scopeRoot = '${dir.path}/creation-scope';
    await Directory(scopeRoot).create(recursive: true);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _user,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
      AppPrefsKeys.sharingSelected: true,
      DirectKakaoOwner.prefsMemberIdKey: _member,
      'native_config_generation': 2,
      UserActionNotifier.prefsWriterSuperseded: prefsSuperseded,
    });
    FlutterSecureStorage.setMockInitialValues({});

    databaseFactory.setDatabasesPath(dir.path);
    personalPath = '${dir.path}/standalone_reports.db';
    sharedPath = '${dir.path}/community.db';

    LocalDbService.communityScopeRootForTest = scopeRoot;
    await LocalDbService.closeDb();
    await LocalDbService.db;
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, _member);

    const sealKey = 'fixture-d422-seal-key';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(reconfirmationChannel, (call) async {
          if (call.method == 'inspectExistingInstallation' ||
              call.method == 'ensureInstallationForAdoption') {
            return {'status': 'present', 'installId': _install};
          }
          if (call.method == 'readReconfirmationOriginPin') {
            return _pinHash;
          }
          final digest = call.arguments['digest'] as String;
          final mac = Hmac(
            sha256,
            utf8.encode(sealKey),
          ).convert(utf8.encode(digest)).toString();
          return call.method == 'sealOfficialAccountReconfirmation'
              ? mac
              : mac == call.arguments['mac'];
        });
    InstallationIdentityPort.genesisReadForTest = () async =>
        const InstallationIdentityPresent(_install);

    final claims = base64UrlEncode(
      utf8.encode(
        jsonEncode({
          'iss': '$_origin/auth/v1',
          'sub': _owner,
          'session_id': _session,
          'exp': 4102444800,
        }),
      ),
    );
    await storage.write(
      key: StandaloneAuthService.sessionStorageKey,
      value: const OfficialSession(
        token: 'fixture',
        username: _user,
        epoch: 'fixture-epoch',
        cookies: {'JSESSIONID': 'fixture'},
      ).encode(),
    );
    await storage.write(
      key: CommunityAuthService.sessionKey,
      value: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': _owner,
        'kakao_id': _member,
        'connected_at': _at,
        'access_token': 'fixture.$claims.signature',
        'refresh_token': 'fixture-refresh',
        'expires_at': 4102444800,
      }),
    );
    await storage.write(
      key: CommunityGate.connectionStorageKey,
      value: jsonEncode({
        'v': 1,
        'connection_id': _oldConnection,
        'connection_secret': 'old-secret',
        'dataset_key': _dataset,
        'project_namespace': _namespace,
        'writer_epoch': 5,
      }),
    );
    await storage.write(
      key: 'community_consent_history_v1:$_fp',
      value: jsonEncode({
        'grant_id': _oldGrant,
        'last_g1': {'member': _member, 'dataset': _dataset},
      }),
    );

    auth = _W65PostBindAuth(
      config: config,
      client: httpClient,
      storage: storage,
    );
    await auth.load();
    CommunityAuthService.instance = auth;

    store = await CommunityStore.open(
      path: sharedPath,
      scopeRoot: scopeRoot,
      factory: databaseFactoryFfiNoIsolate,
    );

    final canonicalPersonal = await CreationScopeRecord.canonicalizeOwnerDb(
      personalPath,
    );
    final canonicalShared = await CreationScopeRecord.canonicalizeOwnerDb(
      sharedPath,
    );

    final oldContext = {
      'id': 1,
      'state': 'active',
      'inactive_reason': null,
      'contributor_fingerprint': recordFingerprint,
      'connection_id': _oldConnection,
      'writer_epoch': 5,
      'dataset_key': _dataset,
      'consent_grant_id': _oldGrant,
      'policy_version': _oldPolicy,
      'consent_text_sha256': _oldPolicyHash,
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
      'verified_at': _at,
    };
    final inactiveAfterChange = {
      ...oldContext,
      'state': 'inactive',
      'inactive_reason': 'official_account_change',
    };
    final rawFence = jsonEncode({
      'v': 1,
      'change_id': _change,
      'target_digest': sha256.convert(utf8.encode(_user)).toString(),
      'remote_disposition': 'pending',
      'remote_scopes': [
        {
          'owner': _owner,
          'namespace': _namespace,
          'context': oldContext,
          'history': [
            {
              'account': recordFingerprint,
              'grant': _oldGrant,
              'member': _member,
              'dataset': _dataset,
            },
          ],
        },
      ],
      'external_stamp': _oldPolicyHash,
      'fenced_sql_stamp': _oldPolicyHash,
    });
    const receiptKey = '$reconfirmationReceiptPrefix$_op';
    final rawReceipt = jsonEncode({
      'v': 1,
      'operation_id': _op,
      'owner': _install,
      'generation': '0',
      'effects': [
        {
          'effect': 'deactivated',
          'before': oldContext,
          'after': inactiveAfterChange,
          'before_dataset': _local,
          'after_dataset': _local,
        },
      ],
    });

    final loginDigest = reconfirmationDigest('login', [
      _owner,
      _member,
      _at,
      null,
      _namespace,
      _session,
    ]);
    final filesDigest = reconfirmationFilesDigest(
      _install,
      canonicalPersonal,
      await DatabaseFiles.identity(File(canonicalPersonal)),
      canonicalShared,
      await DatabaseFiles.identity(File(canonicalShared)),
    );
    record = await ReconfirmationRecord.seal({
      'v': 1,
      'purpose': reconfirmationKey,
      'confirmation_id': _confirmationId,
      'action': 'keep_current_connection',
      'confirmed_at': _at,
      'original': {
        'change_id': _change,
        'operation_id': _op,
        'fence': sha256.convert(utf8.encode(rawFence)).toString(),
        'receipt_key': sha256.convert(utf8.encode(receiptKey)).toString(),
        'receipt': sha256.convert(utf8.encode(rawReceipt)).toString(),
        'scope': reconfirmationDigest('scope', [
          (jsonDecode(rawFence)['remote_scopes'] as List).single,
          {
            ...inactiveAfterChange,
            'inactive_reason': reconfirmationInactiveReason('kakao_required'),
          },
        ]),
      },
      'subject': {
        'installation': _install,
        'native_pin': _pinHash,
        'files': filesDigest,
        'personal': _oldPolicyHash,
        'login': loginDigest,
        'target': sha256.convert(utf8.encode(_user)).toString(),
        'dataset': _dataset,
        'local_dataset': _local,
        'db_incarnation': dbUuid,
        'work_generation': '0',
        'source_generation': '0',
        'journal': _oldPolicyHash,
      },
      'baseline': {
        'external': _oldPolicyHash,
        'sql': _oldPolicyHash,
        'denial_reason': 'kakao_required',
      },
      'server': {
        'origin': reconfirmationDigest('origin', _origin),
        'connection': reconfirmationDigest('connection', _oldConnection),
        'permissions': _oldPolicyHash,
        'server_time': _at,
        'received_at': _at,
        'session': loginDigest,
      },
    });

    // Write activated CreationScopeRecord slot matching record.
    final originalNativeRead = {
      'version': 1,
      'reads': {
        'nativeValidControlRow': 'absent',
        'creatorReceipt': 'absent',
        'activationTrace': 'malformed',
        'currentGenerationTrace': 'absent',
      },
    };
    final evaluationNativeRead = {
      'version': 1,
      'reads': {
        'nativeValidControlRow': 'absent',
        'creatorReceipt': 'absent',
        'activationTrace': 'present',
        'currentGenerationTrace': 'absent',
      },
    };
    final readSet = {
      'version': 2,
      'reads': {
        'canonicalUuid': 'present',
        'personalAccountChangePhase': 'absent',
        'personalAccountChangePending': 'absent',
        'sharedJournal': 'present',
        'sharedReceipt': 'present',
        'sharedContext': 'present',
        'sharedAuthAuthority': 'absent',
        'sharedAccessEvidence': 'present',
        'exchangeHistory': 'absent',
        'recoveryHistory': 'absent',
        'creatorReceipt': 'absent',
        'activationTrace': 'present',
        'currentGenerationTrace': 'absent',
        'nativeValidControlRow': 'absent',
      },
    };
    final intake = {
      'format': d370AliasIntakeFormat,
      'operationId': _creationOp,
      'dbUuid': dbUuid,
      'owner': {'digest': record.ownerDigest, 'incarnation': dbUuid},
      'transfer': {
        'judgment': 'notTransferred',
        'quarantine': {'kind': 'none'},
      },
      'readSet': readSet,
    };
    final envelope = controlV2Canonical({
      ...intake,
      'receiptDigest': d370Digest({'intake': intake}),
      'pinSha256': _pinHash,
      'originalNativeRead': originalNativeRead,
      'evaluationNativeRead': evaluationNativeRead,
      'androidOwnerEvidence': {'version': 2, 'digest': record.ownerDigest},
    });
    final intakeDigest = sha256.convert(utf8.encode(envelope)).toString();
    final activation = jsonEncode(
      NeverBoundLedgerBinding.fromRecordValue({
        'kind': 'never_bound_ledger',
        'ledgerEpoch': _ledgerEpoch,
        'creationOperationId': _creationOp,
        'dbUuid': dbUuid,
      }).toRecordValue(),
    );
    decodeD370OwnerEnvelope(jsonDecode(envelope));
    final slotJson = CreationScopeRecord.encode(
      creationOperationId: _creationOp,
      logicalStore: canonicalShared,
      stage: 'runtime',
      dbUuid: dbUuid,
      creator: 'legacy-adoption',
      operation: 'legacy_never_bound_row_D244',
      installationId: _install,
      origin: 'legacy_never_bound_row_D244',
      revision: 1,
      phase: 'ACTIVATED',
      activation: activation,
      intakeDigest: intakeDigest,
      intakeEvidence: envelope,
    );
    expect(CreationScopeRecord.decode(slotJson), isNotNull);
    final slotFile = await CreationScopeRecord.fileFor(
      canonicalShared,
      scopeRoot: scopeRoot,
    );
    await slotFile.writeAsString(slotJson, flush: true);

    final creationReceipt = jsonEncode({
      'v': 2,
      'creator': 'legacy-adoption',
      'operation': 'legacy_never_bound_row_D244',
      'created_at': _at,
      'creationOperationId': _creationOp,
      'installationId': _install,
      'dbUuid': dbUuid,
      'logicalStore': canonicalShared,
      'phase': 'activated',
      'revision': 1,
      'activation': null,
    });

    // Populate community.db meta, context, and auth_authority.
    await store.db.insert('context', {
      ...oldContext,
      'state': 'inactive',
      'inactive_reason': inactiveReason,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await store.setMeta('db_incarnation', dbUuid);
    await store.setMeta('local_dataset_id', _local);
    await store.setMeta('work_generation', '0');
    await store.setMeta('source_generation', '0');
    await store.setMeta('creation_receipt', creationReceipt);
    await store.setMeta(reconfirmationFenceKey, rawFence);
    await store.setMeta(receiptKey, rawReceipt);
    await store.setMeta(reconfirmationKey, record.encoded);
    if (explicitDenial != null) {
      await store.setMeta('access_explicit_denial_v1', explicitDenial);
    }
    if (originGrant != null) {
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode({
          'grant_id': originGrant,
          'owner_id': _owner,
          'dataset_key': _dataset,
          'local_dataset_id': _local,
          'db_incarnation': dbUuid,
          'revocation_revision': 0,
          'recorded_at': _at,
          'contributor_fingerprint': _fp,
          'connection_id': _oldConnection,
          'writer_epoch': 5,
        }),
      );
    }
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': dbUuid,
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': _owner,
      'login_instance': _loginTag,
      'last_completed_op_id': _confirmationId,
      'last_completed_descriptor': AuthTransitionTarget.login(
        _owner,
        _loginTag,
      ).descriptor,
      'last_completed_generation': 1,
      'last_completed_phase': 'stable',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    // Align externalAuthSession's loginInstance with auth_authority.
    await storage.write(
      key: CommunityAuthService.sessionKey,
      value: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': _owner,
        'kakao_id': _member,
        'connected_at': _at,
        'login_instance': _loginTag,
        'access_token': 'fixture.$claims.signature',
        'refresh_token': 'fixture-refresh',
        'expires_at': 4102444800,
      }),
    );
    await auth.load();
    auth.publishConnected();
    // Ensure SharingStatusService knows sharing was selected.
    await SharingStatusService(store: store).markSharingSelected();
    // Pin exact filesDigest after all SQLite writes settle.
    final updatedFilesDigest = reconfirmationFilesDigest(
      _install,
      canonicalPersonal,
      await DatabaseFiles.identity(File(canonicalPersonal)),
      canonicalShared,
      await DatabaseFiles.identity(File(canonicalShared)),
    );
    expect(updatedFilesDigest, filesDigest);
    // Sanity-check all completed D422 invariants in fixture setup.
    final phase = await ReconfirmationProgress.read(
      record,
      canonicalShared,
      scopeRoot: scopeRoot,
    );
    expect(phase.activated, isTrue);
    expect(phase.database, dbUuid);
    phase.checkCreationSql({
      'creation_receipt': creationReceipt,
      'db_incarnation': dbUuid,
    });
    expect(record.matchesOriginal(rawFence, receiptKey, rawReceipt), isTrue);
    final authority = await AuthCommitFence(
      store: store,
      dbUuid: dbUuid,
    ).readAuthority();
    expect(authority?.phase, AuthPhase.stable);
    expect(authority?.generation, 1);
    expect(authority?.row['last_completed_op_id'], _confirmationId);
    final extSession = await auth.externalAuthSession();
    expect(extSession?.usable, isTrue);
    expect(extSession?.ownerId, _owner);
    expect(extSession?.loginInstance, _loginTag);
    expect(await auth.matchesReconfirmationSession(record), isTrue);
    expect(await auth.sessionKakaoId(), _member);
    expect(
      await const OwnerLegacyIntakeReader().readReconfirmationMember(
        canonicalPersonal,
      ),
      _member,
    );
  }

  CommunityGate makeGate() => CommunityGate(
    auth: auth,
    config: config,
    store: store,
    appMode: () => 'standalone',
    officialAccountId: () async => _user,
    checkDataOwner: (_) async => 'ok',
    mayQuerySharingOverride: () async => true,
    httpClient: httpClient,
    secureStorage: storage,
    deviceLabel: () => 'S20 Ultra',
    platformName: () => 'android',
    takeoverProofForTest:
        ({
          required store,
          required owner,
          required authGeneration,
          required dataset,
          required binding,
          required current,
        }) async {
          final issuedAt = DateTime.now().toUtc();
          final expiresAt = issuedAt.add(const Duration(minutes: 5));
          return IssuedTakeoverProof.fromJson({
            'protocol': 3,
            'purpose': 'takeover',
            'proof_id': '88888888-8888-4888-8888-888888888881',
            'account_id': owner,
            'attempt_id': binding['attempt_id'],
            'challenge_id': '88888888-8888-4888-8888-888888888882',
            'key_id': '88888888-8888-4888-8888-888888888883',
            'dataset_key': dataset,
            'expected_writer_token': binding['expected_writer_token'],
            'issued_at': issuedAt.toIso8601String(),
            'expires_at': expiresAt.toIso8601String(),
          });
        },
  );

  Future<void> tearDown() async {
    UpdateRequirement.versionForTest = null;
    CommunityAccountClient.versionForTest = null;
    UpdateRequirement.current.value = UpdateRequirement.unlocked;
    InstallationIdentityPort.genesisReadForTest = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(reconfirmationChannel, null);
    LocalDbService.communityScopeRootForTest = null;
    try {
      await LocalDbService.closeDb();
    } catch (_) {}
    try {
      await CommunityStore.closeForTest(sharedPath);
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}
