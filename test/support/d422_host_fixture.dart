import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/update_requirement.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/reconfirmation/reconfirmation_record.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/source_queue.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/official_session.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;

import '../community/fake_account.dart' show takeoverFixtureTarget;
import '../community/ownership/common_status_test.dart' as ownwire;
import '../community/v3/upload_test.dart' as v3wire;

class D422FixtureStorage extends FlutterSecureStorage {
  bool stopAfterTag = false;

  bool stopBeforeConnectionRemoval = false;
  Future<void> Function()? beforeSessionRead;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (key == CommunityAuthService.sessionKey) await beforeSessionRead?.call();
    return super.read(
      key: key, iOptions: iOptions, aOptions: aOptions, lOptions: lOptions,
      webOptions: webOptions, mOptions: mOptions, wOptions: wOptions,
    );
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (stopBeforeConnectionRemoval && key == 'community_connection_v1') {
      stopBeforeConnectionRemoval = false;
      throw StateError('fixture interruption before old connection removal');
    }
    await super.delete(
      key: key, iOptions: iOptions, aOptions: aOptions, lOptions: lOptions,
      webOptions: webOptions, mOptions: mOptions, wOptions: wOptions,
    );
  }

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
  D422HostFixture({this.immediateDenial = false, this.initialEpoch = 5})
    : respondingEpoch = initialEpoch;

  final bool immediateDenial;
  final int initialEpoch;
  String get denialReason =>
      immediateDenial ? 'reauth_required' : 'kakao_required';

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
  bool statusForbidden = false;
  String respondingConnection = connection;
  int respondingEpoch;
  String? respondingDataset;
  bool statusWithoutConnection = false;
  Future<http.Response> Function(http.Request)? connectionRegistration;
  Future<http.Response> Function(http.Request)? accountChangeRoute;
  Future<http.Response> Function(http.Request)? ownershipStatusRoute;
  DateTime Function()? serverClock;
  bool requireFreshStatusHeader = true;
  bool currentSessionBound = true;
  bool consentRevoked = false;
  bool ownershipBlocked = false;
  Future<void> Function()? onStatus;
  int? maintenanceStatusCode;
  String? echoConnection;
  Map<String, String> statusHeaders = const {};
  Map<String, Object?>? statusNotice;
  final requests = <String>[];
  late final MockClient client = MockClient((request) async {
    final path = request.url.path;
    requests.add(path);
    if (path == '/auth/v1/token' && maintenanceStatusCode == 401) {
      return http.Response('{"error":"service_unavailable"}', 503);
    }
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
    if (const {
          '/functions/v1/community-account/account-change-check',
          '/functions/v1/community-account/account-change-finish',
          '/functions/v1/community-account/account-change-inquiry',
        }.contains(path) &&
        accountChangeRoute != null) {
      return accountChangeRoute!(request);
    }
    if (path == '/functions/v1/community-account/connections' &&
        connectionRegistration != null) {
      return connectionRegistration!(request);
    }
    if (path == '/functions/v1/community-ingest-v3/ownership-status' &&
        ownershipStatusRoute != null) {
      return ownershipStatusRoute!(request);
    }
    expect(path, '/functions/v1/community-account/status');
    expect(request.method, 'POST');
    if (requireFreshStatusHeader && !statusWithoutConnection) {
      expect(request.headers['cache-control'], 'no-cache, no-store');
    }
    final requestedConnection = jsonDecode(request.body)['connection_id'];
    final takeoverTargetRead = otherDevice &&
        requestedConnection == null &&
        request.headers['cache-control'] == 'no-cache, no-store';
    if (!takeoverTargetRead) {
      expect(requestedConnection, statusWithoutConnection ? null : respondingConnection);
    }

    await onStatus?.call();
    if (maintenanceStatusCode case final code?) {
      return http.Response('{}', code, headers: statusHeaders);
    }
    if (statusForbidden) {
      return http.Response('{"code":"kakao_required"}', 403);
    }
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
          'state': consentRevoked ? 'revoked' : 'active',
          'grant_id': grant,
          'policy_version': 'p1',
          'consent_text_sha256': policyHash,
          'granted_at': at,
        },
        'contributor': {'status': 'active'},
        'official_account': {
          'dataset_key': statusWithoutConnection ? null : respondingDataset ?? dataset,
        },
        if (otherDevice)
          'active_writer': {'target_token': takeoverFixtureTarget},
        'connection': statusWithoutConnection
            ? null
            : {
                if (echoConnection != null) 'connection_id': echoConnection,
                'status': otherDevice ? 'superseded' : 'active',
                'writer_epoch': respondingEpoch,
                'bound_to_current_session': currentSessionBound,
                'last_accepted_revision': 2468,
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
        'server_time': (serverClock ?? DateTime.now)().toUtc().toIso8601String(),
        if (statusNotice != null) ...{
          'client_notice': statusNotice,
          'client_requirement': {
            'min_version': {'pc': null, 'mobile': '2.7.0'},
            'url': {'pc': null, 'mobile': playStoreUrl},
            'message': 'Fixture requirement',
            'enforce_from': '2026-11-26T15:35:03.331Z',
          },
        },
        'ingest': {
          'contracts': [2, 3],
          'paused': false,
        },
        'account_upload': {
          'state': ownershipBlocked ? 'blocked' : 'allowed',
          'reason': ownershipBlocked ? 'ownership_conflict' : null,
          'inquiry_id': ownershipBlocked ? 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ' : null,
          'revision': '0',
          'blocked_at': ownershipBlocked ? at : null,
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
      headers: {'content-type': 'application/json; charset=utf-8', ...statusHeaders},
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
      AppPrefsKeys.standalonePassword: 'fixture',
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
        'writer_epoch': initialEpoch,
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
      'writer_epoch': initialEpoch,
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
      'inactive_reason': reconfirmationInactiveReason(denialReason),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await store.setMeta('local_dataset_id', local);
    await store.setMeta('access_denial_revision_v1', '10');
    await store.setMeta('access_explicit_denial_v1', denialReason);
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
      'writer_epoch': initialEpoch,
      'consent_grant_id': grant,
    });
  }

  Future<void> seedPersonalSource(CommunityStore store, {String? newReport}) async {
    final personal = await LocalDbService.db;
    final sourceId = newReport ?? 'SPP-2611-0000001';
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
    if (newReport != null) {
      final sharing = SharingStatusService(store: store);
      final origin = await sharing.readLocalCaptureOrigin();
      final observation = await capture(
        {'report_number': sourceId, 'processing_status': '수용'},
        sourceReportId: sourceId, trigger: 'realtime', store: store,
        rawDetailSnapshot: snapshot,
        scope: await UploadScope.localDraft(
          projectNamespace: namespace, store: store,
          sharing: sharing, origin: origin,
        ),
      );
      expect(observation.eventId, isNotNull);
      await markPersonalSave(observation.eventId, true, store: store);
      await LocalDbService.closeDb();
      return;
    }
    final journal = (await store.db.query('source_journal')).single;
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

  // DEVICE-B3-META-neon.md provides the stored key set and field shapes,
  // but never the original values. Keep this cohort separate from the small
  // protocol fixtures. The host still uploads just one representative report.
  Future<void> seedS20MetaBeforeApproval(CommunityStore store) async {
    for (final sql in backfillSchema) {
      await store.db.execute(sql);
    }
    final local = await store.localDatasetId();
    await SqlV3State(store.db, namespace).initialize();
    await V3SourceQueue(
      store.db,
      namespace,
      current: (_) async => true,
    ).initialize();
    final now = DateTime.parse(at).add(const Duration(microseconds: 123456));
    await store.transaction((tx) async {
      final batch = tx.batch();
      for (final item in {
        'client_notice': jsonEncode({
          'level': 'info',
          'message': 'fixture notice',
          'min_version': <String, Object?>{},
          'url': <String, Object?>{},
          'deadline': null,
        }),
        'fine_estimate_resend_done': 'fixture-version',
        'ingest_status': jsonEncode({'ingest': {'raw_policy_version': 'v3'}}),
        'last_status_work_at': now.toIso8601String(),
        'manifest_scope': '$dataset:$initialEpoch',
        'next_revision': '2469',
        'progress_report.last': jsonEncode({'at': at, 'blocks': <Object?>[]}),
        'progress_report.result': jsonEncode({
          'at': now.millisecondsSinceEpoch,
          'status': 'skipped',
          'detail': 'fixture',
        }),
        'raw_backfill': jsonEncode({
          'run_id': '$at-fixture',
          'state': 'holds',
          'phase': 'finish',
          'reason': null,
          'contract': 3,
          'dataset_key': dataset,
          'contributor_fingerprint': fingerprint,
          'local_dataset_id': local,
          'connection_id': connection,
          'consent_grant_id': grant,
          'writer_epoch': initialEpoch,
          'cursor': null,
          'listing_complete': true,
          'parser_target': 'fixture',
          'next_attempt_at': null,
          'run_started_at': 0,
          'updated_at': 0,
          'stats': <String, int>{},
          'failure_counts': <String, int>{},
          'failures': <String, Object?>{},
          'holds': <String, Object?>{},
          'transient_failures': 0,
        }),
        'raw_backfill_pace': jsonEncode({'day': '2026-11-26', 'fg': 1, 'bg': 2}),
        'raw_backfill_progress_call': jsonEncode({
          'day': '2026-11-26',
          'at': now.millisecondsSinceEpoch ~/ 1000,
          'key': jsonEncode(['holds', 'finish', null, 'ok', false, false, true]),
        }),
        'v3_status:$fingerprint': jsonEncode({
          'context': await store.context(tx),
          'counts': {'acked': 2468},
          'acked_at': at,
          'next_retry_at': null,
        }),
      }.entries) {
        batch.insert('meta', {
          'key': item.key,
          'value': item.value,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (var i = 0; i < 2468; i++) {
        batch.insert('meta', {'key': 'raw_receipt:${newUuidV4()}', 'value': 'stored'});
      }
      await batch.commit(noResult: true);
    });
  }

  Map<String, Object?> s20CaptureOrigin(String? database, String local) => {
    'grant_id': grant,
    'owner_id': owner,
    'dataset_key': dataset,
    'local_dataset_id': local,
    'db_incarnation': database,
    'revocation_revision': 0,
    'recorded_at': at,
    'contributor_fingerprint': fingerprint,
    'connection_id': connection,
    'writer_epoch': initialEpoch,
  };

  Future<void> uploadRetainedSource(
    CommunityStore store,
    CommunityGate gate, {
    bool initialOwnership = false,
    String expectedConnection = connection,
    int? expectedEpoch,
    int expectedReports = 1,
    SharingStatusService? workerSharing,
    Future<void> Function()? beforeSubmit,
  }) async {
    final epoch = expectedEpoch ?? initialEpoch;
    final sharing = workerSharing ?? SharingStatusService(
      serverCheck: () async => (await gate.requireFreshSharing()).canEnter
          ? SharingServerDecision.allowed
          : SharingServerDecision.denied,
    );
    final context = (await store.activeContext())!;
    final authIdentity = (await auth.workLogIdentity())!;
    final server = v3wire.Api()..receiptState = 'published';
    final packets = <http.Request>[];
    final control = ownwire.allowedCtl(initialOwnership ? '0' : '8');
    final ownership = initialOwnership
        ? {...ownwire.page(rev: '0', account: control), 'latest_resolution': null}
        : ownwire.page();
    final network = MockClient((request) async {
      final route = request.url.path.split('/functions/v1/').last;
      if (route == 'community-account/status') {
        return http.Response(
          jsonEncode({'account_upload': control}),
          200,
        );
      }
      if (route == 'community-ingest-v3/ownership-status') {
        return http.Response(jsonEncode(ownership), 200);
      }
      final isBatch = route == 'community-ingest-v3';
      if (isBatch) {
        await beforeSubmit?.call();
        packets.add(request);
      }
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
          'connection_id': expectedConnection,
          'consent_grant_id': grant,
          'consent_epoch': 1,
          'writer_epoch': epoch,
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
        expectedReports,
        reason: 'same-file normal V3 upload result $result',
      );
      if (expectedReports == 1) expect(packets, hasLength(1));
      expect(server.sent, isNotEmpty);
      for (final batch in server.sent) {
        expect(batch['connection_id'], expectedConnection);
        expect(batch['writer_epoch'], epoch);
      }
      expect(
        server.sent.expand((batch) => batch['events'] as List),
        hasLength(expectedReports),
      );
      final receipts = await store.db.query(
        'v3_client_state',
        where: "key GLOB 'receipt:*'",
      );
      for (final event in server.sent.expand((batch) => batch['events'] as List)) {
        final receipt = receipts.singleWhere((row) =>
            row['key'] == "receipt:${(event as Map)['event_id']}");
        final validated = jsonDecode(receipt['value'] as String) as Map;
        expect(validated['_validated'], isTrue);
        expect(validated['state'], 'published');
      }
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
