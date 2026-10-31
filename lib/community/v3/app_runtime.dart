import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/work_log.dart';
import '../attestation/attestation_issue.dart';
import '../attestation/handshake.dart';
import '../capture/raw_capture_source.dart';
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

/// Executor-aware queue fence for [V3SourceQueue] transactions.
///
/// Everything inside the transaction reads through the supplied executor —
/// touching `store.db` directly here deadlocks sqflite (P1-1). The upload
/// lease heartbeat stays outside (the `ownsLease` closure in `upload()` runs
/// with no transaction active); inside we re-check scope and lease ownership
/// with read-only queries (P3-C).
Future<bool> Function(DatabaseExecutor) v3QueueFence({
  required CommunityStore store,
  required String local,
  required Map<String, Object?> context,
  String? leaseOwner,
}) =>
    (ex) async {
      if (await store.localDatasetId(ex) != local) return false;
      final now = await store.activeContext(ex);
      if (now == null) return false;
      if (![
        'dataset_key',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
        'contributor_fingerprint',
      ].every((k) => now[k] == context[k])) {
        return false;
      }
      final lease = await store.leaseRow('upload', ex);
      if (lease == null) return false;
      if ((lease['until'] as String?)
              ?.compareTo(isoUtc(DateTime.now().toUtc())) !=
          1) {
        return false;
      }
      return leaseOwner == null || lease['owner'] == leaseOwner;
    };

/// Capture (when there is room) and drain the durable outbox: reload each
/// ready snapshot at send time and compare the identity, so a changed row
/// waits for the next pass instead of uploading stale bytes. 확정 비대성은
/// 바로 전달 표시한다. 일시 기술실패(`unavailable`)는 그 자리에서 다시
/// 읽어보고, 계속 실패하면 재시도 시각을 둬 pass·capture 계산에서 뺀다.
/// Upload failures never grow the queue: capture is skipped while `limit`
/// actionable rows wait. A row that can never be sent is superseded right
/// away so the queue never stalls (P1-A): the next pass rediscovers it.
Future<V3OutboxDrain> collectV3OutboxInputs({
  required V3StoredSource source,
  required V3SourceQueue queue,
  int limit = 20,
  DateTime Function()? now,
}) async {
  final clock = now ?? DateTime.now;
  Future<V3OutboxDrain> once() async {
    final nowMs = clock().millisecondsSinceEpoch;
    if (await queue.pendingActionableCount(nowMs) < limit) {
      await queue.captureNext(source, limit: limit);
    }
    final inputs = <Map<String, Object?>>[];
    final deliveredIds = <String>[];
    final staleIds = <String>[];
    var offset = 0;
    // Bounded scan: deferred rows must not starve ready rows.
    for (var pages = 0; pages < 5 && inputs.length < limit; pages++) {
      final rows = await queue.pending(limit: limit, offset: offset);
      if (rows.isEmpty) break;
      offset += rows.length;
      for (final row in rows) {
        if (inputs.length >= limit) break;
        final itemId = row['item_id'] as String;
        final retryAt = row['next_retry_ms'] as int?;
        if (retryAt != null && retryAt > nowMs) continue;
        final state = row['source_state'] as String?;
        if (state != 'ready') {
          if (v3FinalSourceStates.contains(state)) {
            deliveredIds.add(itemId);
            continue;
          }
          // Transient: reload right here; keep sending when it recovers.
          final id = row['source_id'] as String;
          final loaded = await source.load(id);
          final snapshot = loaded.snapshot;
          if (loaded.state == RawSnapshotState.ready && snapshot != null) {
            inputs.add(v3ReadyInput(id, snapshot, clock()));
            deliveredIds.add(itemId);
          } else {
            final retry = (row['retry_count'] as int? ?? 0) + 1;
            await queue.defer(itemId,
                retryCount: retry,
                nextRetryMs:
                    nowMs + v3DeferDelay(retry).inMilliseconds);
          }
          continue;
        }
        final id = row['source_id'] as String;
        final loaded = await source.load(id);
        final snapshot = loaded.snapshot;
        if (loaded.state != RawSnapshotState.ready ||
            snapshot == null ||
            v3SourceIdentity(
              sourceId: id,
              state: 'ready',
              rawSha256: (snapshot['raw'] as Map)['sha256'],
              supplementSha256: v3Hash(snapshot['supplement']),
            ) !=
                row['identity']) {
          // Stale observation (changed, moved or deleted): supersede now so
          // the next pass rediscovers the current state instead of stalling.
          staleIds.add(itemId);
          continue;
        }
        inputs.add(v3ReadyInput(id, snapshot, clock()));
        deliveredIds.add(itemId);
      }
    }
    if (staleIds.isNotEmpty) await queue.markSuperseded(staleIds);
    return V3OutboxDrain(inputs: inputs, deliveredIds: deliveredIds);
  }

  final nowMs = clock().millisecondsSinceEpoch;
  var drain = await once();
  if (drain.inputs.isEmpty &&
      drain.deliveredIds.isEmpty &&
      await queue.pendingActionableCount(nowMs) == 0) {
    await queue.beginNextPass();
    drain = await once();
  }
  return drain;
}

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
    String? leaseOwner,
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
      current: v3QueueFence(
          store: store,
          local: local,
          context: context,
          leaseOwner: leaseOwner),
    );
    await queue.initialize();
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final drain = await collectV3OutboxInputs(
      source: source,
      queue: queue,
    );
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
      inputs: drain.inputs,
      version: version,
      trigger: trigger,
      datasetKey: context['dataset_key'] as String,
      binding: {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: context[k],
      },
    );
    await queue.acknowledge(drain.deliveredIds);
    return result;
  }
}
