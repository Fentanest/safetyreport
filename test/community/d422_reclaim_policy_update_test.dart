import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/pending_account_change.dart';
import 'package:safetyreport/community/auth/same_account_resolution.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/gate/account_change_contract.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/creation_activation.dart';
import 'package:safetyreport/community/campaign/control/d370_alias_evidence.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/upload/sendable_queue.dart'
    show legacyUploadLiveStates;
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/creation_scope_record.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/installation_identity_port.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/reconfirmation/cloud_writer_recovery.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/reconfirmation/post_bind_reapproval.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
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
import 'package:safetyreport/services/standalone_api_service.dart';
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
const _priorConnection = '70000000-0000-4000-8000-000000000021';
const _secondConnection = '70000000-0000-4000-8000-000000000022';
const _thirdConnection = '70000000-0000-4000-8000-000000000023';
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
const _oldPolicyHash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _newPolicyHash = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _pinHash = 'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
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

  /// Lets a test return a different fingerprint only after the live access
  /// binding was read, so `AccessEvidence.confirm`'s `current()` fails.
  String? Function()? fingerprintOverride;

  @override
  Future<String?> sessionFingerprint() async =>
      fingerprintOverride?.call() ?? super.sessionFingerprint();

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
  String takeoverConnection = _newConnection;
  int takeoverEpoch = 7;
  bool otherDeviceActive = true;
  String? minMobileVersion;
  int registrations = 0;

  /// When set, `/status` answers with this HTTP status and no body.
  int? statusHttpStatus;

  /// Runs synchronously while `/status` is being answered. Lets a test make
  /// the foreground view or the recovery liveness answer change only after a
  /// real status read was submitted.
  void Function()? onStatusRequest;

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
        activeConnection = takeoverConnection;
        activeEpoch = takeoverEpoch;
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
      onStatusRequest?.call();
      final failure = statusHttpStatus;
      if (failure != null) {
        return http.Response('{"error":"unavailable"}', failure);
      }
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

const _ordinaryOriginAt = '2026-12-08T12:41:44.000Z';
const _foldLiveConnection = '9a9a1ca6-6d1f-4a55-9d36-0f5d4f0f8b31';
const _foldOldConnection = 'f3955c45-1f9e-4a4b-8f1c-3f0b8c6a1d22';
const _s20LiveConnection = '295515ba-3c4e-4f0b-9f8e-6f6c2f7a1b11';
const _s20OldConnection = 'd0d50ea7-6b8f-4c2d-b3a1-2f4e5d6c7b22';

/// Normal phone (no D422 [ReconfirmationRecord]). The live context, stored
/// connection and capture origin are independent so a test can leave the origin
/// one writer behind a successful live status.
final class _OrdinaryWriterFixture {
  _OrdinaryWriterFixture() {
    dbUuid =
        '5b0e7f3a-4c2d-4e1f-8a9b-${(++_seq).toString().padLeft(12, '0')}';
  }
  static int _seq = 0;
  late final String dbUuid;
  late Directory dir;
  late String scopeRoot;
  late String sharedPath;
  late CommunityStore store;
  late CommunityAuthService auth;
  final config = CommunityAuthConfig.validate(url: _origin, key: 'fixture');
  final storage = D422FixtureStorage();
  final requests = <String>[];

  // Programmable server state.
  String requiredPolicy = _newPolicy;
  String requiredPolicyHash = _newPolicyHash;
  String consentState = 'active';
  String consentGrant = _newGrant;
  String consentPolicy = _newPolicy;
  String consentPolicyHash = _newPolicyHash;
  String serverFingerprint = _fp;
  String? serverDataset = _dataset;
  String liveConnection = _newConnection;
  int liveEpoch = 337;
  String connectionStatus = 'active';
  bool boundToCurrentSession = true;
  bool otherDeviceActive = false;
  String takeoverConnection = _newConnection;
  int takeoverEpoch = 339;
  int registrations = 0;
  int? statusHttpStatus;
  void Function()? onStatusRequest;

  // Observability for the confirm-failure test.
  bool statusSubmitted = false;
  int checkDataOwnerCalls = 0;
  bool confirmCurrentCalled = false;
  bool confirmStackMatched = false;
  bool staleSessionAfterBinding = false;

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
    if (path.endsWith('/binding-check')) {
      return http.Response(
        jsonEncode({'protocol': 3, 'state': 'mine'}),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    if (path.endsWith('/policy')) {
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
    if (path.endsWith('/connections')) {
      registrations++;
      final body = jsonDecode(request.body) as Map;
      if (body['takeover'] == true) {
        liveConnection = takeoverConnection;
        liveEpoch = takeoverEpoch;
        connectionStatus = 'active';
        otherDeviceActive = false;
      }
      return http.Response(
        jsonEncode({
          'protocol': 3,
          'connection_id': liveConnection,
          'writer_epoch': liveEpoch,
          'superseded_previous': body['takeover'] == true,
        }),
        200,
        headers: const {'content-type': 'application/json'},
      );
    }
    if (path.endsWith('/status')) {
      statusSubmitted = true;
      onStatusRequest?.call();
      final failure = statusHttpStatus;
      if (failure != null) {
        return http.Response('{"error":"unavailable"}', failure);
      }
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
          'connection_id': liveConnection,
          'status': otherDeviceActive ? 'superseded' : connectionStatus,
          'writer_epoch': liveEpoch,
          'bound_to_current_session': boundToCurrentSession,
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

  Future<void> setUp() async {
    dir = await Directory.systemTemp.createTemp('ordinary_writer_');
    scopeRoot = '${dir.path}/creation-scope';
    await Directory(scopeRoot).create(recursive: true);
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: _user,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
      AppPrefsKeys.sharingSelected: true,
      DirectKakaoOwner.prefsMemberIdKey: _member,
      'native_config_generation': 2,
    });
    FlutterSecureStorage.setMockInitialValues({});

    databaseFactory.setDatabasesPath(dir.path);
    sharedPath = '${dir.path}/community.db';

    LocalDbService.communityScopeRootForTest = scopeRoot;
    await LocalDbService.closeDb();
    await LocalDbService.db;
    await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, _member);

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
    await storage.write(
      key: 'community_consent_history_v1:$_fp',
      value: jsonEncode({
        'grant_id': _newGrant,
        'last_g1': {'member': _member, 'dataset': _dataset},
      }),
    );

    auth = _FixtureAuthService(
      config: config,
      client: httpClient,
      storage: storage,
    );
    (auth as _FixtureAuthService).fingerprintOverride = () {
      if (!staleSessionAfterBinding || checkDataOwnerCalls < 3) return null;
      confirmCurrentCalled = true;
      confirmStackMatched = StackTrace.current.toString().contains(
        'AccessEvidence.confirm',
      );
      return 'stale-session-fp';
    };
    await auth.load();
    CommunityAuthService.instance = auth;

    store = await CommunityStore.open(
      path: sharedPath,
      scopeRoot: scopeRoot,
      factory: databaseFactoryFfiNoIsolate,
    );
    await store.setMeta('db_incarnation', dbUuid);
    await store.setMeta('local_dataset_id', _local);
    await store.setMeta('work_generation', '0');
    await store.setMeta('source_generation', '0');
    await store.setMeta('dataset_history', '[]');
    await store.setMeta('access_denial_revision_v1', '0');
    (auth as _FixtureAuthService).publishConnected();
  }

  /// Writes the live context and the stored connection the live status names.
  Future<void> seedLive({
    required String connection,
    required int epoch,
    String grant = _newGrant,
    String policy = _newPolicy,
    String policyHash = _newPolicyHash,
    bool active = true,
    String? inactiveReason,
    String? denial,
    bool superseded = false,
  }) async {
    liveConnection = connection;
    liveEpoch = epoch;
    consentGrant = grant;
    consentPolicy = policy;
    consentPolicyHash = policyHash;
    requiredPolicy = policy;
    requiredPolicyHash = policyHash;
    connectionStatus = superseded ? 'superseded' : 'active';
    otherDeviceActive = superseded;
    await store.db.delete('context');
    await store.db.insert('context', {
      'id': 1,
      'state': active ? 'active' : 'inactive',
      'inactive_reason': inactiveReason,
      'contributor_fingerprint': _fp,
      'connection_id': connection,
      'writer_epoch': epoch,
      'dataset_key': _dataset,
      'consent_grant_id': grant,
      'policy_version': policy,
      'consent_text_sha256': policyHash,
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
      'verified_at': _at,
    });
    if (denial == null) {
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: ['access_explicit_denial_v1'],
      );
    } else {
      await store.setMeta('access_explicit_denial_v1', denial);
    }
    await storage.write(
      key: CommunityGate.connectionStorageKey,
      value: jsonEncode({
        'v': 1,
        'connection_id': connection,
        'connection_secret': 'fixture-secret',
        'dataset_key': _dataset,
        'project_namespace': _namespace,
        'writer_epoch': epoch,
      }),
    );
  }

  Future<void> seedOrigin({
    String grant = _newGrant,
    String connection = _newConnection,
    int epoch = 337,
    int revision = 0,
    Map<String, Object?>? override,
    bool exists = true,
  }) async {
    if (!exists) {
      await store.db.delete(
        'meta',
        where: 'key=?',
        whereArgs: [localCaptureOriginMetaKey],
      );
      return;
    }
    await store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode(
        override ??
            {
              'grant_id': grant,
              'owner_id': _owner,
              'dataset_key': _dataset,
              'local_dataset_id': _local,
              'db_incarnation': dbUuid,
              'revocation_revision': revision,
              'recorded_at': _ordinaryOriginAt,
              'contributor_fingerprint': _fp,
              'connection_id': connection,
              'writer_epoch': epoch,
            },
      ),
    );
  }

  /// The personal-only official change receipt of an S20 FE install.
  Future<void> seedPersonalOnlyReceipt() async {
    await store.setMeta(
      sharedScopeChangeRecordKey,
      jsonEncode({
        'v': 1,
        'change_id': _change,
        'target_digest': sha256.convert(utf8.encode(_user)).toString(),
        'remote_disposition': 'not_applicable',
        'remote_scopes': <Object?>[],
        'external_stamp': _oldPolicyHash,
        'fenced_sql_stamp': _oldPolicyHash,
      }),
    );
  }

  Future<String?> originRaw() => store.meta(localCaptureOriginMetaKey);

  CommunityGate makeGate() => CommunityGate(
    auth: auth,
    config: config,
    store: store,
    appMode: () => 'standalone',
    officialAccountId: () async => _user,
    mayQuerySharingOverride: () async => true,
    checkDataOwner: (_) async {
      checkDataOwnerCalls++;
      return 'ok';
    },
    httpClient: httpClient,
    secureStorage: storage,
    deviceLabel: () => 'S20 FE',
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

/// Exact S20 Ultra shape: the origin records a prior writer for the updated
/// grant, while the live context already uses a newer writer and the proof was
/// published by that live writer.
Map<String, Object?> _advancedOrigin(
  String liveDatabase, {
  Object? grant,
  Object? connection,
  Object? epoch,
  Object? owner,
  Object? dataset,
  Object? local,
  Object? fingerprint,
}) => {
  'grant_id': grant ?? _newGrant,
  'owner_id': owner ?? _owner,
  'dataset_key': dataset ?? _dataset,
  'local_dataset_id': local ?? _local,
  'db_incarnation': liveDatabase,
  'revocation_revision': 0,
  'recorded_at': _at,
  'contributor_fingerprint': fingerprint ?? _fp,
  'connection_id': connection ?? _priorConnection,
  'writer_epoch': epoch ?? 6,
};

Future<String> _seedAdvancedOriginStuckState(
  _D422PolicyFixture fx, {
  Map<String, Object?>? origin,
}) async {
  fx
    ..otherDeviceActive = false
    ..activeConnection = _secondConnection
    ..activeEpoch = 7;
  await fx.store.db.update('context', {
    'state': 'active',
    'inactive_reason': null,
    'consent_grant_id': _newGrant,
    'connection_id': _secondConnection,
    'writer_epoch': 7,
    'policy_version': _newPolicy,
    'consent_text_sha256': _newPolicyHash,
  });
  await fx.store.setMeta(
    localCaptureOriginMetaKey,
    jsonEncode(origin ?? _advancedOrigin(fx.dbUuid)),
  );
  await fx.storage.write(
    key: CommunityGate.connectionStorageKey,
    value: jsonEncode({
      'v': 1,
      'connection_id': _secondConnection,
      'connection_secret': 'live-secret',
      'dataset_key': _dataset,
      'project_namespace': _namespace,
      'writer_epoch': 7,
    }),
  );
  await fx.storage.write(
    key: 'community_consent_history_v1:$_fp',
    value: jsonEncode({
      'grant_id': _newGrant,
      'last_g1': {'member': _member, 'dataset': _dataset},
    }),
  );
  await fx.auth.load();

  await fx.store.setMeta('access_denial_revision_v1', '10');
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  await prefs.setString(accessRevisionKey, '10');
  final context = (await fx.store.context())!;
  final proofContext = {...context, 'state': 'active', 'inactive_reason': null};
  final binding = AccessBinding(
    namespace: _namespace,
    owner: _fp,
    memberKey: sha256.convert(utf8.encode(jsonEncode(_member))).toString(),
    dataset: _dataset,
    local: _local,
    database: fx.dbUuid,
    login: _loginTag,
    configuration: prefs.getInt('native_config_generation') ?? 0,
    context: proofContext,
  );
  await prefs.setString(
    processingIdentityKey,
    jsonEncode({
      'version': 1,
      'access_revision': '10',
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
      'upload_verified': true,
      'reconfirmation_id': fx.record.confirmationId,
      'reconfirmation_denial': '10',
    }),
  );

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
          fx.dbUuid,
          'read',
        ),
      ),
    ),
  );
  OwnershipBroker.resetEngineForTest();
  final controlNative = ControlV2TestNative()..boundDbUuid = fx.dbUuid;
  OwnershipBroker.engine.controlTransport(invoke: controlNative.invoke);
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

  return CreationScopeRecord.canonicalizeOwnerDb(fx.personalPath);
}

/// Same advanced-origin chain as [_seedAdvancedOriginStuckState], but the
/// retained writer was paused by the cloud and carries the offline capture the
/// recovery reader expects. Returns the active-shaped context the capture
/// recorded.
Future<Map<String, Object?>> _seedCloudRecoveryStuckState(
  _D422PolicyFixture fx,
) async {
  await _seedAdvancedOriginStuckState(fx);
  await fx.store.db.update('context', {
    'state': 'inactive',
    'inactive_reason': 'cloud_unavailable',
  });
  final context = (await fx.store.context())!;
  final originalContext = <String, Object?>{
    ...context,
    'state': 'active',
    'inactive_reason': null,
  };
  await fx.store.setMeta(
    'offline_capture',
    jsonEncode({
      'account': _fp,
      'dataset_key': _dataset,
      'local_dataset_id': _local,
      'context': originalContext,
      'blocked_reason': null,
    }),
  );
  // The cloud recovery publish barrier needs a pending status generation.
  await fx.store.setMeta(
    statusVerificationKey,
    'pending:519293a1-22f0-4b6e-8a39-0f3e3a5bf001',
  );
  return originalContext;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  group(
    'Issue 172 & 171: D422 retained writer reclaim, consent renewal, update requirement',
    () {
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
          final outcome = await gate.requestTakeoverOutcome(
            expected: expected!,
          );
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
        '(a4) Issue 176: a second reconnect on the same advanced grant moves the origin to the live writer in one pass',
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
          final first = await gate.prepareTakeoverTarget();
          expect(first, isNotNull, reason: gate.notice);
          expect(
            await gate.requestTakeoverOutcome(expected: first!),
            TakeoverOutcome.succeeded,
            reason: gate.notice,
          );
          expect(gate.canEnter, isTrue);

          var origin =
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                  as Map;
          expect(origin['grant_id'], _newGrant);
          expect(origin['connection_id'], _newConnection);
          expect(origin['writer_epoch'], 7);

          // Another phone takes over the same grant. This phone is superseded
          // again, and reconnects while the grant stays at the updated value.
          fx
            ..otherDeviceActive = true
            ..activeConnection = _secondConnection
            ..activeEpoch = 9
            ..takeoverConnection = _thirdConnection
            ..takeoverEpoch = 11;
          await fx.store.db.update('context', {
            'state': 'inactive',
            'inactive_reason': 'gate:writer_superseded',
          });
          await fx.store.setMeta(
            'access_explicit_denial_v1',
            'writer_superseded',
          );
          final prefs = await SharedPreferences.getInstance();
          await prefs.reload();
          await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);

          final reconnect = await readRetainedWriterReconnect(
            fx.store,
            fx.record,
            auth: fx.auth,
          );
          expect(reconnect, isNotNull);
          expect(reconnect!.grant, _newGrant);
          expect(reconnect.originalGrant, _oldGrant);
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isFalse,
          );

          final second = fx.makeGate();
          addTearDown(second.dispose);
          await second.refreshNow();
          expect(second.canEnter, isFalse);
          final target = await second.prepareTakeoverTarget();
          expect(target, isNotNull, reason: second.notice);
          expect(
            await second.requestTakeoverOutcome(expected: target!),
            TakeoverOutcome.succeeded,
            reason: second.notice,
          );
          expect(second.canEnter, isTrue);

          origin =
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                  as Map;
          expect(origin['grant_id'], _newGrant);
          expect(origin['connection_id'], _thirdConnection);
          expect(origin['writer_epoch'], 11);
          expect(origin['revocation_revision'], 0);
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isTrue,
          );
          expect(await SharingWorkAdmission.read(fx.store), isNotNull);
        },
      );

      test(
        '(a5) Issue 176: an unchanged original grant keeps the original origin across a reconnect',
        () async {
          final fx = _D422PolicyFixture()
            ..consentGrant = _oldGrant
            ..consentPolicy = _oldPolicy
            ..consentPolicyHash = _oldPolicyHash
            ..requiredPolicy = _oldPolicy
            ..requiredPolicyHash = _oldPolicyHash;
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: 'writer_superseded',
            prefsSuperseded: true,
          );
          addTearDown(fx.tearDown);

          final gate = fx.makeGate();
          addTearDown(gate.dispose);
          await gate.refreshNow();
          final target = await gate.prepareTakeoverTarget();
          expect(target, isNotNull, reason: gate.notice);
          expect(
            await gate.requestTakeoverOutcome(expected: target!),
            TakeoverOutcome.succeeded,
            reason: gate.notice,
          );

          final origin =
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                  as Map;
          expect(origin['grant_id'], _oldGrant);
          expect(origin['connection_id'], _oldConnection);
          expect(origin['writer_epoch'], 5);
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isTrue,
          );
        },
      );

      test(
        '(d) Issue 176: the stuck advanced-origin state recovers through one live writer refresh',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final personal = await _seedAdvancedOriginStuckState(fx);
          final reader = OwnerLegacyIntakeReader(
            personalDbPath: personal,
            authConfig: fx.config,
            documentsDir: fx.dir.path,
            accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
          );
          Future<PostBindReapproval?> read() => PostBindReapproval.read(
            store: fx.store,
            auth: fx.auth,
            record: fx.record,
            username: _user,
            personal: personal,
            reader: reader,
          );

          // The local no-HTTP door must stay closed for this state.
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isFalse,
          );
          final candidate = await read();
          expect(candidate, isNotNull);
          expect(candidate!.kind, PostBindReapprovalKind.maintenance);
          expect(candidate.needsOriginWriterAdvance, isTrue);

          final gate = fx.makeGate();
          addTearDown(gate.dispose);
          final result = await gate.refreshPostBindReapprovedWriter(
            candidate,
            attemptId: 'issue-176-advanced-origin',
            reader: reader,
            currentView: () => true,
          );
          expect(result.outcome, ReconfirmationOutcome.saved);

          final origin =
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                  as Map;
          expect(origin['grant_id'], _newGrant);
          expect(origin['connection_id'], _secondConnection);
          expect(origin['writer_epoch'], 7);
          expect(origin['revocation_revision'], 0);
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isTrue,
          );
          expect(await read(), isNull);
        },
      );

      test(
        '(e) Issue 176: a corrupted advanced-origin chain is rejected by the maintenance reader',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final personal = await _seedAdvancedOriginStuckState(fx);
          final reader = OwnerLegacyIntakeReader(
            personalDbPath: personal,
            authConfig: fx.config,
            documentsDir: fx.dir.path,
            accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
          );
          Future<PostBindReapproval?> read() => PostBindReapproval.read(
            store: fx.store,
            auth: fx.auth,
            record: fx.record,
            username: _user,
            personal: personal,
            reader: reader,
          );

          expect(await read(), isNotNull);
          final base = _advancedOrigin(fx.dbUuid);
          final lines = <String>[];
          RuntimeDiagnostics.sink = lines.add;
          addTearDown(() => RuntimeDiagnostics.sink = null);
          final variants = <String, Map<String, Object?>>{
            'original grant': _advancedOrigin(fx.dbUuid, grant: _oldGrant),
            'origin grant differs': _advancedOrigin(
              fx.dbUuid,
              grant: 'other-grant',
            ),
            'epoch equals old': _advancedOrigin(fx.dbUuid, epoch: 5),
            'epoch older than old': _advancedOrigin(fx.dbUuid, epoch: 4),
            'epoch equals live': _advancedOrigin(fx.dbUuid, epoch: 7),
            'epoch beyond live': _advancedOrigin(fx.dbUuid, epoch: 8),
            'connection not a uuid': _advancedOrigin(
              fx.dbUuid,
              connection: 'prior',
            ),
            'connection is original': _advancedOrigin(
              fx.dbUuid,
              connection: _oldConnection,
            ),
            'connection is live': _advancedOrigin(
              fx.dbUuid,
              connection: _secondConnection,
            ),
            'foreign owner': _advancedOrigin(
              fx.dbUuid,
              owner: '11111111-1111-4111-8111-111111111111',
            ),
            'foreign database': {...base, 'db_incarnation': 'other'},
            'foreign dataset': _advancedOrigin(fx.dbUuid, dataset: 'other'),
            'foreign local': _advancedOrigin(fx.dbUuid, local: 'other'),
            'foreign fingerprint': _advancedOrigin(
              fx.dbUuid,
              fingerprint: 'other',
            ),
          };
          for (final entry in variants.entries) {
            await fx.store.setMeta(
              localCaptureOriginMetaKey,
              jsonEncode(entry.value),
            );
            lines.clear();
            final reason = '${entry.key}: ${jsonEncode(entry.value)}';
            expect(await read(), isNull, reason: reason);
            expect(
              await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
              isFalse,
              reason: reason,
            );
            final records = lines
                .map(
                  (line) => jsonDecode(
                    line.substring(RuntimeDiagnostics.tag.length + 1),
                  ) as Map,
                )
                .toList();
            expect(
              records.any(
                (record) =>
                    record['event'] == 'reconfirmation' &&
                    record['phase'] == 'maintenanceOrigin' &&
                    record['code'] == 'maintenance_mismatch',
              ),
              isTrue,
              reason: reason,
            );
          }
          await fx.store.setMeta(
            localCaptureOriginMetaKey,
            jsonEncode(_advancedOrigin(fx.dbUuid)),
          );
          expect(await read(), isNotNull);
        },
      );

      test(
        '(a6) Issue 176: the maintenance writer refresh stays blocked when the live status cannot confirm this writer',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final personal = await _seedAdvancedOriginStuckState(fx);
          final reader = OwnerLegacyIntakeReader(
            personalDbPath: personal,
            authConfig: fx.config,
            documentsDir: fx.dir.path,
            accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
          );
          Future<PostBindReapproval?> read() => PostBindReapproval.read(
            store: fx.store,
            auth: fx.auth,
            record: fx.record,
            username: _user,
            personal: personal,
            reader: reader,
          );
          final expectedOrigin = _advancedOrigin(fx.dbUuid);
          final gate = fx.makeGate();
          addTearDown(gate.dispose);

          Future<void> expectUnchanged() async {
            expect(
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!),
              expectedOrigin,
            );
            expect(
              await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
              isFalse,
            );
            expect(gate.canEnter, isFalse);
            expect(await SharingWorkAdmission.read(fx.store), isNull);
          }

          final failedCandidate = await read();
          expect(failedCandidate, isNotNull);
          expect(failedCandidate!.needsOriginWriterAdvance, isTrue);

          // The server cannot confirm the writer: no local origin move.
          fx.statusHttpStatus = 503;
          final failed = await gate.refreshPostBindReapprovedWriter(
            failedCandidate,
            attemptId: 'issue-176-status-failure',
            reader: reader,
            currentView: () => true,
          );
          expect(failed.outcome, isNot(ReconfirmationOutcome.saved));
          await expectUnchanged();

          // The status read succeeds, then the foreground view drops before the
          // evidence commit can publish this writer.
          fx.statusHttpStatus = null;
          var statusSubmitted = false;
          fx.onStatusRequest = () => statusSubmitted = true;
          addTearDown(() => fx.onStatusRequest = null);
          final liveCandidate = await read();
          expect(liveCandidate, isNotNull);
          final dropped = await gate.refreshPostBindReapprovedWriter(
            liveCandidate!,
            attemptId: 'issue-176-view-drop',
            reader: reader,
            currentView: () => !statusSubmitted,
          );
          expect(statusSubmitted, isTrue);
          expect(dropped.outcome, isNot(ReconfirmationOutcome.saved));
          await expectUnchanged();
        },
      );

      test(
        '(a7) Issue 176: the maintenance writer refresh ignores a different live writer or a superseded connection',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final personal = await _seedAdvancedOriginStuckState(fx);
          final reader = OwnerLegacyIntakeReader(
            personalDbPath: personal,
            authConfig: fx.config,
            documentsDir: fx.dir.path,
            accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
          );
          Future<PostBindReapproval?> read() => PostBindReapproval.read(
            store: fx.store,
            auth: fx.auth,
            record: fx.record,
            username: _user,
            personal: personal,
            reader: reader,
          );
          final expectedOrigin = _advancedOrigin(fx.dbUuid);
          final candidate = await read();
          expect(candidate, isNotNull);
          expect(candidate!.needsOriginWriterAdvance, isTrue);
          final gate = fx.makeGate();
          addTearDown(gate.dispose);

          final variants = <String, void Function()>{
            'different connection': () {
              fx
                ..activeConnection = _thirdConnection
                ..activeEpoch = 7
                ..otherDeviceActive = false;
            },
            'different writer epoch': () {
              fx
                ..activeConnection = _secondConnection
                ..activeEpoch = 8
                ..otherDeviceActive = false;
            },
            'superseded': () {
              fx
                ..activeConnection = _secondConnection
                ..activeEpoch = 7
                ..otherDeviceActive = true;
            },
          };
          for (final entry in variants.entries) {
            entry.value();
            final result = await gate.refreshPostBindReapprovedWriter(
              candidate,
              attemptId: 'issue-176-other-writer',
              reader: reader,
              currentView: () => true,
            );
            final reason = entry.key;
            expect(
              result.outcome,
              isNot(ReconfirmationOutcome.saved),
              reason: reason,
            );
            expect(
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!),
              expectedOrigin,
              reason: reason,
            );
            expect(
              await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
              isFalse,
              reason: reason,
            );
            expect(gate.canEnter, isFalse, reason: reason);
            expect(
              await SharingWorkAdmission.read(fx.store),
              isNull,
              reason: reason,
            );
          }
        },
      );

      test(
        '(a8) Issue 176: retained cloud writer recovery stays blocked when the live status cannot confirm this writer',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final previousPathProvider = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422TestPathProvider(fx.dir.path);
          addTearDown(() => PathProviderPlatform.instance = previousPathProvider);
          await _seedCloudRecoveryStuckState(fx);
          final expectedOrigin = _advancedOrigin(fx.dbUuid);

          // The recovery candidate must be a real, cloud-shaped advance.
          final personal = await CreationScopeRecord.canonicalizeOwnerDb(
            await LocalDbService.getDbPath(),
          );
          final probe = await PostBindReapproval.read(
            store: fx.store,
            auth: fx.auth,
            record: fx.record,
            username: _user,
            personal: personal,
            reader: OwnerLegacyIntakeReader(personalDbPath: personal),
            cloudRecovery: true,
          );
          expect(probe, isNotNull);
          expect(probe!.needsOriginWriterAdvance, isTrue);
          expect(probe.isCloudRecovery, isTrue);

          Future<void> expectUnchanged(String reason) async {
            expect(
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!),
              expectedOrigin,
              reason: reason,
            );
            expect(
              await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
              isFalse,
              reason: reason,
            );
            expect(await SharingWorkAdmission.read(fx.store), isNull);
          }

          fx.statusHttpStatus = 503;
          final failed = await recoverRetainedCloudWriter(
            fx.store,
            auth: fx.auth,
            live: () => true,
          );
          expect(failed, isNotNull);
          expect(failed!.status, isNull);
          await expectUnchanged('status failure');

          // A real status read is submitted, then recovery liveness drops, so
          // the evidence is not fresh enough to publish the writer advance.
          fx.statusHttpStatus = null;
          var statusSubmitted = false;
          fx.onStatusRequest = () => statusSubmitted = true;
          addTearDown(() => fx.onStatusRequest = null);
          final dropped = await recoverRetainedCloudWriter(
            fx.store,
            auth: fx.auth,
            live: () => !statusSubmitted,
          );
          expect(statusSubmitted, isTrue);
          expect(dropped, isNotNull);
          expect(dropped!.status, isNull);
          await expectUnchanged('live drop');
        },
      );

      test(
        '(a9) Issue 176: retained cloud writer recovery advances the origin only after a matching live status',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final previousPathProvider = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422TestPathProvider(fx.dir.path);
          addTearDown(() => PathProviderPlatform.instance = previousPathProvider);
          await _seedCloudRecoveryStuckState(fx);

          final recovered = await recoverRetainedCloudWriter(
            fx.store,
            auth: fx.auth,
            live: () => true,
          );
          expect(recovered, isNotNull);
          expect(recovered!.status, isNotNull);
          expect(recovered.retry, isFalse);

          final origin =
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!)
                  as Map;
          expect(origin['grant_id'], _newGrant);
          expect(origin['connection_id'], _secondConnection);
          expect(origin['writer_epoch'], 7);
          expect(origin['revocation_revision'], 0);
          expect(
            await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
            isTrue,
          );
          expect(await SharingWorkAdmission.read(fx.store), isNotNull);
        },
      );

      test(
        '(a10) Issue 176: retained cloud writer recovery ignores a different live writer',
        () async {
          final fx = _D422PolicyFixture();
          await fx.setUp(
            inactiveReason: 'gate:writer_superseded',
            explicitDenial: null,
            prefsSuperseded: false,
          );
          addTearDown(fx.tearDown);
          final previousPathProvider = PathProviderPlatform.instance;
          PathProviderPlatform.instance = _D422TestPathProvider(fx.dir.path);
          addTearDown(() => PathProviderPlatform.instance = previousPathProvider);
          await _seedCloudRecoveryStuckState(fx);
          final expectedOrigin = _advancedOrigin(fx.dbUuid);

          final variants = <String, void Function()>{
            'different connection': () {
              fx
                ..activeConnection = _thirdConnection
                ..activeEpoch = 7
                ..otherDeviceActive = false;
            },
            'different writer epoch': () {
              fx
                ..activeConnection = _secondConnection
                ..activeEpoch = 8
                ..otherDeviceActive = false;
            },
          };
          for (final entry in variants.entries) {
            entry.value();
            final result = await recoverRetainedCloudWriter(
              fx.store,
              auth: fx.auth,
              live: () => true,
            );
            final reason = entry.key;
            expect(result, isNotNull, reason: reason);
            expect(result!.status, isNull, reason: reason);
            expect(
              jsonDecode((await fx.store.meta(localCaptureOriginMetaKey))!),
              expectedOrigin,
              reason: reason,
            );
            expect(
              await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
              isFalse,
              reason: reason,
            );
          }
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
            await readRetainedWriterReconnect(
              fx.store,
              fx.record,
              auth: fx.auth,
            ),
            isNull,
          );
          expect(
            await readRetainedConsentRenewal(
              fx.store,
              fx.record,
              auth: fx.auth,
            ),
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
            await readRetainedWriterReconnect(
              fx.store,
              fx.record,
              auth: fx.auth,
            ),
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
          await fx.store.setMeta(
            'access_explicit_denial_v1',
            'consent_revoked',
          );
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, false);
          expect(
            await readRetainedConsentRenewal(
              fx.store,
              fx.record,
              auth: fx.auth,
            ),
            isNull,
          );
          expect(await gate.prepareRetainedWriterRecovery(), isFalse);

          // 4. Uncompleted D422 authority row is strictly rejected.
          await fx.store.db.update('context', {
            'inactive_reason': 'gate:consent_required',
          });
          await fx.store.setMeta(
            'access_explicit_denial_v1',
            'consent_required',
          );
          await fx.store.db.update('auth_authority', {
            'last_completed_op_id': '00000000-0000-4000-8000-000000000000',
          });
          expect(
            await readRetainedConsentRenewal(
              fx.store,
              fx.record,
              auth: fx.auth,
            ),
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
          final validOld = {...foreignOrigin, 'owner_id': _owner};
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
        'Issue 176: P1 and P2 keep retained original writer work while rejecting foreign queues',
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

          // v3 device marker: legacy rows for this dataset are sealed, so the
          // legacy uploader never touches them (P2-A). The maintenance judgement
          // must still explain them.
          await fx.store.setMeta(
            'v3_activation:$_owner/$_dataset',
            jsonEncode({'contributor_fingerprint': _fp}),
          );

          final originalContext = {
            'contributor_fingerprint': _fp,
            'dataset_key': _dataset,
            'consent_grant_id': _oldGrant,
            'connection_id': _oldConnection,
            'writer_epoch': 5,
          };
          final origQueueScope = v3NormalQueueScope(
            namespace: _namespace,
            owner: _owner,
            local: _local,
            context: originalContext,
          );
          await V3SourceQueue(
            fx.store.db,
            origQueueScope,
            current: (_) async => true,
          ).initialize();

          var revision = 100;
          Future<void> insertJournalAndOutbox({
            required String eventId,
            String local = _local,
            String? fingerprint,
            String? dataset,
            String connection = _oldConnection,
            int epoch = 5,
            String grant = _oldGrant,
            String state = 'pending',
            String? journalBlockedReason,
            String? lastErrorCode,
            String trigger = 'fine_estimate_resend',
          }) async {
            await fx.store.raiseRevisionFloor(revision);
            await fx.store.db.insert('source_journal', {
              'event_id': eventId,
              'project_namespace': _namespace,
              'local_dataset_id': local,
              'contributor_fingerprint': fingerprint ?? _fp,
              'dataset_key': dataset ?? _dataset,
              'consent_grant_id': grant,
              'connection_id': connection,
              'writer_epoch': epoch,
              'source_report_id': 'r-$eventId',
              'source_revision': revision,
              'event_type': 'status_correction',
              'captured_at': _at,
              'capture_trigger': trigger,
              'schema_version': 1,
              'parser_version': 'mobile-parser-13',
              'payload_json': '{}',
              'payload_sha256': 'a' * 64,
              'eligible': 1,
              'personal_save_state': 'saved',
              'blocked_reason': journalBlockedReason,
            });
            revision++;
            await fx.store.db.insert('outbox', {
              'event_id': eventId,
              'state': state,
              'enqueued_at': _at,
              'enqueued_trigger': trigger,
              'last_error_code': lastErrorCode,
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

          // 1-5: the original writer left pending legacy work and an original
          // scope v3 item before the takeover. Produce the legacy rows through
          // the product capture path (UploadScope.read + capture), which is the
          // same shape supplement recapture / fine resend create
          // (community_capture.dart:636-655). The v3 lane never selects legacy
          // outbox rows (v3_sticky_activation_test.dart:194-196).
          await fx.store.db.update('context', {
            'state': 'active',
            'inactive_reason': null,
          });
          final captureScope = await UploadScope.read(
            projectNamespace: _namespace,
            store: fx.store,
          );
          final captureInput = {
            'processing_status': '수용',
            'penalty_amount': '과태료: 40,000원',
            'report_date': '2026-09-01',
            'response_date': '2026-09-10',
            'processing_agency': '서울특별시 중구청',
            'person_in_charge': '홍길동',
            'car_number': '12가3456',
            'violation_location': '서울특별시 중구 세종대로 110',
            'entry_value': '불법주정차신고',
            'penalty_points': '',
            'geocode': {'status': 'pending'},
            'progress_status': '수용',
          };
          Future<CaptureResult> resend(
            String report,
            String trigger, {
            bool supplement = false,
            Map<String, Object?>? input,
          }) async {
            final base = await capture(
              captureInput,
              scope: captureScope,
              sourceReportId: report,
              trigger: 'realtime',
              force: true,
              store: fx.store,
            );
            await fx.store.db.update(
              'source_journal',
              {'personal_save_state': 'saved'},
              where: 'event_id=?',
              whereArgs: [base.eventId],
            );
            await fx.store.db.delete(
              'outbox',
              where: 'event_id=?',
              whereArgs: [base.eventId],
            );
            final result = await capture(
              input ?? captureInput,
              scope: captureScope,
              sourceReportId: report,
              trigger: trigger,
              force: true,
              beforeWrite: supplement ? (tx) async {} : null,
              store: fx.store,
            );
            await fx.store.db.update(
              'source_journal',
              {'ack_status': 'accepted'},
              where: 'event_id=?',
              whereArgs: [base.eventId],
            );
            return result;
          }

          final supplement = await resend(
            'R-176-supplement',
            'supplement_recapture',
            supplement: true,
          );
          final fine = await capture(
            {...captureInput, 'car_number': '34가5678'},
            scope: captureScope,
            sourceReportId: 'R-176-fine',
            trigger: 'realtime',
            force: true,
            store: fx.store,
          );
          await fx.store.db.update(
            'source_journal',
            {'capture_trigger': 'fine_estimate_resend'},
            where: 'event_id=?',
            whereArgs: [fine.eventId],
          );
          await fx.store.db.update(
            'outbox',
            {'enqueued_trigger': 'fine_estimate_resend'},
            where: 'event_id=?',
            whereArgs: [fine.eventId],
          );
          expect(supplement.eventId, isNotNull);
          expect(fine.eventId, isNotNull);
          final productRows = await fx.store.db.rawQuery(
            'SELECT o.state,o.enqueued_trigger FROM outbox o '
            'WHERE o.event_id IN (?,?) ORDER BY o.event_id',
            [supplement.eventId, fine.eventId],
          );
          expect(productRows, hasLength(2));
          expect(productRows.map((r) => r['state']), everyElement('pending'));
          expect(
            productRows.map((r) => r['enqueued_trigger']),
            unorderedEquals(['supplement_recapture', 'fine_estimate_resend']),
          );
          await fx.store.db.update('context', {
            'state': 'inactive',
            'inactive_reason': 'gate:writer_superseded',
          });
          await fx.store.db.insert('v3_source_queue', {
            'scope': origQueueScope,
            'item_id': 'orig-item-1',
            'source_id': 'r-orig-1',
            'identity': 'c' * 64,
            'source_state': 'present',
            'delivery': 'pending',
          });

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

          final canonicalPersonal =
              await CreationScopeRecord.canonicalizeOwnerDb(fx.personalPath);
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

          Future<PostBindReapproval?> readMaintenance() =>
              PostBindReapproval.read(
                store: fx.store,
                auth: fx.auth,
                record: fx.record,
                username: _user,
                personal: canonicalPersonal,
                reader: OwnerLegacyIntakeReader(
                  personalDbPath: canonicalPersonal,
                  authConfig: fx.config,
                  documentsDir: fx.dir.path,
                  accountRecoveryRoot: Directory(
                    '${fx.dir.path}/account-recovery',
                  ),
                ),
              );

          Iterable<String> queueReasons(String reason) => diagLines.where(
            (l) =>
                l.contains('"phase":"maintenanceAccess"') &&
                l.contains('"reason":"outbox_scope"') &&
                l.contains('"queue":"$reason"'),
          );

          Future<void> expectPass(String label) async {
            diagLines.clear();
            expect(await readMaintenance(), isNull, reason: label);
            expect(
              diagLines.where((l) => l.contains('"reason":"outbox_scope"')),
              isEmpty,
              reason: '$label\n${diagLines.join('\n')}',
            );
          }

          Future<void> expectReject(String label, String reason) async {
            diagLines.clear();
            expect(await readMaintenance(), isNull, reason: label);
            expect(
              queueReasons(reason),
              hasLength(1),
              reason: '$label\n${diagLines.join('\n')}',
            );
          }

          // 6: with valid current access, the retained original rows and the
          // original v3 scope pass; the judgement does not close the device.
          await expectPass('retained original writer');

          // 7: once upload_verified is lost, the same state is a maintenance
          // candidate (the real repair path).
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
          await prefs.setString(processingIdentityKey, proofRaw);

          // 8: approvals only re-enable the current writer; the retained rows
          // keep their bytes and the v3 sender never drains the old scope.
          final before = await fx.store.db.rawQuery(
            'SELECT event_id,state,payload_sha256 FROM source_journal j '
            'JOIN outbox o USING(event_id) ORDER BY event_id',
          );
          expect(before, hasLength(2));
          expect(before.every((r) => r['state'] == 'pending'), isTrue);
          expect(
            await fx.store.db.rawQuery(
              'SELECT item_id,delivery FROM v3_source_queue',
            ),
            [
              {'item_id': 'orig-item-1', 'delivery': 'pending'},
            ],
          );

          // Boundary probes (fix/176-maintenance 검수 표를 P1/P2 요구로 옮김).
          const thirdConnection = '70000000-0000-4000-8000-000000000013';
          const strangerGrant = '00000000-0000-4000-8000-0000000000ff';
          const foreignLocal = '99999999-9999-4999-8999-999999999999';
          await fx.store.setMeta(
            'dataset_history',
            jsonEncode([
              {'dataset_id': foreignLocal},
            ]),
          );

          Future<void> probe({
            required String eventId,
            required String reason,
            String local = _local,
            String? fingerprint,
            String? dataset,
            String connection = _newConnection,
            int epoch = 7,
            String grant = _newGrant,
            String state = 'blocked',
            String? journalBlockedReason,
            String? lastErrorCode,
          }) async {
            await insertJournalAndOutbox(
              eventId: eventId,
              local: local,
              fingerprint: fingerprint,
              dataset: dataset,
              connection: connection,
              epoch: epoch,
              grant: grant,
              state: state,
              journalBlockedReason: journalBlockedReason,
              lastErrorCode: lastErrorCode,
            );
            await expectReject(eventId, reason);
            await removeProbe(eventId);
          }

          // Refused: rows the judgement cannot attribute (P2) or a row the
          // current writer can select under a foreign tuple (P1).
          await probe(
            eventId: 'probe-newer-epoch',
            epoch: 8,
            reason: 'queue_outbox_unattributed',
          );
          await probe(
            eventId: 'probe-between-stranger-grant',
            connection: thirdConnection,
            epoch: 6,
            grant: strangerGrant,
            reason: 'queue_outbox_unattributed',
          );
          await probe(
            eventId: 'probe-other-dataset-key',
            connection: _oldConnection,
            epoch: 5,
            grant: _oldGrant,
            dataset: 'd' * 64,
            reason: 'queue_outbox_unattributed',
          );
          await probe(
            eventId: 'probe-other-fingerprint',
            connection: _oldConnection,
            epoch: 5,
            grant: _oldGrant,
            fingerprint: normalContributor(
              '11111111-1111-4111-8111-111111111111',
            ),
            reason: 'queue_outbox_unattributed',
          );
          await probe(
            eventId: 'probe-unknown-local',
            local: '99999999-9999-4999-8999-999999999997',
            connection: _oldConnection,
            epoch: 5,
            grant: _oldGrant,
            state: 'pending',
            reason: 'queue_retired_unknown',
          );
          await probe(
            eventId: 'probe-earlier-epoch',
            connection: _oldConnection,
            epoch: 4,
            grant: _oldGrant,
            reason: 'queue_outbox_unattributed',
          );
          await probe(
            eventId: 'probe-current-old-epoch-sealed',
            epoch: 4,
            state: 'pending',
            reason: 'queue_outbox_unattributed',
          );

          // Accepted: the current writer, the original writer and an epoch
          // between the two carrying either grant. All rows stay (the judgement
          // only reads).
          Future<void> expectPassProbe({
            required String eventId,
            String local = _local,
            String connection = _newConnection,
            int epoch = 7,
            String grant = _newGrant,
            String state = 'blocked',
          }) async {
            await insertJournalAndOutbox(
              eventId: eventId,
              local: local,
              connection: connection,
              epoch: epoch,
              grant: grant,
              state: state,
            );
            await expectPass(eventId);
            await removeProbe(eventId);
          }

          await expectPassProbe(eventId: 'probe-current-writer');
          await expectPassProbe(
            eventId: 'probe-middle-current-grant',
            connection: thirdConnection,
            epoch: 6,
          );
          await expectPassProbe(
            eventId: 'probe-middle-original-grant',
            connection: thirdConnection,
            epoch: 6,
            grant: _oldGrant,
          );
          await expectPassProbe(
            eventId: 'probe-original-writer-blocked',
            connection: _oldConnection,
            epoch: 5,
            grant: _oldGrant,
          );
          for (final state in legacyUploadLiveStates) {
            await expectPassProbe(
              eventId: 'probe-original-writer-$state',
              connection: _oldConnection,
              epoch: 5,
              grant: _oldGrant,
              state: state,
            );
          }
          await expectPassProbe(
            eventId: 'probe-middle-writer-pending',
            connection: thirdConnection,
            epoch: 6,
            state: 'pending',
          );
          await expectPassProbe(
            eventId: 'probe-current-writer-pending',
            state: 'pending',
          );
          await expectPassProbe(
            eventId: 'probe-retired-local-pending',
            local: foreignLocal,
            connection: _oldConnection,
            epoch: 5,
            grant: _oldGrant,
            state: 'pending',
          );

          // A foreign v3 item must still be refused.
          await fx.store.db.insert('v3_source_queue', {
            'scope': 'v2:${'f' * 64}',
            'item_id': 'foreign-item-1',
            'source_id': 'r-foreign-1',
            'identity': 'f' * 64,
            'source_state': 'present',
            'delivery': 'pending',
          });
          await expectReject('foreign v3 item', 'queue_v3_unexplained');

          await fx.store.db.delete(
            'v3_source_queue',
            where: 'item_id=?',
            whereArgs: ['foreign-item-1'],
          );
          // A reupload provenance record explains an intermediate scope item.
          final middleScope = v3NormalQueueScope(
            namespace: _namespace,
            owner: _owner,
            local: _local,
            context: {
              ...originalContext,
              'connection_id': thirdConnection,
              'writer_epoch': 6,
              'consent_grant_id': _newGrant,
            },
          );
          await fx.store.db.insert('v3_source_queue', {
            'scope': middleScope,
            'item_id': 'reupload-item-1',
            'source_id': 'r-reupload-1',
            'identity': 'reupload:req-1:3',
            'source_state': 'unavailable',
            'delivery': 'pending',
          });
          await fx.store.setMeta(
            v3ReuploadSourceKey(middleScope, 'reupload-item-1'),
            jsonEncode({
              'source_id': 'r-reupload-1',
              'initial_identity': 'reupload:req-1:3',
              'resolved_identity': null,
              'project_namespace': _namespace,
              'owner': _owner,
              'contributor_fingerprint': _fp,
              'local_dataset_id': _local,
              'dataset_key': _dataset,
              'consent_grant_id': _newGrant,
              'connection_id': thirdConnection,
              'writer_epoch': 6,
            }),
          );
          await expectPass('reupload provenance');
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
    },
  );

  group('Issue 176 ordinary writer origin advance', () {
    Map<String, Object?> originMap(String raw) =>
        (jsonDecode(raw) as Map).cast<String, Object?>();

    test(
      '(가) ordinary Fold shape: one live confirmation moves the origin to the live writer and keeps its identifiers',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        final before = originMap((await fx.originRaw())!);
        expect(before['connection_id'], _foldOldConnection);
        expect(before['writer_epoch'], 330);
        expect(await gate.refreshNow(), isNotNull);

        final after = originMap((await fx.originRaw())!);
        expect(after['grant_id'], _newGrant);
        expect(after['connection_id'], _foldLiveConnection);
        expect(after['writer_epoch'], 337);
        expect(after['revocation_revision'], 1);
        for (final key in [
          'owner_id',
          'dataset_key',
          'local_dataset_id',
          'db_incarnation',
          'contributor_fingerprint',
        ]) {
          expect(after[key], before[key], reason: key);
        }
      },
    );

    test(
      '(가-2) ordinary S20 FE shape: a personal-only official change receipt still advances the origin after live confirmation',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _s20LiveConnection, epoch: 338);
        await fx.seedOrigin(
          connection: _s20OldConnection,
          epoch: 332,
          revision: 0,
        );
        await fx.seedPersonalOnlyReceipt();
        final receipt = await fx.store.meta(sharedScopeChangeRecordKey);
        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        final admission = await SharingWorkAdmission.read(fx.store);
        expect(admission, isNotNull);
        expect(admission!.allowsOrdinaryWriterOriginAdvance, isTrue);
        expect(admission.closesAccountChangeHold, isFalse);

        final before = originMap((await fx.originRaw())!);
        expect(before['connection_id'], _s20OldConnection);
        expect(before['writer_epoch'], 332);
        await gate.refreshNow();

        final after = originMap((await fx.originRaw())!);
        expect(after['grant_id'], _newGrant);
        expect(after['connection_id'], _s20LiveConnection);
        expect(after['writer_epoch'], 338);
        expect(after['revocation_revision'], 0);
        for (final key in [
          'owner_id',
          'dataset_key',
          'local_dataset_id',
          'db_incarnation',
          'contributor_fingerprint',
        ]) {
          expect(after[key], before[key], reason: key);
        }
        expect(await fx.store.meta(sharedScopeChangeRecordKey), receipt);
      },
    );

    test(
      '(가-3) ordinary writer_superseded reconnect advances the origin in one takeover',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(
          connection: _foldLiveConnection,
          epoch: 337,
          active: false,
          inactiveReason: 'gate:writer_superseded',
          denial: 'writer_superseded',
          superseded: true,
        );
        fx.takeoverConnection = _foldOldConnection;
        fx.takeoverEpoch = 339;
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, true);
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();
        expect(gate.writerSuperseded, isTrue);

        final expected = await gate.prepareTakeoverTarget();
        expect(expected, isNotNull, reason: gate.notice);
        expect(
          await gate.requestTakeoverOutcome(expected: expected!),
          TakeoverOutcome.succeeded,
          reason: gate.notice,
        );

        final after = originMap((await fx.originRaw())!);
        expect(after['grant_id'], _newGrant);
        expect(after['connection_id'], _foldOldConnection);
        expect(after['writer_epoch'], 339);
        expect(after['revocation_revision'], 1);
      },
    );

    test(
      '(가-4) closesAccountChangeHold still advances the ordinary origin after live confirmation',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );

        final target = sha256.convert(utf8.encode(_user)).toString();
        final fence = jsonEncode({
          'v': 1,
          'change_id': _change,
          'target_digest': target,
          'remote_disposition': 'pending',
          'remote_scopes': <Object?>[],
          'external_stamp': _oldPolicyHash,
          'fenced_sql_stamp': _oldPolicyHash,
        });
        await fx.store.setMeta(reconfirmationFenceKey, fence);
        await fx.store.db.execute(AuthCommitFence.schema);
        await fx.store.db.insert('auth_authority', {
          'id': 1,
          'format_version': 1,
          'db_incarnation': fx.dbUuid,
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

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(reconfirmationChannel, (call) async {
              if (call.method == 'inspectExistingInstallation') {
                return {'status': 'present', 'installId': _install};
              }
              if (call.method == 'verifyOfficialAccountReconfirmation') {
                return true;
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(reconfirmationChannel, null),
        );
        final personal = await CreationScopeRecord.canonicalizeOwnerDb(
          await LocalDbService.getDbPath(),
        );
        final shared = await CreationScopeRecord.canonicalizeOwnerDb(
          fx.store.path,
        );
        final personalIdentity = await DatabaseFiles.identity(File(personal));
        final sharedIdentity = await DatabaseFiles.identity(File(shared));
        final login = (await fx.auth.readExistingAccountChangeLogin())!;
        final unsigned = <String, Object?>{
          'v': 1,
          'purpose': sameAccountNoCleanupPurpose,
          'operation': _creationOp,
          'change': _change,
          'pending': pendingAccountChangeDigest(fence, const <String, String>{}),
          'dataset': _dataset,
          'target': target,
          'official_epoch': 'e' * 64,
          'local': _local,
          'work': '0',
          'source': '0',
          'installation': _install,
          'pin': reconfirmationDigest('account_change_bound_store', [
            _install,
            fx.dbUuid,
            shared,
            sharedIdentity,
          ]),
          'files': reconfirmationFilesDigest(
            _install,
            personal,
            personalIdentity,
            shared,
            sharedIdentity,
          ),
          'session': SameAccountResolution.loginDigest(login),
          'database': fx.dbUuid,
          'config': 2,
          'prefs_rev': '0',
          'denial': '1',
          'denial_reason': 'writer_superseded',
          'server': '3' * 64,
          'checked_at': _at,
          'confirmed_at': _at,
          'binding_revision': _op,
        };
        final digest = reconfirmationDigest(
          'same_account_resolution_v1',
          unsigned,
        );
        await fx.store.setMeta(
          sameAccountResolutionKey,
          jsonEncode({
            ...unsigned,
            'seal': {'digest': digest, 'mac': '4' * 64},
          }),
        );

        expect(await SameAccountResolution.readCurrent(fx.store), isNotNull);
        final admission = await SharingWorkAdmission.read(
          fx.store,
          foreground: true,
          startSameAccountSharing: true,
        );
        expect(admission, isNotNull);
        expect(admission!.closesAccountChangeHold, isTrue);
        expect(admission.allowsOrdinaryWriterOriginAdvance, isTrue);

        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = originMap((await fx.originRaw())!);
        expect(before['connection_id'], _foldOldConnection);
        expect(before['writer_epoch'], 330);
        expect(
          await gate.refreshForSharingStart(),
          isTrue,
          reason: gate.notice,
        );
        final after = originMap((await fx.originRaw())!);
        expect(after['grant_id'], _newGrant);
        expect(after['connection_id'], _foldLiveConnection);
        expect(after['writer_epoch'], 337);
        expect(after['revocation_revision'], before['revocation_revision']);
      },
    );

    test(
      '(나) the updated origin opens hasOrdinaryAccountChangeWriter while the old one stays closed',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        expect(
          await hasOrdinaryAccountChangeWriter(fx.store, _dataset),
          isFalse,
        );
        await gate.refreshNow();
        expect(
          await hasOrdinaryAccountChangeWriter(fx.store, _dataset),
          isTrue,
        );
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        expect(
          await hasOrdinaryAccountChangeWriter(fx.store, _dataset),
          isFalse,
        );
      },
    );

    test(
      '(나-2) capture retirement accepts the live writer and rejects the prior one',
      () {
        String origin(String connection, int epoch) => jsonEncode({
          'grant_id': _newGrant,
          'owner_id': _owner,
          'dataset_key': _dataset,
          'local_dataset_id': _local,
          'db_incarnation': '5b0e7f3a-4c2d-4e1f-8a9b-000000000abc',
          'revocation_revision': 1,
          'recorded_at': _ordinaryOriginAt,
          'contributor_fingerprint': _fp,
          'connection_id': connection,
          'writer_epoch': epoch,
        });
        final observations = [
          (
            datasetKey: _dataset,
            grantId: _newGrant,
            connectionId: _foldLiveConnection,
            epoch: 337,
          ),
        ];
        bool retire(String? raw) => canRetireCapture(
          raw,
          owner: _owner,
          localDataset: _local,
          observations: observations,
        );
        expect(retire(origin(_foldOldConnection, 330)), isFalse);
        expect(retire(origin(_foldLiveConnection, 337)), isTrue);
        expect(retire(null), isTrue);
      },
    );

    test(
      '(나-3) D422 reconfirmation reader accepts the live writer and rejects the prior one',
      () async {
        final fx = _D422PolicyFixture();
        await fx.setUp(
          inactiveReason: 'gate:writer_superseded',
          explicitDenial: null,
          prefsSuperseded: false,
        );
        addTearDown(fx.tearDown);
        final personal = await _seedAdvancedOriginStuckState(fx);
        final reader = OwnerLegacyIntakeReader(
          personalDbPath: personal,
          authConfig: fx.config,
          documentsDir: fx.dir.path,
          accountRecoveryRoot: Directory('${fx.dir.path}/account-recovery'),
        );
        Future<PostBindReapproval?> read() => PostBindReapproval.read(
          store: fx.store,
          auth: fx.auth,
          record: fx.record,
          username: _user,
          personal: personal,
          reader: reader,
        );
        final lines = <String>[];
        RuntimeDiagnostics.sink = lines.add;
        addTearDown(() => RuntimeDiagnostics.sink = null);
        bool hasDiag(String phase, String code) => lines.any((line) {
          final record =
              jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
                  as Map;
          return record['event'] == 'reconfirmation' &&
              record['phase'] == phase &&
              record['code'] == code;
        });

        // The origin names the live connection at an older writer epoch (6)
        // while the sealed/live context uses epoch 7. Only the exact live
        // writer tuple may pass; an older epoch is refused.
        await fx.store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode(
            _advancedOrigin(
              fx.dbUuid,
              connection: _secondConnection,
              epoch: 6,
            ),
          ),
        );
        lines.clear();
        expect(await read(), isNull);
        expect(hasDiag('maintenanceOrigin', 'maintenance_mismatch'), isTrue);
        expect(
          await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
          isFalse,
        );

        // The origin now names exactly the live writer.
        await fx.store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode(
            _advancedOrigin(
              fx.dbUuid,
              connection: _secondConnection,
              epoch: 7,
            ),
          ),
        );
        lines.clear();
        final advanced = await read();
        if (advanced != null) {
          expect(advanced.kind, PostBindReapprovalKind.maintenance);
        }
        expect(hasDiag('maintenanceOrigin', 'maintenance_match'), isTrue);
        expect(
          await hasReconfirmedAccess(fx.store, fx.record, auth: fx.auth),
          isTrue,
        );
      },
    );

    test(
      '(라) a new local draft records the live writer after the origin advances',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();

        final draft = await LocalCaptureDraft.beforeFetch(
          sharing: SharingStatusService(store: fx.store),
          store: fx.store,
          projectNamespace: _namespace,
        );
        expect(draft.scope, isNotNull);
        expect(draft.scope!.context['connection_id'], _foldLiveConnection);
        expect(draft.scope!.context['writer_epoch'], 337);
        expect(draft.scope!.context['consent_grant_id'], _newGrant);
      },
    );

    test(
      '(마) an origin already equal to the context writes nothing and keeps every byte',
      () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldLiveConnection,
          epoch: 337,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);

        await fx.store.db.execute(
          'CREATE TABLE origin_write_probe (n INTEGER)',
        );
        await fx.store.db.insert('origin_write_probe', {'n': 0});
        await fx.store.db.execute(
          "CREATE TRIGGER origin_update_probe AFTER UPDATE ON meta "
          "WHEN NEW.key='sharing_capture_origin_v1' "
          'BEGIN UPDATE origin_write_probe SET n=n+1; END',
        );
        await fx.store.db.execute(
          "CREATE TRIGGER origin_insert_probe AFTER INSERT ON meta "
          "WHEN NEW.key='sharing_capture_origin_v1' "
          'BEGIN UPDATE origin_write_probe SET n=n+1; END',
        );

        final before = await fx.originRaw();
        await gate.refreshNow();
        final after = await fx.originRaw();
        final writes =
            (await fx.store.db.query(
                  'origin_write_probe',
                  columns: ['n'],
                )).single['n']
                as int;
        expect(writes, 0);
        expect(after, before);
      },
    );

    group('(다) no advance when the live proof or the origin is not eligible', () {
      Future<_OrdinaryWriterFixture> fixtureWithMismatchedServer() async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        fx.liveEpoch = 336;
        return fx;
      }

      test('(다-1) uploadVerified false leaves the raw origin untouched', () async {
        final fx = await fixtureWithMismatchedServer();
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });

      test(
        '(다-2) a failed AccessEvidence.confirm current leaves the raw origin untouched',
        () async {
          final fx = _OrdinaryWriterFixture();
          await fx.setUp();
          addTearDown(fx.tearDown);
          await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
          await fx.seedOrigin(
            connection: _foldOldConnection,
            epoch: 330,
            revision: 1,
          );
          fx.staleSessionAfterBinding = true;
          final gate = fx.makeGate();
          addTearDown(gate.dispose);
          final before = await fx.originRaw();
          await gate.refreshNow();

          expect(fx.statusSubmitted, isTrue);
          expect(fx.checkDataOwnerCalls, greaterThanOrEqualTo(3));
          expect(fx.confirmCurrentCalled, isTrue);
          expect(fx.confirmStackMatched, isTrue);
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getString(processingIdentityKey), isNull);
          expect(await fx.originRaw(), before);
        },
      );

      test(
        '(다-2b) a revoke_pending hold leaves the raw origin untouched',
        () async {
          final fx = _OrdinaryWriterFixture();
          await fx.setUp();
          addTearDown(fx.tearDown);
          await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
          await fx.seedOrigin(
            connection: _foldOldConnection,
            epoch: 330,
            revision: 1,
          );
          await fx.store.setMeta('revoke_pending', '{}');
          final gate = fx.makeGate();
          addTearDown(gate.dispose);
          final before = await fx.originRaw();
          await gate.refreshNow();
          expect(await fx.originRaw(), before);
        },
      );

      test('(다-3) a missing origin is never created', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(exists: false);
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        await gate.refreshNow();
        expect(await fx.originRaw(), isNull);
      });

      test('(다-4) a tombstone keeps its exact bytes', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(override: {'revocation_revision': 1});
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });

      test('(다-5a) an unsealed non-legacy origin keeps its exact bytes', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          override: {
            'grant_id': _newGrant,
            'owner_id': _owner,
            'dataset_key': _dataset,
            'local_dataset_id': _local,
            'db_incarnation': null,
            'revocation_revision': 1,
            'recorded_at': _ordinaryOriginAt,
            'contributor_fingerprint': _fp,
            'connection_id': _foldOldConnection,
            'writer_epoch': 330,
          },
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });

      test('(다-5b) a legacy-adoption origin promotes only db_incarnation', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          override: {
            'grant_id': _newGrant,
            'owner_id': _owner,
            'dataset_key': _dataset,
            'local_dataset_id': _local,
            'db_incarnation': null,
            'revocation_revision': 1,
            'recorded_at': _ordinaryOriginAt,
            'contributor_fingerprint': _fp,
            'connection_id': _foldOldConnection,
            'writer_epoch': 330,
          },
        );
        await fx.store.setMeta(
          'creation_receipt',
          jsonEncode({
            'v': 2,
            'creator': 'legacy-adoption',
            'operation': 'legacy_never_bound_row_D244',
            'created_at': _at,
            'creationOperationId': _creationOp,
            'installationId': _install,
            'dbUuid': fx.dbUuid,
            'logicalStore': fx.sharedPath,
            'phase': 'activated',
            'revision': 1,
            'activation': null,
          }),
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = originMap((await fx.originRaw())!);
        await gate.refreshNow();
        final after = originMap((await fx.originRaw())!);
        expect(after['db_incarnation'], fx.dbUuid);
        expect(after['connection_id'], before['connection_id']);
        expect(after['writer_epoch'], before['writer_epoch']);
        expect(after['recorded_at'], before['recorded_at']);
      });

      test('(다-6) a different origin grant keeps its exact bytes', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          grant: _oldGrant,
          connection: _foldOldConnection,
          epoch: 330,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });

      test('(다-7) the same writer epoch keeps its exact bytes', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _foldOldConnection,
          epoch: 337,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });

      test('(다-8) an older live epoch keeps its exact bytes', () async {
        final fx = _OrdinaryWriterFixture();
        await fx.setUp();
        addTearDown(fx.tearDown);
        await fx.seedLive(connection: _foldLiveConnection, epoch: 337);
        await fx.seedOrigin(
          connection: _s20OldConnection,
          epoch: 338,
          revision: 1,
        );
        final gate = fx.makeGate();
        addTearDown(gate.dispose);
        final before = await fx.originRaw();
        await gate.refreshNow();
        expect(await fx.originRaw(), before);
      });
    });
  });
}

/// Minimal path_provider stand-in for the retained cloud reader, which resolves
/// the documents directory inside `OwnerLegacyIntakeReader`.
class _D422TestPathProvider extends PathProviderPlatform {
  _D422TestPathProvider(this._dir);
  final String _dir;

  @override
  Future<String?> getApplicationDocumentsPath() async => _dir;

  @override
  Future<String?> getApplicationSupportPath() async => _dir;

  @override
  Future<String?> getTemporaryPath() async => _dir;
}
