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
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/creation_identity_reader.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';

import '../auth/auth_fence_fixture.dart' show ProtectionPort;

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
