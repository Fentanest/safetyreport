import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/work_log.dart';
import '../attestation/attestation_issue.dart';
import '../attestation/handshake.dart';
import '../community_store.dart';
import '../gate/community_account_client.dart';
import 'client.dart';
import 'persistence.dart';
import 'source_queue.dart';
import 'upload.dart';
import 'upload_gate.dart';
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
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    // The ordinary uploader already owns the upload lease and fresh gate. Server
    // session issuance rechecks consent/writer/capability; no local gate bypass.
    //
    // A1-1 general source/outbox: paged ID cursor with a fixed upper snapshot
    // per pass (V3StoredSource) plus durable pending work (V3SourceQueue).
    // Non-ready states reuse the capture/raw_backfill classification and never
    // touch v1/v2 evidence; v3 completion evidence stays in the v3 lane.
    final source = V3StoredSource(
      db: await LocalDbService.db,
      current: current,
    );
    final queue = V3SourceQueue(
      store.db,
      '${identity.owner}/${context['dataset_key']}/$local',
      current: (_) => current(),
    );
    await queue.initialize();
    await queue.captureNext(source, limit: 20);
    var drained = await queue.pending(limit: 20);
    if (drained.isEmpty) {
      await queue.beginNextPass();
      await queue.captureNext(source, limit: 20);
      drained = await queue.pending(limit: 20);
    }
    final split = splitPendingDrain(drained, limit: 20);
    final result = await V3Upload(
      api: api,
      state: state,
      current: current,
      session: () => prepareV3UploadSession(
        api: api,
        context: context,
        owner: identity.owner,
        prove: () => prove('upload', context: context),
        current: current,
      ),
      sequence: (id) => provider.nextSequence(v3Hash(id)),
      sign: provider.sign,
    ).run(
      inputs: split.inputs,
      version: version,
      trigger: trigger,
      datasetKey: context['dataset_key'] as String,
      binding: {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: context[k],
      },
    );
    await queue.acknowledge(split.ackIds);
    return result;
  }
}
