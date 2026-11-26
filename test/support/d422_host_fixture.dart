import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart' show DatabaseFiles;
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_intake.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_execution.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;

import '../community/ownership/common_status_test.dart' as ownwire;
import '../community/v3/upload_test.dart' as v3wire;

class D422FixtureStorage extends FlutterSecureStorage {
  bool stopAfterTag = false;

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    await super.write(
      key: key,
      value: value,
      iOptions: iOptions,
      aOptions: aOptions,
      lOptions: lOptions,
      webOptions: webOptions,
      mOptions: mOptions,
      wOptions: wOptions,
    );
    if (stopAfterTag &&
        key == CommunityAuthService.sessionKey &&
        value != null &&
        (jsonDecode(value) as Map)['login_instance'] != null) {
      stopAfterTag = false;
      throw StateError('fixture interruption after secure login tag');
    }
  }
}

class D422HostFixture {
  static const user = 'fixture_user';
  static const member = '12345';
  static const owner = '550e8400-e29b-41d4-a716-446655440000';
  static const sid = 'a038b300-7dbb-4e58-9966-2c15cb8e29bf';
  static const connection = '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8';
  static const grant = 'e6e2fbb3-04ae-49b3-8ab0-1be4b4738152';
  static const change = '4fbe1e31-4043-4efd-ae9a-01ae6cbfca11';
  static const op = '0f8fad5b-d9cb-469f-a165-70867728950e';
  static const receiptKey = '$reconfirmationReceiptPrefix$op';
  static const at = '2026-11-26T00:00:00.000Z';
  final policyHash = 'a' * 64;
  final dataset = datasetKeyForOfficialId(user);
  final fingerprint = normalContributor(owner);
  final CommunityAuthConfig config = CommunityAuthConfig.validate(
    url: 'https://fixture.example',
    key: 'fixture',
  );
  String get namespace => projectNamespace(config.supabaseUrl);
  final storage = D422FixtureStorage();
  late final auth = CommunityAuthService(
    config: config,
    client: client,
    storage: storage,
  );
  bool otherDevice = false;
  Future<void> Function()? onStatus;
  final requests = <String>[];
  late final MockClient client = MockClient((request) async {
    final path = request.url.path;
    requests.add(path);
    if (path == '/auth/v1/user') {
      return http.Response(
        jsonEncode({
          'id': owner,
          'identities': [
            {
              'provider': 'kakao',
              'identity_data': {'sub': member},
            },
          ],
        }),
        200,
      );
    }
    expect(path, '/functions/v1/community-account/status');
    expect(request.method, 'POST');
    expect(jsonDecode(request.body)['connection_id'], connection);
    await onStatus?.call();
    return http.Response(
      jsonEncode({
        'protocol': 1,
        'gate': {
          'kakao': true,
          'consent': true,
          'can_enter': true,
          'reasons': [],
        },
        'policy': {'required_version': 'p1', 'consent_text_sha256': policyHash},
        'consent': {
          'state': 'active',
          'grant_id': grant,
          'policy_version': 'p1',
          'consent_text_sha256': policyHash,
          'granted_at': at,
        },
        'contributor': {'status': 'active'},
        'official_account': {'dataset_key': dataset},
        'connection': {
          'status': otherDevice ? 'superseded' : 'active',
          'writer_epoch': 5,
          'bound_to_current_session': true,
          'dataset_key': dataset,
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        },
        'account': {
          'fingerprint': fingerprint,
          'hidden_reason': [],
          'recovery_required': false,
          'recovery_epoch': null,
          'eligibility_revision': '0',
          'consent_epoch': 1,
        },
        'server_time': DateTime.now().toUtc().toIso8601String(),
        'ingest': {
          'contracts': [3],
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
      }),
      200,
    );
  });
  List<int> key = List<int>.generate(32, (i) => i);
  String mac(String digest) =>
      Hmac(sha256, key).convert(utf8.encode(digest)).toString();

  Future<void> seed(CommunityStore store) async {
    CommunityAuthService.instance = auth;
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: user,
      AppPrefsKeys.officialSessionEpoch: 'fixture-epoch',
      AppPrefsKeys.sharingSelected: true,
      AppPrefsKeys.sharingHadValidConsent: true,
      DirectKakaoOwner.prefsMemberIdKey: member,
      'native_config_generation': 2,
    });
    final claims = base64UrlEncode(
      utf8.encode(
        jsonEncode({
          'iss': '${config.supabaseUrl}/auth/v1',
          'sub': owner,
          'session_id': sid,
          'exp': 4102444800,
        }),
      ),
    );
    FlutterSecureStorage.setMockInitialValues({
      StandaloneAuthService.sessionStorageKey: const OfficialSession(
        token: 'fixture',
        username: user,
        epoch: 'fixture-epoch',
        cookies: {'JSESSIONID': 'fixture'},
      ).encode(),
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': owner,
        'kakao_id': member,
        'connected_at': at,
        'access_token': 'fixture.$claims.signature',
        'refresh_token': 'fixture-refresh',
        'expires_at': 4102444800,
      }),
      'local_owner_kakao_accepted_v1': jsonEncode({
        'member': member,
        'id_token': 'fixture',
        'access_token': 'fixture',
        'nonce': 'fixture',
        'expires_at': 4102444800000,
      }),
      'community_connection_v1': jsonEncode({
        'v': 1,
        'connection_id': connection,
        'connection_secret': 'fixture',
        'dataset_key': dataset,
        'project_namespace': namespace,
        'writer_epoch': 5,
      }),
      'community_consent_history_v1:$fingerprint': jsonEncode({
        'grant_id': grant,
        'last_g1': {'member': member, 'dataset': dataset},
      }),
    });
    const local = '607b9308-af31-4747-9644-4f3e7b1217a5';
    final before = {
      'id': 1,
      'state': 'active',
      'inactive_reason': null,
      'contributor_fingerprint': fingerprint,
      'connection_id': connection,
      'writer_epoch': 5,
      'dataset_key': dataset,
      'consent_grant_id': grant,
      'policy_version': 'p1',
      'consent_text_sha256': policyHash,
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
      'verified_at': at,
    };
    final after = {
      ...before,
      'state': 'inactive',
      'inactive_reason': 'official_account_change',
    };
    await store.db.insert('context', {
      ...after,
      'inactive_reason': 'gate:kakao_required',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await store.setMeta('local_dataset_id', local);
    await store.setMeta('access_denial_revision_v1', '10');
    await store.setMeta('access_explicit_denial_v1', 'kakao_required');
    await store.setMeta('last_status_work_at', at);
    await store.setMeta(
      'v3_activation:$owner/$dataset',
      jsonEncode({'since': at, 'contributor_fingerprint': fingerprint}),
    );
    await store.setMeta(
      reconfirmationFenceKey,
      jsonEncode({
        'v': 1,
        'change_id': change,
        'target_digest': sha256.convert(utf8.encode(user)).toString(),
        'remote_disposition': 'pending',
        'remote_scopes': [
          {
            'owner': owner,
            'namespace': namespace,
            'context': before,
            'history': [
              {
                'account': fingerprint,
                'grant': grant,
                'member': member,
                'dataset': dataset,
              },
            ],
          },
        ],
        'external_stamp': 'b' * 64,
        'fenced_sql_stamp': 'c' * 64,
      }),
    );
    await store.setMeta(
      receiptKey,
      jsonEncode({
        'v': 1,
        'operation_id': op,
        'owner': newUuidV4(),
        'generation': '0',
        'effects': [
          {
            'effect': 'deactivated',
            'before': before,
            'after': after,
            'before_dataset': local,
            'after_dataset': local,
          },
        ],
      }),
    );
    await store.db.insert('source_journal', {
      'event_id': newUuidV4(),
      'project_namespace': namespace,
      'local_dataset_id': local,
      'dataset_key': dataset,
      'source_report_id': 'fixture',
      'source_revision': 1,
      'event_type': 'observation',
      'captured_at': at,
      'capture_trigger': 'fixture',
      'schema_version': 1,
      'parser_version': 1,
      'payload_json': '{}',
      'payload_sha256': sha256.convert(utf8.encode('{}')).toString(),
      'eligible': 1,
      'contributor_fingerprint': fingerprint,
      'connection_id': connection,
      'writer_epoch': 5,
      'consent_grant_id': grant,
    });
  }

  Future<ReconfirmationExecution> choose({
    required CommunityStore store,
    required OwnerLegacyIntakeReader reader,
    required String personal,
    required String install,
    required String nativePin,
  }) async {
    final local = await reader.readReconfirmation(store.path, personal, user);
    final seen =
        await ReconfirmationStatusReader(
          origin: config.supabaseUrl,
          publicKey: config.publishableKey,
          client: client,
        ).read(
          bearer: 'fixture',
          binding: local.sql.binding,
          current: () async => true,
        );
    final original = Map<String, Object?>.of(local.sql.original)
      ..remove('history');
    final record = await ReconfirmationRecord.seal({
      'v': 1,
      'purpose': reconfirmationKey,
      'action': 'keep_current_connection',
      'confirmation_id': newUuidV4(),
      'confirmed_at': seen.receivedAt.toIso8601String(),
      'original': original,
      'subject': {
        ...local.sql.subject,
        'installation': install,
        'native_pin': nativePin,
        'files': reconfirmationFilesDigest(
          install,
          personal,
          local.personalIdentity,
          store.path,
          await DatabaseFiles.identity(File(store.path)),
        ),
        'personal': reconfirmationDigest('personal', [
          local.personalIdentity,
          local.externalDigest,
        ]),
        'login': local.loginDigest,
      },
      'baseline': {'external': local.externalDigest, 'sql': local.sql.digest},
      'server': {
        'origin': reconfirmationDigest('origin', seen.origin),
        'connection': reconfirmationDigest('connection', seen.connection),
        'permissions': seen.digest,
        'server_time': seen.serverTime.toIso8601String(),
        'received_at': seen.receivedAt.toIso8601String(),
        'session': local.loginDigest,
      },
    });
    await store.db.transaction(
      (tx) => reader.recordReconfirmationInTransaction(
        tx,
        baseline: local,
        record: record,
        fresh: () => seen.age < communityGateFreshMaxAge,
      ),
    );
    return ReconfirmationExecution.open(
      shared: store.path,
      record: record,
      scopeRoot: store.creationScopeRoot,
      reader: reader,
    );
  }

  Future<void> seedPersonalSource(CommunityStore store) async {
    final personal = await LocalDbService.db;
    final journal = (await store.db.query('source_journal')).single;
    const sourceId = 'SPP-2611-0000001';
    final detail = prepareRawDetail({
      'result': {'C_NO': sourceId, 'synthetic': 'saved legacy detail'},
    });
    await personal.insert('reports', {'ID': sourceId});
    await personal.insert('report_detail_raw', {
      'ID': sourceId,
      'raw_zlib': compressRawDetail(detail.canonical),
      'raw_sha256': detail.sha256,
      'raw_size': detail.canonical.length,
      'fetched_at': at,
      'source': 'crawl',
    });
    final fields = (await personal.query(
      'reports',
      where: 'ID=?',
      whereArgs: [sourceId],
    )).single;
    final snapshot = rawSnapshot(
      utf8.decode(detail.canonical),
      at,
      'crawl',
      fields,
    );
    await store.db.update(
      'source_journal',
      {
        'source_report_id': sourceId,
        'capture_trigger': 'realtime',
        'personal_save_state': 'saved',
        'raw_event_json': jsonEncode(snapshot),
      },
      where: 'event_id=?',
      whereArgs: [journal['event_id']],
    );
    await LocalDbService.closeDb();
  }

  Future<void> uploadRetainedSource(
    CommunityStore store,
    CommunityGate gate,
  ) async {
    final sharing = SharingStatusService(
      serverCheck: () async => (await gate.requireFreshSharing()).canEnter
          ? SharingServerDecision.allowed
          : SharingServerDecision.denied,
    );
    final context = (await store.activeContext())!;
    final authIdentity = (await auth.workLogIdentity())!;
    final server = v3wire.Api()..receiptState = 'published';
    final packets = <http.Request>[];
    final network = MockClient((request) async {
      final route = request.url.path.split('/functions/v1/').last;
      if (route == 'community-account/status') {
        return http.Response(
          jsonEncode({'account_upload': ownwire.allowedCtl('8')}),
          200,
        );
      }
      if (route == 'community-ingest-v3/ownership-status') {
        return http.Response(jsonEncode(ownwire.page()), 200);
      }
      final isBatch = route == 'community-ingest-v3';
      if (isBatch) packets.add(request);
      final body =
          jsonDecode(
                utf8.decode(
                  isBatch ? gzip.decode(request.bodyBytes) : request.bodyBytes,
                ),
              )
              as Map<String, Object?>;
      return http.Response(
        jsonEncode(await server.post(route, body, compressed: isBatch)),
        200,
      );
    });
    final api = V3Http(
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: network,
      token: ({rejected}) => auth.getAccessToken(),
      current: () async => true,
      sendGate: () async => true,
    );
    final now = DateTime.now().toUtc();
    final runtime = V3AppRuntime.forTesting(
      auth: auth,
      identity: authIdentity,
      client: network,
      api: api,
      store: store,
      sharing: sharing,
      testUploadSession: () async => IssuedUploadSession.fromJson({
        'protocol': 3,
        'purpose': 'upload',
        'session_id': newUuidV4(),
        'key_id': newUuidV4(),
        'account_id': owner,
        'policy_version': 'p1',
        'issued_at': now.toIso8601String(),
        'renew_after': now.add(const Duration(minutes: 20)).toIso8601String(),
        'expires_at': now.add(const Duration(minutes: 30)).toIso8601String(),
        'upload_scope': {
          'account_id': owner,
          'dataset_key': dataset,
          'connection_id': connection,
          'consent_grant_id': grant,
          'consent_epoch': 1,
          'writer_epoch': 5,
          'policy_version': 'p1',
        },
      }),
    );
    final lease = 'fixture:${newUuidV4()}';
    expect(
      await store.acquireLease('upload', lease, const Duration(minutes: 2)),
      isTrue,
    );
    try {
      final result = await runtime.upload(
        context,
        '2.7.8',
        'recovery',
        ownsLease: () async => throw StateError('normal native guard required'),
        leaseOwner: lease,
      );
      expect(
        result['acked'],
        1,
        reason: 'same-file normal V3 upload result $result',
      );
      expect(packets, hasLength(1));
      expect(server.sent.single['connection_id'], connection);
      final receipts = await store.db.query(
        'v3_client_state',
        where: "key GLOB 'receipt:*'",
      );
      expect(receipts, isNotEmpty);
      expect(
        receipts.any(
          (row) => (row['value'] as String).contains(
            '44444444-4444-4444-8444-444444444444',
          ),
        ),
        isTrue,
      );
    } finally {
      await store.releaseLease('upload', lease);
      network.close();
      await LocalDbService.closeDb();
    }
  }
}
