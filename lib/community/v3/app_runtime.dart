import 'dart:convert';
import 'dart:typed_data';
import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/raw_detail.dart';
import '../../services/work_log.dart';
import '../attestation/attestation_issue.dart';
import '../attestation/handshake.dart';
import '../attestation/session_contract.dart';
import '../capture/raw_ingest.dart';
import '../community_store.dart';
import '../gate/community_account_client.dart';
import 'client.dart';
import 'persistence.dart';
import 'upload.dart';
import 'wire.dart';

const v3CloudProject = int.fromEnvironment(
  'PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER',
);

class V3AppRuntime {
  V3AppRuntime._(this.auth, this.identity, this.client, this.api, this.store);
  final CommunityAuthService auth;
  final ({String owner, String loginEpoch}) identity;
  final http.Client client;
  final V3Http api;
  final CommunityStore store;
  static const provider = AndroidAttestationProvider();
  Future<bool> Function() scopeCurrent = () async => true;
  static Future<V3AppRuntime> open() async {
    if (v3CloudProject <= 0) {
      throw const V3Failure('attestation_configuration_error', retryable: true);
    }
    final auth = CommunityAuthService.instance,
        identity = await CommunityAuthService.instance.workLogIdentity();
    if (identity == null) throw const V3Failure('needs_auth', retryable: false);
    final client = http.Client();
    final config = CommunityAuthConfig.fromEnvironment;
    final api = V3Http(
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: client,
      current: () async => await auth.workLogIdentity() == identity,
      token: ({String? rejected}) async =>
          (await auth.getAccessTokenResult(rejected: rejected)).accessToken,
    );
    return V3AppRuntime._(
      auth,
      identity,
      client,
      api,
      await CommunityStore.open(),
    );
  }

  Future<Map<String, Object?>> prove(
    String purpose, {
    CommunityPolicy? policy,
    Map<String, Object?>? context,
  }) async {
    final lease = newUuidV4();
    if (!await store.acquireLease(
      'v3-attestation',
      lease,
      const Duration(minutes: 5),
    )) {
      throw const V3Failure('attestation_busy', retryable: true);
    }
    try {
      final info = await provider.deviceInfo();
      final response = await WorkLog.track(
        WorkCategory.attestation,
        WorkStage.attestation,
        () =>
            AttestationHandshake(
              provider: provider,
              transport: api,
              pending: const SecureAttestationPending(),
              current: () async =>
                  await auth.workLogIdentity() == identity &&
                  await scopeCurrent() &&
                  await store.renewLease(
                    'v3-attestation',
                    lease,
                    const Duration(minutes: 5),
                  ),
              delay: (d) => Future<void>.delayed(d),
            ).run(
              nonceScope: {
                'purpose': purpose,
                'account_id': identity.owner,
                'policy_version': policy?.version,
                'policy_sha256': policy?.consentTextSha256,
                'connection_id': context?['connection_id'],
                'dataset_key': context?['dataset_key'],
              },
              authGeneration: identity.loginEpoch,
              cloudProjectNumber: v3CloudProject,
              device: {
                for (final k in [
                  'manufacturer',
                  'model',
                  'android_release',
                  'sdk',
                  'security_patch',
                ])
                  k: info[k],
              },
              maxAttempts: 2,
            ),
      );
      await AttestationIssueStore.save(identity.owner, null);
      return response;
    } on V3Failure catch (e) {
      await AttestationIssueStore.save(
        identity.owner,
        AttestationIssue(
          code: e.code,
          reason: e.reason,
          retryable: e.retryable,
        ),
      );
      rethrow;
    } finally {
      await store.releaseLease('v3-attestation', lease);
    }
  }

  static Future<String> consentProof(CommunityPolicy policy) async {
    final runtime = await open();
    try {
      return (await runtime.prove('consent', policy: policy))['proof_id']
          as String;
    } finally {
      runtime.client.close();
    }
  }

  Future<Map<String, int>> upload(
    Map<String, Object?> context,
    String version,
    String trigger, {
    required Future<bool> Function() ownsLease,
  }) async {
    final local = await store.localDatasetId();
    final scope = v3StateScope(
      owner: identity.owner,
      dataset: context['dataset_key'],
      local: local,
    );
    final state = SqlV3State(store.db, scope);
    await state.initialize();
    Future<bool> current() async {
      if (!await ownsLease()) return false;
      if (await auth.workLogIdentity() != identity ||
          await store.localDatasetId() != local) {
        return false;
      }
      final now = await store.activeContext();
      return now != null &&
          [
            'dataset_key',
            'connection_id',
            'consent_grant_id',
            'writer_epoch',
            'contributor_fingerprint',
          ].every((k) => now[k] == context[k]);
    }

    scopeCurrent = current;
    final remote = await api.post('community-account/status', {
      'protocol': 1,
      'connection_id': context['connection_id'],
    });
    final allowed = remote['upload_allowed'];
    if (allowed is! Map ||
        allowed['can_upload_batch'] is! Map ||
        (allowed['can_upload_batch'] as Map)['allowed'] != true) {
      throw const V3Failure('blocked_gate', retryable: false);
    }
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    // The ordinary uploader already owns the upload lease and fresh gate. Server
    // session issuance rechecks consent/writer/capability; no local gate bypass.
    final rows = await (await LocalDbService.db).rawQuery(
      'SELECT r.*, d.raw_zlib, d.raw_sha256, d.fetched_at, d.source FROM reports r JOIN report_detail_raw d ON d.ID=r.ID ORDER BY r.ID LIMIT 10',
    );
    final inputs = <Map<String, Object?>>[];
    for (final row in rows) {
      final bytes = decompressAndVerifyRawDetail(
        Uint8List.fromList((row['raw_zlib'] as List).cast<int>()),
        row['raw_sha256'] as String,
      );
      final snapshot = rawSnapshot(
        utf8.decode(bytes),
        row['fetched_at'] as String,
        row['source'] as String,
        row,
      );
      inputs.add({
        'event_type': 'completed_observation',
        'source_system': 'safetyreport',
        'source_report_id': row['ID'] as String,
        'captured_at': DateTime.now().toUtc().toIso8601String(),
        ...snapshot,
        'supplement_sha256': v3Hash(snapshot['supplement']),
        'metadata': {
          'collection_purpose': 'stored_backfill',
          'freshly_fetched': false,
          'original_client_version': null,
          'collected_at': row['fetched_at'],
        },
      });
    }
    return V3Upload(
      api: api,
      state: state,
      current: current,
      session: () async {
        final issued = IssuedUploadSession.fromJson(
          await prove('upload', context: context),
        );
        if (issued.scope.fields['account_id'] != identity.owner ||
            [
              'dataset_key',
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ].any((k) => issued.scope.fields[k] != context[k])) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        return issued;
      },
      sequence: (id) => provider.nextSequence(v3Hash(id)),
      sign: provider.sign,
    ).run(
      inputs: inputs,
      version: version,
      trigger: trigger,
      datasetKey: context['dataset_key'] as String,
      binding: {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: context[k],
      },
    );
  }
}
