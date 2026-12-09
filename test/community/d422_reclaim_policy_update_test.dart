import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/d370_alias_evidence.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/capture/server_completed.dart'
    show applyPreviousOfficialAccountDeletionIn;
import 'package:safetyreport/community/client_notice.dart'
    show
        ClientNotice,
        clientUpgradeJournalBlockedReason,
        clientUpgradeOutboxErrorCode;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/community/upload/community_uploader.dart'
    show
        legacyUploadLiveStates,
        legacyUploadPickStates,
        legacyUploadScopeFilter,
        legacyUploadStatesIn;
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart'
    show SqlV3State, v3StateScope;
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/services/runner_legacy_transfer_evidence.dart';
import 'package:safetyreport/services/transfer_intake.dart';
import 'package:safetyreport/services/transfer_intake_runner.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/file_storage.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/control_v2_test_native.dart';
import '../support/d422_host_fixture.dart';
import 'fake_account.dart' show takeoverFixtureTarget;

const _origin = 'https://fixture.example';
const _user = 'fixture_user';
const _member = '12345';
const _owner = '550e8400-e29b-41d4-a716-446655440000';
const _install = 'd02a5e21-7b39-4b86-8ffb-f2a69069251c';
const _dbUuid = '490accca-4ebd-40ff-a16b-61edb09a57fc';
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
/// requiring Android native `ControllerSessionTransitions`.
final class _FixtureAuthService extends CommunityAuthService {
  _FixtureAuthService({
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
}

/// Pure-Dart fixture reproducing a completed D422 (`keep_current_connection`)
/// installation with real SQLite databases, sealed MAC, CreationScopeRecord
/// slot, AuthCommitFence stable row, and programmable server status/takeover.
final class _D422PolicyFixture {
  static int _seq = 0;
  final String dbUuid =
      '490accca-4ebd-40ff-a16b-${(++_seq).toString().padLeft(12, '0')}';
  late Directory dir;
  late String scopeRoot;
  late String personalPath;
  late String sharedPath;
  late CommunityStore store;
  late CommunityAuthService auth;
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

    auth = _FixtureAuthService(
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
    (auth as _FixtureAuthService).publishConnected();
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
    expect(
      record.matchesOriginal(rawFence, receiptKey, rawReceipt),
      isTrue,
    );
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
    takeoverProofForTest: ({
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  group('Issue 172 & 171: D422 retained writer reclaim, consent renewal, update requirement', () {
    test(
      '(a) D422 completed + writer_superseded + policy/grant changed: startup stays 0 HTTP, takeover succeeds and updates capture origin',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        // Startup must keep D422 0-HTTP invariant while exposing writerSuperseded.
        final reqBefore = fx.requests.length;
        await gate.refreshNow();
        expect(fx.requests.length, reqBefore);
        expect(gate.writerSuperseded, isTrue);
        expect(gate.canEnter, isFalse);
        expect(await SharingWorkAdmission.read(fx.store), isNull);

        // User taps "이 휴대폰에서 다시 연결" -> prepareTakeoverTarget + requestTakeoverOutcome.
        final expected = await gate.prepareTakeoverTarget();
        expect(expected, isNotNull, reason: gate.notice);
        final outcome = await gate.requestTakeoverOutcome(expected: expected!);
        expect(outcome, TakeoverOutcome.succeeded, reason: gate.notice);
        expect(fx.registrations, 1);

        // Post-takeover: active writer on new grant, capture origin updated, admission open.
        expect(gate.canEnter, isTrue);
        expect(gate.writerSuperseded, isFalse);
        final ctx = (await fx.store.activeContext())!;
        expect(ctx['connection_id'], _newConnection);
        expect(ctx['writer_epoch'], 7);
        expect(ctx['consent_grant_id'], _newGrant);
        expect(ctx['policy_version'], _newPolicy);

        final origin =
            jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                as Map;
        expect(origin['grant_id'], _newGrant);
        expect(origin['connection_id'], _newConnection);
        expect(origin['writer_epoch'], 7);
        expect(origin['revocation_revision'], 0);

        expect(
          await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
          isTrue,
        );
        expect(await SharingWorkAdmission.read(fx.store), isNotNull);
        expect(
          await SharingWorkAdmission.read(fx.store, foreground: true),
          isNotNull,
        );

        // Subsequent normal refresh sends /status and stays open.
        final afterTakeoverReq = fx.requests.length;
        final coldGate = fx.makeGate();
        addTearDown(coldGate.dispose);
        expect((await coldGate.refreshNow()).canEnter, isTrue);
        expect(
          fx.requests.skip(afterTakeoverReq),
          contains('/functions/v1/community-account/status'),
        );
      },
    );

    test(
      '(a2) D422 + writer_superseded when no phone consented yet: prepareTakeoverTarget reports consent_outdated and prepareRetainedWriterRecovery unblocks setup',
      () async {
        final fx = _D422PolicyFixture()
          ..consentState = 'outdated'
          ..consentGrant = _oldGrant
          ..consentPolicy = _oldPolicy
          ..consentPolicyHash = _oldPolicyHash;
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();

        // Tapping reconnect before anyone consents must show consent_outdated,
        // NOT open a doomed dialog that fails with scopeChanged.
        expect(await gate.prepareTakeoverTarget(), isNull);
        expect(gate.notice, serverErrorMessage('consent_outdated'));

        // Map -> SharingSetupScreen checks prepareRetainedWriterRecovery() instead
        // of getting trapped in continuePendingReconfirmation() -> pending.
        expect(await gate.prepareRetainedWriterRecovery(), isTrue);
        expect(gate.writerSuperseded, isTrue);

        // Once user consents to the new policy, takeover succeeds cleanly.
        fx
          ..consentState = 'active'
          ..consentGrant = _newGrant
          ..consentPolicy = _newPolicy
          ..consentPolicyHash = _newPolicyHash;
        final target = await gate.prepareTakeoverTarget();
        expect(target, isNotNull, reason: gate.notice);
        expect(
          await gate.requestTakeoverOutcome(expected: target!),
          TakeoverOutcome.succeeded,
        );
      },
    );

    test(
      '(b) Active D422 phone (not superseded) paused by gate:consent_required recovers after re-consent on same connection',
      () async {
        final fx = _D422PolicyFixture()
          ..otherDeviceActive = false
          ..activeConnection = _oldConnection
          ..activeEpoch = 5;
        await fx.setUp(
          inactiveReason: 'gate:consent_required',
          explicitDenial: 'consent_required',
          prefsSuperseded: false,
        );
        addTearDown(fx.tearDown);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        // Startup keeps 0-HTTP D422 hold and surfaces consent_required (not writerSuperseded).
        final reqBefore = fx.requests.length;
        final initial = await gate.refreshNow();
        expect(fx.requests.length, reqBefore);
        expect(initial.state, 'consent_required');
        expect(initial.canEnter, isFalse);
        expect(gate.writerSuperseded, isFalse);
        expect(
          await readRetainedWriterReconnect(fx.store, fx.record, auth: fx.auth),
          isNull,
        );
        expect(
          await readRetainedConsentRenewal(fx.store, fx.record, auth: fx.auth),
          isNotNull,
        );

        // Setup screen recovery helper recognizes renewal without setting writerSuperseded.
        expect(await gate.prepareRetainedWriterRecovery(), isTrue);
        expect(gate.writerSuperseded, isFalse);

        // After user re-consents (server now serves active newGrant on same connection):
        expect(await gate.refreshForSharingStart(), isTrue);
        expect(gate.canEnter, isTrue);

        final ctx = (await fx.store.activeContext())!;
        expect(ctx['connection_id'], _oldConnection);
        expect(ctx['writer_epoch'], 5);
        expect(ctx['consent_grant_id'], _newGrant);
        expect(ctx['policy_version'], _newPolicy);

        final origin =
            jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                as Map;
        expect(origin['grant_id'], _newGrant);

        expect(
          await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
          isTrue,
        );
        expect(await SharingWorkAdmission.read(fx.store), isNotNull);
      },
    );

    test(
      '(c) Issue 171: retainedWriter stays 0 HTTP on startup, locks UpdateRequirement on interactive status 200, and preserves writer_superseded after app update',
      () async {
        final fx = _D422PolicyFixture()..minMobileVersion = '2.7.22';
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        UpdateRequirement.versionForTest = '2.7.19';
        CommunityAccountClient.versionForTest = '2.7.19';
        UpdateRequirement.current.value = UpdateRequirement.unlocked;

        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        // Startup remains 0 HTTP (D422 invariant).
        final reqBefore = fx.requests.length;
        await gate.refreshNow();
        expect(fx.requests.length, reqBefore);
        expect(UpdateRequirement.isLocked, isFalse);

        // User taps reconnect -> interactive status 200 applies UpdateRequirement lock.
        expect(await gate.prepareTakeoverTarget(), isNull);
        expect(UpdateRequirement.isLocked, isTrue);
        expect(UpdateRequirement.current.value.minVersion, '2.7.22');
        expect(gate.state.state, 'update_required');

        // The durable context keeps writer_superseded because it is already
        // inactive: `_applyUpdateRequirementFromStatus` only calls
        // `_deactivate('update_required')` when `activeContext()` is non-null,
        // so the `!_reconfirmationPending` branch never applies to this row.
        expect(
          (await fx.store.context())?['inactive_reason'],
          'gate:writer_superseded',
        );
        expect(
          await fx.store.meta('access_explicit_denial_v1'),
          'writer_superseded',
        );

        // Simulate app update to 2.7.24: lock clears and retainedWriter reconnect still works!
        UpdateRequirement.versionForTest = '2.7.24';
        CommunityAccountClient.versionForTest = '2.7.24';
        expect((await UpdateRequirement.load()).locked, isFalse);
        expect(
          await readRetainedWriterReconnect(fx.store, fx.record, auth: fx.auth),
          isNotNull,
        );
        final updatedGate = fx.makeGate();
        addTearDown(updatedGate.dispose);
        await updatedGate.refreshNow();
        expect(updatedGate.writerSuperseded, isTrue);
        final target = await updatedGate.prepareTakeoverTarget();
        expect(target, isNotNull, reason: updatedGate.notice);
        expect(
          await updatedGate.requestTakeoverOutcome(expected: target!),
          TakeoverOutcome.succeeded,
        );
      },
    );

    test(
      '(c2) Issue 171: ReconfirmationStatusReader applies UpdateRequirement lock on 200 status with client_requirement',
      () async {
        final fx = _D422PolicyFixture()
          ..otherDeviceActive = false
          ..minMobileVersion = '2.7.22';
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        UpdateRequirement.versionForTest = '2.7.19';
        CommunityAccountClient.versionForTest = '2.7.19';
        UpdateRequirement.current.value = UpdateRequirement.unlocked;

        final reader = ReconfirmationStatusReader(
          origin: _origin,
          publicKey: 'fixture',
          client: fx.httpClient,
        );
        await expectLater(
          reader.read(
            bearer: 'token',
            binding: (
              owner: _owner,
              dataset: _dataset,
              connection: _oldConnection,
              grant: _newGrant,
              epoch: 5,
              sourceApp: 'safetyreport-mobile',
              sourceMode: 'standalone',
              policy: _newPolicy,
              policyHash: _newPolicyHash,
            ),
            current: () async => true,
          ),
          throwsA(
            isA<ReconfirmationStatusRejected>().having(
              (e) => e.reason,
              'reason',
              ReconfirmationStatusFailure.unavailable,
            ),
          ),
        );
        expect(UpdateRequirement.isLocked, isTrue);
        expect(UpdateRequirement.current.value.minVersion, '2.7.22');
      },
    );

    testWidgets(
      '(c3) Issue 171: SharingSetupScreen status 200 applies UpdateRequirement lock',
      (tester) async {
        final fx = _D422PolicyFixture()..minMobileVersion = '2.7.22';
        await tester.runAsync(
          () => fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: 'writer_superseded',
            prefsSuperseded: true,
          ),
        );
        addTearDown(() => tester.runAsync(fx.tearDown));

        UpdateRequirement.versionForTest = '2.7.19';
        CommunityAccountClient.versionForTest = '2.7.19';
        UpdateRequirement.current.value = UpdateRequirement.unlocked;

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final client = CommunityAccountClient(
          supabaseUrl: _origin,
          publishableKey: 'fixture',
          client: fx.httpClient,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: SharingSetupScreen(
              auth: fx.auth,
              gate: gate,
              accountClient: client,
              store: fx.store,
              dbOwner: () async => _member,
              officialUsername: _user,
              localDatasetId: () async => _local,
              openNormalSharing: true,
            ),
          ),
        );
        await tester.runAsync(() async {
          for (var i = 0; i < 60 && !UpdateRequirement.isLocked; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        });
        await tester.pump();
        expect(UpdateRequirement.isLocked, isTrue);
        expect(UpdateRequirement.current.value.minVersion, '2.7.22');
      },
    );

    testWidgets(
      '(a3) Issue 172: SharingSetupScreen (Map flow) on D422 + writer_superseded + policy changed proceeds to takeover dialog instead of pending trap',
      (tester) async {
        final fx = _D422PolicyFixture();
        await tester.runAsync(
          () => fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: 'writer_superseded',
            prefsSuperseded: true,
          ),
        );
        addTearDown(() => tester.runAsync(fx.tearDown));

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await tester.runAsync(() => gate.refreshNow());
        final client = CommunityAccountClient(
          supabaseUrl: _origin,
          publishableKey: 'fixture',
          client: fx.httpClient,
        );
        ShareUploadScope? startedScope;
        await tester.pumpWidget(
          MaterialApp(
            home: SharingSetupScreen(
              auth: fx.auth,
              gate: gate,
              accountClient: client,
              store: fx.store,
              dbOwner: () async => _member,
              officialUsername: _user,
              localDatasetId: () async => _local,
              starter: (scope, {required reason}) async {
                startedScope = scope;
                return ShareUploadProgress(
                  scope: scope,
                  phase: ShareUploadPhase.complete,
                  checkedReports: 1,
                  completedReports: 1,
                  pendingReports: 0,
                  collectionComplete: true,
                  updatedAt: DateTime.now().toUtc(),
                );
              },
            ),
          ),
        );
        // Wait for binding-check + status (existing consent verified & enabled).
        final startBtn = find.byKey(const Key('sharingRecoveryConfirm'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (startBtn.evaluate().isNotEmpty &&
              tester.widget<FilledButton>(startBtn).onPressed != null) {
            break;
          }
        }

        // Tap the primary confirm/start button (existing consent already verified).
        expect(startBtn, findsOneWidget);
        expect(tester.widget<FilledButton>(startBtn).onPressed, isNotNull);
        await tester.tap(startBtn);
        // Wait for the takeover confirmation dialog (NOT ReconfirmationOutcome.pending!).
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('이 휴대폰으로 공유를 옮길까요?').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.text('전에 시작한 계정 변경을 먼저 마쳐 주세요.'), findsNothing);
        expect(find.text('이 휴대폰으로 공유를 옮길까요?'), findsOneWidget);

        // Advance dialog entrance animation so button is hit-testable, then confirm.
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '옮기기'));
        await tester.pumpAndSettle();
        for (var i = 0; i < 400 && startedScope == null; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)),
          );
          await tester.pump();
        }
        expect(startedScope?.consentGrantId, _newGrant);
        expect(gate.canEnter, isTrue);
        expect(gate.writerSuperseded, isFalse);
        expect(fx.registrations, 1);
      },
    );

    test(
      '(m12) D422 retained writer with a consent withdrawal record for the current grant is rejected before the server takeover request',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        // The device completed D422 before the policy changed, was superseded,
        // and the account has a recorded withdrawal for the grant the server
        // now offers. Local renewal must not bypass that withdrawal.
        final history = ConsentHistory(fx.store);
        await history.event(
          _fp,
          'consent_required',
          'remote-reset',
          grant: _newGrant,
          localRevoke: true,
        );
        expect(await history.uploadBlocked(_fp, _newGrant), isTrue);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();
        expect(gate.writerSuperseded, isTrue);

        final expected = await gate.prepareTakeoverTarget();
        expect(expected, isNotNull, reason: gate.notice);
        expect(
          await gate.requestTakeoverOutcome(expected: expected!),
          TakeoverOutcome.scopeChanged,
        );
        // The server takeover request is never sent.
        expect(fx.registrations, 0);
        expect(
          fx.requests.where(
            (path) => path == '/functions/v1/community-account/connections',
          ),
          isEmpty,
        );
      },
    );

    test(
      '(m8) D422 record fingerprint that differs from the live session fingerprint is rejected before the server takeover request',
      () async {
        final fx = _D422PolicyFixture()..recordFingerprint = 'd' * 32;
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        // Only the sealed record's fingerprint differs. The live session and
        // the server status still match, so this exercises the record-vs-session
        // comparison alone.
        expect(await fx.auth.sessionFingerprint(), _fp);
        expect(fx.recordFingerprint, isNot(_fp));

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();
        expect(gate.writerSuperseded, isTrue);

        final expected = await gate.prepareTakeoverTarget();
        expect(expected, isNotNull, reason: gate.notice);
        expect(
          await gate.requestTakeoverOutcome(expected: expected!),
          TakeoverOutcome.scopeChanged,
        );
        expect(fx.registrations, 0);
      },
    );

    test(
      'negative security guards: foreign account, foreign dataset, revocation, uncompleted D422, and capture origin tombstone remain strictly blocked',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();

        // 1. Server reports a different Kakao fingerprint -> scopeChanged, 0 registrations.
        fx.serverFingerprint = 'f' * 32;
        final targetWrongFp = await gate.prepareTakeoverTarget();
        expect(targetWrongFp, isNotNull);
        expect(
          await gate.requestTakeoverOutcome(expected: targetWrongFp!),
          TakeoverOutcome.scopeChanged,
        );
        expect(fx.registrations, 0);
        fx.serverFingerprint = _fp;

        // 2. Server reports a different official dataset -> scopeChanged, 0 registrations.
        fx.serverDataset = 'e' * 64;
        final targetWrongDs = await gate.prepareTakeoverTarget();
        expect(targetWrongDs, isNotNull);
        expect(
          await gate.requestTakeoverOutcome(expected: targetWrongDs!),
          TakeoverOutcome.scopeChanged,
        );
        expect(fx.registrations, 0);
        fx.serverDataset = _dataset;

        // 3. consent_revoked denial is NEVER admitted as retainedConsentRenewal.
        await fx.store.db.update('context', {
          'inactive_reason': 'gate:consent_revoked',
        });
        await fx.store.setMeta('access_explicit_denial_v1', 'consent_revoked');
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, false);
        expect(
          await readRetainedConsentRenewal(fx.store, fx.record, auth: fx.auth),
          isNull,
        );
        expect(await gate.prepareRetainedWriterRecovery(), isFalse);

        // 4. Uncompleted D422 authority row is strictly rejected.
        await fx.store.db.update('context', {
          'inactive_reason': 'gate:consent_required',
        });
        await fx.store.setMeta('access_explicit_denial_v1', 'consent_required');
        await fx.store.db.update('auth_authority', {
          'last_completed_op_id': '00000000-0000-4000-8000-000000000000',
        });
        expect(
          await readRetainedConsentRenewal(fx.store, fx.record, auth: fx.auth),
          isNull,
        );
        expect(await gate.prepareRetainedWriterRecovery(), isFalse);
      },
    );

    test(
      'recordLocalCaptureOrigin allowGrantAdvance advances same-owner knownGrant only, refuses default/tombstone/missing/foreign',
      () async {
        SharedPreferences.setMockInitialValues({});
        final dir = await Directory.systemTemp.createTemp('grant-advance-');
        final store = await CommunityStore.open(
          scopeRoot: '${dir.path}/scope',
          path: '${dir.path}/community.db',
          factory: databaseFactoryFfiNoIsolate,
        );
        addTearDown(() async {
          try {
            await CommunityStore.closeForTest('${dir.path}/community.db');
          } catch (_) {}
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        });

        await store.setMeta('local_dataset_id', _local);
        await store.setMeta('db_incarnation', _dbUuid);
        await store.db.delete('context');
        await store.db.insert('context', {
          'id': 1,
          'state': 'active',
          'dataset_key': _dataset,
          'contributor_fingerprint': _fp,
          'consent_grant_id': _newGrant,
          'connection_id': _newConnection,
          'writer_epoch': 7,
        });
        final binding = AccessBinding(
          owner: _fp,
          memberKey: _member,
          dataset: _dataset,
          local: _local,
          database: _dbUuid,
          login: _loginTag,
          configuration: 0,
          namespace: _namespace,
          context: (await store.context())!,
        );
        final evidence = AccessEvidence(
          store,
          await SharedPreferences.getInstance(),
        );
        final attempt = await evidence.begin();
        expect(
          await evidence.confirm(
            binding,
            attempt,
            DateTime.now(),
            uploadVerified: true,
            current: () async => true,
          ),
          isTrue,
        );
        final proof = CaptureOriginConfirmation(
          binding: binding,
          attempt: attempt,
          owner: _owner,
          current: () async => true,
        );

        // Missing previous origin -> refused when allowGrantAdvance: true.
        expect(
          await recordLocalCaptureOrigin(
            store: store,
            confirmation: proof,
            grantId: _newGrant,
            allowGrantAdvance: true,
          ),
          CaptureOriginRecordResult.refused,
        );

        // Revocation tombstone -> refused even when allowGrantAdvance: true.
        await bumpSharingRevocation(store: store);
        expect(
          await recordLocalCaptureOrigin(
            store: store,
            confirmation: proof,
            grantId: _newGrant,
            allowGrantAdvance: true,
          ),
          CaptureOriginRecordResult.refused,
        );

        // Foreign owner knownGrant -> refused.
        final foreignOrigin = {
          'grant_id': _oldGrant,
          'owner_id': '11111111-1111-4111-8111-111111111111',
          'dataset_key': _dataset,
          'local_dataset_id': _local,
          'db_incarnation': _dbUuid,
          'revocation_revision': 1,
          'contributor_fingerprint': _fp,
          'connection_id': _oldConnection,
          'writer_epoch': 5,
        };
        await store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode(foreignOrigin),
        );
        expect(
          await recordLocalCaptureOrigin(
            store: store,
            confirmation: proof,
            grantId: _newGrant,
            allowGrantAdvance: true,
          ),
          CaptureOriginRecordResult.refused,
        );

        // Same owner/dataset/local/db/fp knownGrant:
        final validOld = {
          ...foreignOrigin,
          'owner_id': _owner,
        };
        await store.setMeta(localCaptureOriginMetaKey, jsonEncode(validOld));
        // Default allowGrantAdvance: false MUST still refuse.
        expect(
          await recordLocalCaptureOrigin(
            store: store,
            confirmation: proof,
            grantId: _newGrant,
          ),
          CaptureOriginRecordResult.refused,
        );
        // Opt-in allowGrantAdvance: true succeeds and preserves revocation_revision.
        expect(
          await recordLocalCaptureOrigin(
            store: store,
            confirmation: proof,
            grantId: _newGrant,
            allowGrantAdvance: true,
          ),
          CaptureOriginRecordResult.inserted,
        );
        final updated =
            jsonDecode((await store.meta(localCaptureOriginMetaKey))!) as Map;
        expect(updated['grant_id'], _newGrant);
        expect(updated['revocation_revision'], 1);
        expect(updated['connection_id'], _newConnection);
        expect(updated['writer_epoch'], 7);
      },
    );

    test(
      'Issue 176: reclaimed D422 writer with retained original outbox/queue passes maintenanceAccess and recovers missing upload_verified while still blocking foreign queues',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);
        await fx.store.setMeta('access_denial_revision_v1', '1');
        final initPrefs = await SharedPreferences.getInstance();
        await initPrefs.setString(accessRevisionKey, '1');
        // Seed retained outbox (state='blocked') and pending v3_source_queue row
        // from the original D422 connection/grant before reclaim.
        const origEvent = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
        await fx.store.raiseRevisionFloor(2);
        await fx.store.db.insert('source_journal', {
          'event_id': origEvent,
          'project_namespace': _namespace,
          'local_dataset_id': _local,
          'contributor_fingerprint': _fp,
          'dataset_key': _dataset,
          'consent_grant_id': _oldGrant,
          'connection_id': _oldConnection,
          'writer_epoch': 5,
          'source_report_id': 'r-orig-1',
          'source_revision': 1,
          'event_type': 'status_correction',
          'captured_at': _at,
          'capture_trigger': 'fixture',
          'schema_version': 1,
          'parser_version': 'mobile-parser-13',
          'payload_json': '{}',
          'payload_sha256': 'a' * 64,
          'eligible': 1,
          'personal_save_state': 'saved',
        });
        await fx.store.db.insert('outbox', {
          'event_id': origEvent,
          'state': 'blocked',
          'enqueued_at': _at,
          'enqueued_trigger': 'fixture',
        });
        final oldContext = {
          'contributor_fingerprint': _fp,
          'dataset_key': _dataset,
          'consent_grant_id': _oldGrant,
          'connection_id': _oldConnection,
          'writer_epoch': 5,
          'policy_version': _oldPolicy,
          'consent_text_sha256': _oldPolicyHash,
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        };
        final origQueueScope = v3NormalQueueScope(
          namespace: _namespace,
          owner: _owner,
          local: _local,
          context: oldContext,
        );
        await V3SourceQueue(
          fx.store.db,
          origQueueScope,
          current: (_) async => true,
        ).initialize();
        await fx.store.db.insert('v3_source_queue', {
          'scope': origQueueScope,
          'item_id': 'orig-item-1',
          'source_id': 'r-orig-1',
          'identity': 'a' * 64,
          'source_state': 'present',
          'delivery': 'pending',
        });

        // Reclaim sharing on the new connection (_newConnection, epoch 7, _newGrant).
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();
        final target = await gate.prepareTakeoverTarget();
        expect(target, isNotNull);
        expect(
          await gate.requestTakeoverOutcome(expected: target!),
          TakeoverOutcome.succeeded,
        );
        expect(gate.canEnter, isTrue);

        // Configure MainProcessTransferEvidence + native ControlV2 status for PostBindReapproval.read.
        final canonicalPersonal = await CreationScopeRecord.canonicalizeOwnerDb(
          fx.personalPath,
        );
        MainProcessTransferEvidence.record(
          TransferIntakeOutcome(
            const NotTransferred('decisive_present'),
            evidence: TransferEvidence(
              sharedFiles: const {
                'databases/community.db': TransferRead.present,
              },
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
                fx.dbUuid,
                'read',
              ),
            ),
          ),
        );
        OwnershipBroker.resetEngineForTest();
        final controlNative = ControlV2TestNative()..boundDbUuid = fx.dbUuid;
        OwnershipBroker.engine.controlTransport(invoke: controlNative.invoke);
        final diagLines = <String>[];
        final prevSink = RuntimeDiagnostics.sink;
        RuntimeDiagnostics.sink = diagLines.add;
        addTearDown(() {
          RuntimeDiagnostics.sink = prevSink;
          MainProcessTransferEvidence.resetForTest();
          OwnershipBroker.resetEngineForTest();
        });

        Future<PostBindReapproval?> readMaintenance() => PostBindReapproval.read(
          store: fx.store,
          auth: fx.auth,
          record: fx.record,
          username: _user,
          personal: canonicalPersonal,
          reader: OwnerLegacyIntakeReader(
            personalDbPath: canonicalPersonal,
            authConfig: fx.config,
            documentsDir: fx.dir.path,
            accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
          ),
        );

        // (i) With valid AccessEvidence proof after reclaim: NO outbox_scope
        // mismatch; reaches maintenanceCurrentAccess=maintenance_match -> null.
        diagLines.clear();
        expect(await readMaintenance(), isNull);
        expect(
          diagLines.where((l) => l.contains('"reason":"outbox_scope"')),
          isEmpty,
        );
        expect(
          diagLines.where(
            (l) =>
                l.contains('"phase":"maintenanceCurrentAccess"') &&
                l.contains('"code":"maintenance_match"'),
          ),
          hasLength(1),
          reason: 'diagLines:\n${diagLines.join('\n')}',
        );

        // (i-b) Boundary probes for the widened recovered-queue predicate.
        // Each row is inserted on its own, read once and removed again, so a
        // rejected row can never mask an accepted one. `source_revision` is
        // kept unique and the revision floor is raised before every insert.
        const thirdConnection = '70000000-0000-4000-8000-000000000013';
        const strangerGrant = '00000000-0000-4000-8000-0000000000ff';
        const foreignLocalDataset = '99999999-9999-4999-8999-999999999999';
        var probeRevision = 100;
        Future<void> insertProbe({
          required String eventId,
          String localDatasetId = _local,
          String? fingerprint,
          String? datasetKey,
          String connectionId = _newConnection,
          int epoch = 7,
          String grantId = _newGrant,
          String state = 'blocked',
          String? journalBlockedReason,
          String? lastErrorCode,
        }) async {
          await fx.store.raiseRevisionFloor(probeRevision);
          await fx.store.db.insert('source_journal', {
            'event_id': eventId,
            'project_namespace': _namespace,
            'local_dataset_id': localDatasetId,
            'contributor_fingerprint': fingerprint ?? _fp,
            'dataset_key': datasetKey ?? _dataset,
            'consent_grant_id': grantId,
            'connection_id': connectionId,
            'writer_epoch': epoch,
            'source_report_id': 'r-probe-$eventId',
            'source_revision': probeRevision,
            'event_type': 'status_correction',
            'captured_at': _at,
            'capture_trigger': 'fixture',
            'schema_version': 1,
            'parser_version': 'mobile-parser-13',
            'payload_json': '{}',
            'payload_sha256': 'b' * 64,
            'eligible': 1,
            'personal_save_state': 'saved',
            'blocked_reason': ?journalBlockedReason,
          });
          probeRevision++;
          await fx.store.db.insert('outbox', {
            'event_id': eventId,
            'state': state,
            'enqueued_at': _at,
            'enqueued_trigger': 'fixture',
            'last_error_code': ?lastErrorCode,
          });
        }

        Future<void> removeProbe(String eventId) async {
          await fx.store.db.delete(
            'outbox',
            where: 'event_id=?',
            whereArgs: [eventId],
          );
          await fx.store.db.delete(
            'source_journal',
            where: 'event_id=?',
            whereArgs: [eventId],
          );
        }

        Iterable<String> outboxScopes() =>
            diagLines.where((l) => l.contains('"reason":"outbox_scope"'));

        Future<void> expectForeignOutbox(String eventId) async {
          diagLines.clear();
          expect(await readMaintenance(), isNull, reason: eventId);
          expect(
            outboxScopes(),
            hasLength(1),
            reason: '$eventId\n${diagLines.join('\n')}',
          );
          await removeProbe(eventId);
        }

        Future<void> expectMaintenanceMatch(String eventId) async {
          diagLines.clear();
          expect(await readMaintenance(), isNull, reason: eventId);
          expect(
            outboxScopes(),
            isEmpty,
            reason: '$eventId\n${diagLines.join('\n')}',
          );
          expect(
            diagLines.where(
              (l) =>
                  l.contains('"phase":"maintenanceCurrentAccess"') &&
                  l.contains('"code":"maintenance_match"'),
            ),
            hasLength(1),
            reason: '$eventId\n${diagLines.join('\n')}',
          );
          await removeProbe(eventId);
        }

        // Rows that must stay rejected: a newer epoch than the live writer, an
        // epoch between the two writers with an unrelated grant, another
        // dataset key, another contributor fingerprint, an unknown local
        // dataset id (even when the row looks selectable) and an epoch older
        // than the original writer.
        await insertProbe(eventId: 'probe-newer-epoch', epoch: 8);
        await expectForeignOutbox('probe-newer-epoch');
        await insertProbe(
          eventId: 'probe-between-stranger-grant',
          connectionId: thirdConnection,
          epoch: 6,
          grantId: strangerGrant,
        );
        await expectForeignOutbox('probe-between-stranger-grant');
        await insertProbe(
          eventId: 'probe-other-dataset-key',
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          datasetKey: 'd' * 64,
        );
        await expectForeignOutbox('probe-other-dataset-key');
        await insertProbe(
          eventId: 'probe-other-fingerprint',
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          fingerprint: normalContributor(
            '11111111-1111-4111-8111-111111111111',
          ),
        );
        await expectForeignOutbox('probe-other-fingerprint');
        await insertProbe(
          eventId: 'probe-other-local-dataset',
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          localDatasetId: foreignLocalDataset,
        );
        await expectForeignOutbox('probe-other-local-dataset');
        // Unknown ids stay foreign whatever the outbox state is; a pending
        // row here is otherwise exactly what the legacy uploader would pick.
        await insertProbe(
          eventId: 'probe-unknown-local-dataset-pending',
          localDatasetId: foreignLocalDataset,
          state: 'pending',
        );
        await expectForeignOutbox('probe-unknown-local-dataset-pending');
        await insertProbe(
          eventId: 'probe-earlier-epoch',
          connectionId: _oldConnection,
          epoch: 4,
          grantId: _oldGrant,
        );
        await expectForeignOutbox('probe-earlier-epoch');

        // Rows that must pass: the live writer, the original writer, and an
        // epoch between the two that still carries one of their grants.
        await insertProbe(eventId: 'probe-current-writer');
        await expectMaintenanceMatch('probe-current-writer');
        await insertProbe(
          eventId: 'probe-between-current-grant',
          connectionId: thirdConnection,
          epoch: 6,
        );
        await expectMaintenanceMatch('probe-between-current-grant');
        await insertProbe(
          eventId: 'probe-between-original-grant',
          connectionId: thirdConnection,
          epoch: 6,
          grantId: _oldGrant,
        );
        await expectMaintenanceMatch('probe-between-original-grant');
        await insertProbe(
          eventId: 'probe-original-writer',
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
        );
        await expectMaintenanceMatch('probe-original-writer');

        // A pending row from an earlier writer is unsent work: plain
        // maintenance has to stay closed until it is dead-lettered or
        // superseded (d370 host test). The same rows blocked pass above.
        for (final state in legacyUploadLiveStates) {
          await insertProbe(
            eventId: 'probe-original-writer-$state',
            connectionId: _oldConnection,
            epoch: 5,
            grantId: _oldGrant,
            state: state,
          );
          await expectForeignOutbox('probe-original-writer-$state');
        }
        await insertProbe(
          eventId: 'probe-between-writer-pending',
          connectionId: thirdConnection,
          epoch: 6,
          state: 'pending',
        );
        await expectForeignOutbox('probe-between-writer-pending');
        // The live writer's own pending row is its queue, not an earlier
        // writer's work, so it does not close maintenance.
        await insertProbe(
          eventId: 'probe-current-writer-pending',
          state: 'pending',
        );
        await expectMaintenanceMatch('probe-current-writer-pending');

        // (ii) If AccessEvidence loses upload_verified (needs maintenance
        // recovery), PostBindReapproval.read returns a valid maintenance candidate.
        final prefs = await SharedPreferences.getInstance();
        final proofRaw = prefs.getString(processingIdentityKey)!;
        final unverifiedProof = Map<String, Object?>.from(
          jsonDecode(proofRaw) as Map,
        )..['upload_verified'] = false;
        await prefs.setString(
          processingIdentityKey,
          jsonEncode(unverifiedProof),
        );
        diagLines.clear();
        final candidate = await readMaintenance();
        expect(candidate, isNotNull);
        expect(candidate!.kind, PostBindReapprovalKind.maintenance);
        expect(
          diagLines.where((l) => l.contains('"reason":"outbox_scope"')),
          isEmpty,
        );

        // (iii) Negative security guard: a foreign v3_source_queue row MUST
        // still be rejected with outbox_scope.
        await fx.store.db.insert('v3_source_queue', {
          'scope': 'v2:${'f' * 64}',
          'item_id': 'foreign-item-1',
          'source_id': 'r-foreign-1',
          'identity': 'f' * 64,
          'source_state': 'present',
          'delivery': 'pending',
        });
        diagLines.clear();
        expect(await readMaintenance(), isNull);
        expect(
          diagLines.where((l) => l.contains('"reason":"outbox_scope"')),
          hasLength(1),
        );

        // (iv) A non-dead_letter outbox row retained under a rotated-away
        // local dataset must not close maintenance when the live writer could
        // not pick it and the app would not release it later.
        // `CommunityStore.rotateDataset` keeps the previous journal/outbox rows
        // (community_store.dart:764-798); the official account change marks
        // them blocked (server_completed.dart:328-341) and changes only the
        // official dataset_key (the community owner/fingerprint stay). The
        // recovered predicate ignores retired local datasets
        // (meta.dataset_history) while the row is neither selectable by the
        // legacy uploader nor revivable by ClientNotice._releaseRows. Those
        // definitions are shared constants (community_uploader.dart,
        // client_notice.dart), so they cannot drift apart. A different
        // dataset_key is ignored only while the row is neither pickable nor
        // revivable; a pickable/revivable row with a different dataset_key
        // stays foreign because legacy selection ignores dataset_key.
        await fx.store.db.delete(
          'v3_source_queue',
          where: 'item_id=?',
          whereArgs: ['foreign-item-1'],
        );
        const retiredLocal = '99999999-9999-4999-8999-999999999998';
        // `rotateDataset` records the previous local_dataset_id here and keeps
        // that dataset's journal/outbox rows (community_store.dart:764-798).
        final originalHistory = await fx.store.meta('dataset_history');
        addTearDown(() async {
          await fx.store.setMeta('dataset_history', originalHistory ?? '[]');
        });
        final history = jsonDecode(originalHistory ?? '[]') as List;
        history.add({
          'dataset_id': retiredLocal,
          'reason': 'restore',
          'rotated_at': _at,
        });
        await fx.store.setMeta('dataset_history', jsonEncode(history));
        Future<void> expectMaintenanceCandidate(String label) async {
          diagLines.clear();
          final pending = await readMaintenance();
          expect(pending, isNotNull, reason: label);
          expect(pending!.kind, PostBindReapprovalKind.maintenance);
          expect(
            outboxScopes(),
            isEmpty,
            reason: '$label\n${diagLines.join('\n')}',
          );
        }

        Future<void> expectForeignAfterRecovery(String label) async {
          diagLines.clear();
          expect(await readMaintenance(), isNull, reason: label);
          expect(
            outboxScopes(),
            hasLength(1),
            reason: '$label\n${diagLines.join('\n')}',
          );
        }

        await insertProbe(
          eventId: 'retired-blocked-old-connection',
          localDatasetId: retiredLocal,
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          journalBlockedReason: 'deleted_by_user',
          lastErrorCode: 'deleted_by_user',
        );
        await expectMaintenanceCandidate('retired blocked row');
        await removeProbe('retired-blocked-old-connection');

        // A retired id still has to belong to this account (namespace and
        // contributor fingerprint): rows attributed to another contributor
        // stay foreign whatever their dataset_key is.
        await insertProbe(
          eventId: 'retired-other-fingerprint',
          localDatasetId: retiredLocal,
          fingerprint: normalContributor(
            '11111111-1111-4111-8111-111111111111',
          ),
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          journalBlockedReason: 'deleted_by_user',
        );
        await expectForeignAfterRecovery('retired other fingerprint');
        await removeProbe('retired-other-fingerprint');

        // ① 공식 계정 변경: community 계정(fingerprint·namespace)은 그대로이고
        // 공식 계정 dataset_key만 바뀐다. 실제 차단 경로
        // (applyPreviousOfficialAccountDeletionIn → server_completed.dart:328-341)로
        // 옛 dataset_key 행을 blocked/deleted_by_user로 만든다.
        // rotateDataset의 meta 회전은 이 시험의 reconfirmation receipt(효과
        // dataset=현재 id)와 충돌하므로, 같은 모양의 dataset_history 항목은
        // 위에서 이미 적었다.
        final oldAccountDataset = 'e' * 64;
        await insertProbe(
          eventId: 'account-change-old-dataset',
          localDatasetId: retiredLocal,
          datasetKey: oldAccountDataset,
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
          state: 'pending',
        );
        await fx.store.transaction((tx) async {
          await applyPreviousOfficialAccountDeletionIn(
            tx,
            project: _namespace,
            ownerFingerprint: _fp,
            localDataset: retiredLocal,
            previousDatasets: {oldAccountDataset},
          );
        });
        final blockedOld = await fx.store.db.query(
          'outbox',
          where: 'event_id=?',
          whereArgs: ['account-change-old-dataset'],
        );
        expect(blockedOld.single['state'], 'blocked');
        expect(blockedOld.single['last_error_code'], 'deleted_by_user');
        await expectMaintenanceCandidate('account change old dataset');
        await removeProbe('account-change-old-dataset');

        // ③ 물러난 id·다른 dataset_key라도 지금 writer가 고를 수 있으면(pending,
        // 현재 연결·grant) 거절한다. legacy는 dataset_key를 보지 않는다.
        await insertProbe(
          eventId: 'retired-other-dataset-pickable',
          localDatasetId: retiredLocal,
          datasetKey: 'd' * 64,
          state: 'pending',
        );
        await expectForeignAfterRecovery('retired other dataset pickable');
        await removeProbe('retired-other-dataset-pickable');

        // 1-가: 426으로 막힌 행은 판정 시점에 blocked여도, 표식이 풀리면
        // ClientNotice._releaseRows가 pending으로 되살려 지금 writer가 고른다.
        // 그래서 되살림 대상도 「고를 수 있음」으로 보고 튜플로 판정한다.
        await insertProbe(
          eventId: 'retired-client-upgrade',
          localDatasetId: retiredLocal,
          state: 'blocked',
          epoch: 4,
          journalBlockedReason: clientUpgradeJournalBlockedReason,
          lastErrorCode: clientUpgradeOutboxErrorCode,
        );
        await expectForeignAfterRecovery('retired client upgrade row');
        // 실제 되살림 API 뒤에는 legacy 선택 조건에 걸린다. 두 정의가
        // 어긋나면 이 단언이 떨어진다(같은 상수로 확인).
        await ClientNotice.save(
          fx.store,
          null,
          authoritative: false,
          clearUpgrade: true,
        );
        final legacySelectable = await fx.store.db.rawQuery(
          'SELECT 1 FROM outbox o JOIN source_journal j ON j.event_id=o.event_id'
          ' WHERE o.state IN ${legacyUploadStatesIn(legacyUploadLiveStates)}'
          '$legacyUploadScopeFilter AND o.event_id=?',
          [
            _namespace,
            _fp,
            _newConnection,
            _newGrant,
            'retired-client-upgrade',
          ],
        );
        expect(legacySelectable, hasLength(1));
        // 표식이 풀린 뒤에는 같은 행이 실제로 튜플 판정에 걸린다(이미 승인된 뒤).
        await expectForeignAfterRecovery('released client upgrade row');
        await removeProbe('retired-client-upgrade');

        // ② 계정 변경으로 dataset_key가 다른 물러난 행이 되살림 대상이면
        // 반드시 거절한다.
        await insertProbe(
          eventId: 'account-change-revivable',
          localDatasetId: retiredLocal,
          datasetKey: oldAccountDataset,
          state: 'blocked',
          epoch: 4,
          journalBlockedReason: clientUpgradeJournalBlockedReason,
          lastErrorCode: clientUpgradeOutboxErrorCode,
        );
        await expectForeignAfterRecovery('account change revivable row');
        await removeProbe('account-change-revivable');

        // A pending retired row that the live writer can still pick (same
        // connection/grant, no blocked reason) is a live queue row: it is
        // judged by the same tuples, so an old epoch still closes.
        await insertProbe(
          eventId: 'retired-pending-old-epoch',
          localDatasetId: retiredLocal,
          state: 'pending',
          epoch: 4,
        );
        await expectForeignAfterRecovery('retired pickable old epoch');
        await removeProbe('retired-pending-old-epoch');
        // The same pickable row at the live epoch passes the tuple check.
        await insertProbe(
          eventId: 'retired-pending-live-epoch',
          localDatasetId: retiredLocal,
          state: 'pending',
        );
        await expectMaintenanceCandidate('retired pickable live epoch');
        await removeProbe('retired-pending-live-epoch');

        // The maintenance judgment shares the legacy selection definition:
        // every state `_sendableCount` counts, with the live connection/grant,
        // is judged by the tuples (an old epoch closes); a state outside that
        // set is ignored even when the rest matches.
        expect(legacyUploadLiveStates, {
          'pending',
          'retry_wait',
          'in_flight',
          'auth_required',
        });
        expect(legacyUploadPickStates, {
          'pending',
          'retry_wait',
          'auth_required',
        });
        await insertProbe(
          eventId: 'retired-pending-old-connection',
          localDatasetId: retiredLocal,
          state: 'pending',
          connectionId: _oldConnection,
          epoch: 5,
          grantId: _oldGrant,
        );
        await expectMaintenanceCandidate('retired pending old connection');
        await removeProbe('retired-pending-old-connection');
        for (final state in legacyUploadLiveStates) {
          await insertProbe(
            eventId: 'retired-state-$state',
            localDatasetId: retiredLocal,
            state: state,
            epoch: 4,
          );
          await expectForeignAfterRecovery('retired state $state');
          await removeProbe('retired-state-$state');
        }

        // Unreadable / malformed dataset_history must not widen the ignore
        // set (fail-closed): the retired row stays foreign.
        final datasetHistory = await fx.store.meta('dataset_history');
        addTearDown(() async {
          await fx.store.setMeta('dataset_history', datasetHistory ?? '[]');
        });
        for (final broken in ['not-json', '{"dataset_id":"$retiredLocal"}']) {
          await fx.store.setMeta('dataset_history', broken);
          await insertProbe(
            eventId: 'retired-history-broken',
            localDatasetId: retiredLocal,
            connectionId: _oldConnection,
            epoch: 5,
            grantId: _oldGrant,
            journalBlockedReason: 'deleted_by_user',
          );
          await expectForeignAfterRecovery('broken history: $broken');
          await removeProbe('retired-history-broken');
        }
        await fx.store.setMeta('dataset_history', datasetHistory ?? '[]');

        // The v3 queue has the same shape. The v3 sender drains only its own
        // `scope=?` (normal_due.dart:22,161; source_queue.dart:662-689) and
        // the legacy→v3 handoff copies only the live local_dataset_id
        // (legacy_outbox.dart:1204-1208), so a pending row kept in a retired
        // dataset's scope can never be sent. Both known writer scopes are
        // excluded.
        final liveContext = <String, Object?>{
          'dataset_key': _dataset,
          'consent_grant_id': _newGrant,
          'connection_id': _newConnection,
          'writer_epoch': 7,
        };
        for (final entry in {
          'retired-v3-live-context': liveContext,
          'retired-v3-original-context': oldContext,
        }.entries) {
          await fx.store.db.insert('v3_source_queue', {
            'scope': v3NormalQueueScope(
              namespace: _namespace,
              owner: _owner,
              local: retiredLocal,
              context: entry.value,
            ),
            'item_id': entry.key,
            'source_id': 'r-${entry.key}',
            'identity': 'e' * 64,
            'source_state': 'present',
            'delivery': 'pending',
          });
        }
        await expectMaintenanceCandidate('v3 retired scopes');

        // 고칠 것 2: 일반 maintenance는 capture-link witness를 끈다. linked
        // outbox가 dead_letter라 legacy 절반은 닫지 못하고, 앞선 writer
        // (사이 epoch 6)의 v3 항목만 pending·증인 유효인 상태에서도 닫혀야
        // 한다. d370 repeated takeover와 같은 모양이다.
        const intermediateConnection = '70000000-0000-4000-8000-000000000016';
        const witnessEvent = 'probe-witness-journal';
        const witnessItem = 'probe-witness-item';
        await insertProbe(eventId: witnessEvent, state: 'dead_letter');
        final intermediateContext = <String, Object?>{
          'contributor_fingerprint': _fp,
          'dataset_key': _dataset,
          'consent_grant_id': _newGrant,
          'connection_id': intermediateConnection,
          'writer_epoch': 6,
        };
        final intermediateScope = v3NormalQueueScope(
          namespace: _namespace,
          owner: _owner,
          local: _local,
          context: intermediateContext,
        );
        final witnessKey = 'capture_link:$intermediateScope:$witnessEvent';
        final stateScope = v3StateScope(
          owner: _owner,
          dataset: _dataset,
          local: _local,
        );
        final v3State = SqlV3State(fx.store.db, stateScope);
        await v3State.initialize();
        await v3State.write(witnessKey, {
          'scope': normalObligationScope(
            ShareUploadScope(
              projectNamespace: _namespace,
              ownerId: _owner,
              datasetKey: _dataset,
              localDatasetId: _local,
              consentGrantId: _newGrant,
            ),
          ),
          'queue_item_id': witnessItem,
        });
        await fx.store.db.insert('v3_source_queue', {
          'scope': intermediateScope,
          'item_id': witnessItem,
          'source_id': 'r-probe-$witnessEvent',
          'identity': 'f' * 64,
          'source_state': 'present',
          'delivery': 'pending',
        });
        await expectForeignAfterRecovery('plain maintenance drops the witness');
        await fx.store.db.delete(
          'v3_source_queue',
          where: 'item_id=?',
          whereArgs: [witnessItem],
        );
        await v3State.remove(witnessKey);
        await removeProbe(witnessEvent);
      },
    );

    test(
      'Issue 171 remainder: SoftReset status 200 applies UpdateRequirement lock without blocking withdrawal',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: 'writer_superseded',
          prefsSuperseded: true,
        );
        addTearDown(fx.tearDown);
        UpdateRequirement.versionForTest = '2.7.20';
        CommunityAccountClient.versionForTest = '2.7.20';
        fx.minMobileVersion = '2.7.24';
        fx.consentState = 'revoked';

        // Seed revoke_pending with grant_id == null so CommunityReset.attempt
        // must query /status (200) before completing local withdrawal.
        await fx.store.setMeta(
          'revoke_pending',
          jsonEncode({
            'account': _fp,
            'grant_id': null,
            'requested_at': _at,
            'session_connected_at': '2026-11-01T00:00:00.000Z',
            'keep_session': true,
          }),
        );
        final client = CommunityAccountClient(
          supabaseUrl: _origin,
          publishableKey: 'fixture',
          client: fx.httpClient,
        );
        expect(UpdateRequirement.isLocked, isFalse);
        final completed = await CommunityReset.attempt(
          fx.store,
          auth: fx.auth,
          client: client,
          force: true,
        );
        // UpdateRequirement lock MUST be applied from the 200 status response,
        // AND withdrawal MUST still finish cleanly.
        expect(UpdateRequirement.isLocked, isTrue);
        expect(UpdateRequirement.current.value.minVersion, '2.7.24');
        expect(completed, isTrue);
        expect(await fx.store.meta('revoke_pending'), isNull);
      },
    );
  });
}
