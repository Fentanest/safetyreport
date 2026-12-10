import '../lease_liveness.dart';
import '../../services/community_auth_config.dart';
import '../auth/fence_facts.dart';
import '../ownership/admission.dart' show ownershipUploadKey;

import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';
import '../gate/access_evidence.dart' show accessRevisionKey;
import '../auth/auth_commit_fence.dart' show AuthCommitFence, AuthPhase;
import '../cloud_availability.dart';
import '../gate/status_verification.dart';
import '../auth/auth_commit_fence.dart' show AuthFreshSharingRequired;
import '../../services/sync_operation_admission.dart' show SyncSqlParticipation;
import '../auth/auth_commit_fence.dart'
    show AuthExecutionContext, AuthWriteContext;
import '../sharing/sharing_status.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../upload/share_upload_service.dart';
import '../upload/upload_lease.dart';
import 'normal_writer.dart';
import 'normal_capture_bridge.dart';
import '../gate/status_read_cache.dart';

import 'dart:async';
import 'dart:convert';

import '../attestation/upload_session_cache.dart';
import '../auth/authorized_sql.dart' as authsql;
import '../auth/product_auth_fence.dart' show authorizedV3State;
import '../auth/sql_authority_errors.dart' show rethrowSqlAuthorityFailure;
import '../attestation/session_contract.dart'
    show AttestationRetryMode, IssuedUploadSession;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:community_attestation/community_attestation.dart';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';

import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/work_log.dart';
import '../attestation/attestation_issue.dart';
import '../attestation/handshake.dart';
import '../capture/raw_capture_source.dart';
import '../capture/supplement_recapture.dart'
    show foregroundRecaptureBlocked, resyncRawObservationMismatches;
import '../community_store.dart';
import '../gate/community_account_client.dart';
import 'client.dart';
import 'ownership_pending.dart';
import 'product_authority.dart';
import 'persistence.dart';
import 'run_identity.dart';
import 'source_queue.dart';
import 'legacy_outbox.dart';
import 'upload.dart';
import 'upload_gate.dart';
import '../ownership/upload_gate.dart';
import '../ownership/send_coordinator.dart'
    show SpacedSendBudget, communityUploadRequestInterval;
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
final _normalSendBudget = SpacedSendBudget(communityUploadRequestInterval);

Future<bool> Function(DatabaseExecutor) v3QueueFence({
  required CommunityStore store,
  required String local,
  required Map<String, Object?> context,
  String? leaseOwner,
}) =>
    (ex) => FenceFacts.window(ex, () async {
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
      if ((lease['until'] as String?)?.compareTo(
            isoUtc(DateTime.now().toUtc()),
          ) !=
          1) {
        return false;
      }
      return leaseOwner == null || lease['owner'] == leaseOwner;
    });

/// Capture (when there is room) and drain the durable outbox: reload each
/// ready snapshot at send time and compare the identity. A stale ready row
/// (changed content) is superseded at once — superseded rows are ignored by
/// capture dedup, so ABA and reverts re-enter on the next pass (P2-B).
/// A send-time reload failure is deferred with backoff, never superseded;
/// after [v3MaxDeferRetries] the row is closed as `unavailable_exhausted`.
/// Upload failures never grow the queue: capture is skipped while `limit`
/// actionable rows wait.
Future<V3OutboxDrain> collectV3OutboxInputs({
  required V3StoredSource source,
  required V3SourceQueue queue,
  int limit = 20,
  DateTime Function()? now,
  // Source keys (D88 own exclusions) that must never be sent. Applied BEFORE
  // the raw snapshot is loaded or any event exists, not by server refusal.
  Set<String> excludedSourceKeys = const {},
  bool discoverStored = true,
  Future<void> Function(String sourceId)? refreshSource,
  Future<Map<String, Object?>> Function(
    String sourceId,
    Map<String, Object?> snapshot,
  )?
  inputFor,
  Future<bool> Function(String sourceId, String itemId, String reason)?
  holdLinkedCompact,
}) async {
  final clock = now ?? DateTime.now;
  var rediscover = false;
  // Stored discovery is an explicit recovery pass. Production normal capture
  // supplies discoverStored=false and is driven by its journal, not this scan.
  final previous = await queue.cursor();
  if (discoverStored &&
      previous?['complete'] == 1 &&
      await queue.pendingActionableCount(clock().millisecondsSinceEpoch) == 0) {
    await queue.beginNextPass();
  }
  Future<V3OutboxDrain> once() async {
    final nowMs = clock().millisecondsSinceEpoch;
    if (discoverStored &&
        await queue.historicalActionableCount(nowMs) < limit) {
      await queue.captureNext(source, limit: limit);
    }
    final inputs = <Map<String, Object?>>[];
    final deliveredIds = <String>[];
    final exhausted = <ExhaustedRow>[];
    final observations = <V3QueueObservation>[];
    void remember(Map<String, Object?> row, String state, String identity) {
      observations.add(
        V3QueueObservation(
          scope: queue.scope,
          itemId: row['item_id'] as String,
          identity: identity,
          sourceId: row['source_id'] as String,
          state: state,
        ),
      );
    }

    Future<void> deferOrExhaust(
      Map<String, Object?> row,
      String itemId, {
      required String sourceId,
      int maxRetries = v3MaxDeferRetries,
    }) async {
      final retry = (row['retry_count'] as int? ?? 0) + 1;
      if (retry >= maxRetries) {
        await queue.markExhausted(
          itemId,
          retryCount: retry,
          nextRetryMs: nowMs + const Duration(days: 1).inMilliseconds,
        );
        exhausted.add(
          ExhaustedRow(itemId: itemId, sourceId: sourceId, retries: retry),
        );
      } else {
        await queue.defer(
          itemId,
          retryCount: retry,
          nextRetryMs: nowMs + v3DeferDelay(retry).inMilliseconds,
        );
      }
    }

    final window = await queue.selectionWindow(nowMs, limit: limit);
    for (final row in window) {
      if (inputs.length >= limit) break;
      final itemId = row['item_id'] as String;
      final id = row['source_id'] as String;
      final state = row['source_state'] as String?;
      if (excludedSourceKeys.contains(v3SourceKey(id))) {
        // same key rule as OwnershipLocalRules.holds
        // Local queue bookkeeping only: no event, no ACK, no receipt.
        await queue.acknowledge([itemId]);
        continue;
      }
      if (state != 'ready' &&
          state != 'unavailable' &&
          state != 'unavailable_exhausted') {
        if (v3FinalSourceStates.contains(state)) {
          deliveredIds.add(itemId);
          remember(row, state!, row['identity'] as String);
        }
        continue;
      }
      final loaded = await source.load(id);
      final snapshot = loaded.snapshot;
      if (loaded.state != RawSnapshotState.ready || snapshot == null) {
        // Send-time failure: back off and retry, never supersede — the
        // content may come back (P2-B). Missing gets only a few retries
        // (P3-1); capture finalizes promptly when it observes deletion.
        await holdLinkedCompact?.call(
          id,
          itemId,
          loaded.state == RawSnapshotState.ready
              ? 'personal_raw_unavailable'
              : 'personal_raw_${loaded.state.name}',
        );
        await deferOrExhaust(
          row,
          itemId,
          sourceId: id,
          maxRetries: loaded.state == RawSnapshotState.missing
              ? 3
              : v3MaxDeferRetries,
        );
        continue;
      }
      final identity = v3SourceIdentity(
        sourceId: id,
        state: 'ready',
        rawSha256: (snapshot['raw'] as Map)['sha256'],
        supplementSha256: v3Hash(snapshot['supplement']),
      );
      if (identity != row['identity'] &&
          await holdLinkedCompact?.call(
                id,
                itemId,
                'raw_observation_mismatch',
              ) ==
              true) {
        // The historical obligation still names the original hashes.
        await deferOrExhaust(row, itemId, sourceId: id);
        continue;
      }
      if (state == 'unavailable' || state == 'unavailable_exhausted') {
        // Recovered since capture: refresh the queued identity so the
        // next pass does not requeue the same content.
        await queue.setIdentity(itemId, identity, 'ready');
      } else if (identity != row['identity']) {
        // The queued observation is stale, but no newer identity row
        // exists yet — supersede now; capture ignores superseded rows
        // when deduping, so the next pass rediscovers live content.
        // (Exhausted rows keep their retry history in retry_count.)
        await queue.markSuperseded([itemId]);
        rediscover = true;
        await refreshSource?.call(id);
        continue;
      }
      try {
        inputs.add(
          inputFor == null
              ? v3ReadyInput(id, snapshot, clock())
              : await inputFor(id, snapshot),
        );
      } on V3Failure catch (error) {
        if (error.code != 'normal_observation_changed') rethrow;
        if (await holdLinkedCompact?.call(
              id,
              itemId,
              error.reason ?? 'raw_observation_mismatch',
            ) !=
            true) {
          remember(row, 'ready', identity);
        }
        await deferOrExhaust(row, itemId, sourceId: id);
        continue;
      }
      remember(row, 'ready', identity);
      deliveredIds.add(itemId);
    }
    return V3OutboxDrain(
      inputs: inputs,
      deliveredIds: deliveredIds,
      exhausted: exhausted,
      observations: observations,
    );
  }

  final nowMs = clock().millisecondsSinceEpoch;
  var drain = await once();
  // A reverted or recovered source may need two extra passes (supersede the
  // stale row, rediscover, send). Bound the chain so one run stays small.
  for (
    var i = 0;
    i < 2 &&
        drain.inputs.isEmpty &&
        drain.deliveredIds.isEmpty &&
        drain.exhausted.isEmpty;
    i++
  ) {
    final cursor = await queue.cursor();
    if (!rediscover && await queue.pendingActionableCount(nowMs) != 0) break;
    if (cursor?['complete'] == 1) {
      if (!discoverStored || !rediscover) break;
      await queue.beginNextPass();
    }
    rediscover = false;
    drain = await once();
  }
  return drain;
}

/// Issue the upload session and link its attempt to the health bridge.
///
/// `health.attempt_id = upload session attempt_id`: the attempt pinned before
/// the exchange is tied to the issued session and published for the health
/// report. Extracted from [V3AppRuntime.upload] so the exact production path
/// can be exercised by tests. Bookkeeping never breaks the upload.
Future<IssuedUploadSession> issueV3UploadSession({
  required V3Api api,
  required V3State state,
  required Map<String, Object?> context,
  required String owner,
  required Future<Map<String, Object?>> Function(
    void Function(String attemptId) onAttemptId,
    Map<String, Object?> binding,
  )
  prove,
  required Future<bool> Function() current,
  required Future<String> Function() runId,
}) async {
  String? attemptId;
  final issued = await prepareV3UploadSession(
    api: api,
    context: context,
    owner: owner,
    prove: () => throw StateError('bound_proof_required'),
    proveBound: (binding) => prove((id) {
      attemptId = id;
    }, binding),
    current: current,
  );
  final aid = attemptId;
  if (aid != null) {
    try {
      await linkSessionAttempt(
        state,
        sessionId: issued.sessionId,
        attemptId: aid,
      );
      final rid = await runId();
      await publishV3Correlation(
        owner: owner,
        runId: rid,
        sessionId: issued.sessionId,
        attemptId: aid,
      );
    } catch (error, stack) {
      rethrowSqlAuthorityFailure(error, stack);
    }
  }
  return issued;
}

/// Compatibility tombstone for an old registry until CONTROL removes it.
/// Never opens a store, issues a session, signs or starts a product worker.
Future<IssuedUploadSession> issueCampaignSliceSession({
  required CommunityStore store,
  required authsql.UnitAuthSession unit,
  required Object key,
  required Map<String, Object?> context,
  required http.Client client,
  required V3Http api,
  required Future<bool> Function() current,
  required Future<authsql.AuthSessionIdentity?> Function() readIdentity,
}) async {
  throw const V3Failure('feature_retired', retryable: false);
}

class V3AppRuntime {
  /// Test only: lease renewals current() made because less than
  /// [uploadLeaseRenewBefore] was left (at most once per renewal window).
  @visibleForTesting
  static int debugVerifyLeaseRenewals = 0;

  V3AppRuntime._(
    this.auth,
    this.identity,
    this.client,
    this.api,
    this.store, {
    this.sharing,
    this.testUploadSession,
    this.participation,
    Future<bool> Function()? isRebuildBlocked,
    Future<bool> Function()? consentCandidateCurrent,
  }) : _isRebuildBlocked = isRebuildBlocked,
       _consentCandidateCurrent = consentCandidateCurrent;

  /// Slice already owns the opened bound store and tracked unit lifetime.
  /// This factory performs no I/O and never re-enters bootstrap/another driver.
  factory V3AppRuntime.attached({
    required CommunityAuthService auth,
    required ({String owner, String loginEpoch}) identity,
    required http.Client client,
    required V3Http api,
    required CommunityStore store,
    SharingStatusService? sharing,
    SyncSqlParticipation? participation,
    Future<bool> Function()? isRebuildBlocked,
  }) => V3AppRuntime._(
    auth,
    identity,
    client,
    api,
    store,
    sharing: sharing,
    participation: participation,
    isRebuildBlocked: isRebuildBlocked,
  );
  @visibleForTesting
  factory V3AppRuntime.forTesting({
    required CommunityAuthService auth,
    required ({String owner, String loginEpoch}) identity,
    required http.Client client,
    required V3Http api,
    required CommunityStore store,
    SharingStatusService? sharing,
    SyncSqlParticipation? participation,
    Future<IssuedUploadSession> Function()? testUploadSession,
    Future<bool> Function()? isRebuildBlocked,
  }) => V3AppRuntime._(
    auth,
    identity,
    client,
    api,
    store,
    sharing: sharing,
    participation: participation,
    testUploadSession: testUploadSession,
    isRebuildBlocked: isRebuildBlocked,
  );
  final CommunityAuthService auth;
  final ({String owner, String loginEpoch}) identity;
  final http.Client client;
  final V3Http api;
  final CommunityStore store;
  final SharingStatusService? sharing;
  final SyncSqlParticipation? participation;
  final Future<bool> Function()? _isRebuildBlocked;
  final Future<bool> Function()? _consentCandidateCurrent;

  /// Fail-closed rebuild decision used by the Part 2A recapture. A missing or
  /// throwing callback blocks recapture instead of assuming a clear rebuild.
  Future<bool> Function() get isRebuildBlocked =>
      _isRebuildBlocked ?? foregroundRecaptureBlocked;
  @visibleForTesting
  final Future<IssuedUploadSession> Function()? testUploadSession;
  static const provider = AndroidAttestationProvider();
  Future<bool> Function() scopeCurrent = () async => true;
  static Future<V3AppRuntime> open({
    SharingStatusService? sharing,
    SyncSqlParticipation? participation,
  }) => _open(
    auth: CommunityAuthService.instance,
    sharing: sharing,
    participation: participation,
  );

  static Future<V3AppRuntime> _open({
    required CommunityAuthService auth,
    SharingStatusService? sharing,
    SyncSqlParticipation? participation,
    CommunityCandidate? candidate,
    Future<bool> Function()? candidateScope,
  }) async {
    if (v3CloudProject <= 0) {
      throw const V3Failure('attestation_configuration_error', retryable: true);
    }
    final identity = candidate == null
        ? await auth.workLogIdentity()
        : auth.sharingCandidateIdentity(candidate);
    if (identity == null) throw const V3Failure('needs_auth', retryable: false);
    Future<bool> current() async => candidate == null
        ? await auth.workLogIdentity() == identity
        : await candidateScope!() &&
              auth.sharingCandidateIdentity(candidate) == identity;
    if (candidate != null && !await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final config = candidate == null
        ? CommunityAuthConfig.fromEnvironment
        : auth.config;
    final store = await CommunityStore.open();
    final ownership = await OwnershipUploadGate.forStore(store);
    final client = http.Client();
    final api = V3Http(
      normalSendBudget: _normalSendBudget,
      statusReads: StatusReadCache.shared,
      ownershipGate: ownership,
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: client,
      current: current,
      token: ({String? rejected}) async {
        if (candidate == null) {
          return (await auth.getAccessTokenResult(
            rejected: rejected,
          )).accessToken;
        }
        if (!await current()) return null;
        final token = auth.sharingCandidateToken(candidate);
        return token == rejected ? null : token;
      },
    );
    return V3AppRuntime._(
      auth,
      identity,
      client,
      api,
      store,
      sharing: sharing,
      participation: participation,
      consentCandidateCurrent: candidate == null ? null : current,
    );
  }

  Future<bool> _proofIdentityCurrent(String purpose) async {
    final candidateCurrent = _consentCandidateCurrent;
    if (candidateCurrent != null) {
      return purpose == 'consent' && await candidateCurrent();
    }
    return await auth.workLogIdentity() == identity;
  }

  Future<Map<String, Object?>> prove(
    String purpose, {
    CommunityPolicy? policy,
    authsql.UnitSqlRunner? writeRunner,
    V3WriteExecutor? normalWrite,
    SqlV3State Function(Transaction tx, String scope)? normalState,
    Map<String, Object?>? context,
    void Function(String attemptId)? onAttemptId,
    Map<String, Object?>? sessionBinding,
    // Renews the caller's `upload` lease in the same write transaction that
    // renews `v3-attestation`. Handshake gates then extend both leases to a
    // full [uploadLeaseDuration] before the native token call, so a slow
    // provider cannot silently expire the upload lease mid-attestation.
    Future<bool> Function(Transaction tx)? renewUploadLease,
  }) async {
    Future<T> sql<T>(Future<T> Function(Transaction) action) async {
      try {
        if (normalWrite != null) return await normalWrite<T>(action);
        if (writeRunner == null) {
          if (authsql.UnitAuthSession.current != null ||
              AuthExecutionContext.current != null) {
            authsql.AuthSqlInvocation.deny(
              const authsql.AuthStale('unit_writer_required'),
            );
          }
          return await store.transaction(action);
        }
        return await writeRunner<T>((tx, wc) => action(tx));
      } on authsql.AuthBusinessWriteDeclined {
        if (T == bool) return false as T;
        rethrow;
      }
    }

    if (_consentCandidateCurrent != null &&
        !await _proofIdentityCurrent(purpose)) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final lease = LeaseLiveness.system.mint();
    final waitUntil = DateTime.now().add(uploadLeaseDuration);
    while (!await sql(
      (tx) => store.acquireLease(
        'v3-attestation',
        lease,
        uploadLeaseDuration,
        executor: tx,
      ),
    )) {
      if (!await scopeCurrent() || !await _proofIdentityCurrent(purpose)) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      if (!DateTime.now().isBefore(waitUntil)) {
        throw const V3Failure('attestation_busy', retryable: true);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    String? uploadIssueScope;
    try {
      final info = await provider.deviceInfo();
      Future<bool> current() async =>
          await _proofIdentityCurrent(purpose) &&
          await scopeCurrent() &&
          await sql((tx) async {
            // The upload lease is renewed first, before `v3-attestation`, in the
            // same transaction. If it already expired or another run took it,
            // stop with context_mismatch instead of reviving a dead lease.
            if (renewUploadLease != null && !await renewUploadLease(tx)) {
              return false;
            }
            return await store.renewLease(
              'v3-attestation',
              lease,
              uploadLeaseDuration,
              tx,
            );
          });
      Future<Map<String, Object?>> handshake() => WorkLog.track(
        WorkCategory.attestation,
        WorkStage.attestation,
        () =>
            AttestationHandshake(
              provider: provider,
              transport: api,
              pending: const SecureAttestationPending(),
              current: current,
              delay: (d) => Future<void>.delayed(d),
            ).run(
              onRequest: (request) async {
                if (purpose != 'upload') return;
                String? attemptId;
                if (writeRunner == null && normalWrite == null) {
                  attemptId = await recordUploadSessionAttempt(
                    store: store,
                    identity: identity,
                    context: context ?? const {},
                    request: request,
                  );
                } else {
                  // SQL-only bookkeeping. Preference/channel publication stays
                  // outside the native permit and writer transaction.
                  final fixed = context ?? const <String, Object?>{};
                  final local = await store.localDatasetId();
                  final scope = v3StateScope(
                    owner: identity.owner,
                    dataset: fixed['dataset_key'],
                    local: local,
                  );
                  Future<({String? attempt, String run})> record(
                    SqlV3State state,
                    Transaction tx,
                  ) async {
                    await state.initialize();
                    final aid = await recordSessionAttemptRequest(
                      state,
                      request,
                    );
                    final rid = await resolveUploadRunSnapshot(
                      store: store,
                      context: fixed,
                      owner: identity.owner,
                      localOverride: local,
                      executor: tx,
                      sqlState: state,
                    );
                    return (attempt: aid, run: rid.runId);
                  }

                  final recorded = normalWrite != null
                      ? await normalWrite(
                          (tx) => record(normalState!(tx, scope), tx),
                        )
                      : await writeRunner!((tx, wc) async {
                          final unit = authsql.UnitAuthSession.current;
                          if (unit == null) {
                            authsql.AuthSqlInvocation.deny(
                              const authsql.AuthStale(
                                'unit_execution_required',
                              ),
                            );
                          }
                          final state = await authorizedV3State(
                            tx: tx,
                            writeContext: wc,
                            ticket: unit.ticket,
                            scope: scope,
                          );
                          return record(state, tx);
                        });
                  attemptId = recorded.attempt;
                  if (attemptId != null) {
                    await publishV3Correlation(
                      owner: identity.owner,
                      runId: recorded.run,
                      attemptId: attemptId,
                    );
                  }
                }
                if (attemptId != null) onAttemptId?.call(attemptId);
              },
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
      Map<String, Object?> response;
      if (purpose == 'upload') {
        final authSession = await auth.uploadAttestationSessionIdentity();
        if (authSession == null || sessionBinding == null) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        final publicKey = (await provider.key())['public_key_jwk'];
        final dbId = await store.db.query(
          'meta',
          columns: ['value'],
          where: 'key=?',
          whereArgs: ['db_incarnation'],
        );
        if (publicKey is! Map ||
            dbId.length != 1 ||
            dbId.single['value'] is! String) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        final environment = {'origin': api.origin, 'project': v3CloudProject};
        final localDataset = await store.localDatasetId();
        if (context != null) {
          uploadIssueScope = uploadAttestationIssueScope(
            origin: api.origin,
            authSession: authSession,
            context: context,
            localDataset: localDataset,
            dbIncarnation: dbId.single['value'] as String,
          );
        }
        final scope = v3Hash({
          ...environment,
          'account': identity.owner,
          'auth_session': authSession,
          'key_fingerprint': v3Hash(publicKey),
          'purpose': 'upload',
          'binding': sessionBinding,
          'local_dataset': localDataset,
          'db_incarnation': dbId.single['value'],
        });
        final account = v3Hash({...environment, 'account': identity.owner});
        response =
            await UploadSessionCache(
              sessions: SecureAttestationPending.uploadSessions,
              cooldown: SecureAttestationPending.cooldownFor(account),
              rejections: const SecureSessionRejections(),
              waitFailure: (duration) => V3Failure(
                'rate_limited',
                retryable: true,
                httpStatus: 429,
                retryAfter: duration,
              ),
              nonceExpiryWaitFailure: (duration) => V3Failure(
                'attestation_nonce_expired',
                retryable: true,
                httpStatus: 409,
                reason: 'attestation_temporary',
                mode: AttestationRetryMode.reattest,
                retryAfter: duration,
              ),
            ).get(
              scope: scope,
              account: account,
              binding: sessionBinding,
              current: () async =>
                  await current() &&
                  await auth.uploadAttestationSessionIdentity() ==
                      authSession &&
                  await store.localDatasetId() == localDataset &&
                  await store.meta('db_incarnation') == dbId.single['value'],
              issue: handshake,
            );
      } else {
        response = await handshake();
      }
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
        uploadScope: uploadIssueScope,
      );
      rethrow;
    } finally {
      await sql<void>((tx) => store.releaseLease('v3-attestation', lease, tx));
    }
  }

  static Future<String> consentProof(
    CommunityPolicy policy, {
    CommunityAuthService? auth,
    CommunityCandidate? candidate,
    Future<bool> Function()? candidateScope,
  }) async {
    final runtime = await _open(
      auth: auth ?? CommunityAuthService.instance,
      candidate: candidate,
      candidateScope: candidateScope,
    );
    try {
      return (await runtime.prove('consent', policy: policy))['proof_id']
          as String;
    } finally {
      runtime.client.close();
    }
  }

  /// Compatibility entry: Q2 is attempted only for legacy consumption. The
  /// ordinary upload lane retains its existing independent admission/fences.
  Future<Map<String, int>> uploadWithProductAuthority(
    Map<String, Object?> context,
    String version,
    String trigger, {
    required Future<bool> Function() ownsLease,
    String? leaseOwner,
    String? fixedRunId,
    UploadRunSnapshot? fixedRunScope,
    LegacyOriginVerifier? legacyOriginVerifier,
  }) => upload(
    context,
    version,
    trigger,
    ownsLease: ownsLease,
    leaseOwner: leaseOwner,
    fixedRunId: fixedRunId,
    fixedRunScope: fixedRunScope,
    legacyOriginVerifier: legacyOriginVerifier,
  );

  Future<Map<String, int>> upload(
    Map<String, Object?> context,
    String version,
    String trigger, {
    required Future<bool> Function() ownsLease,
    String? leaseOwner,
    // P2-C: uploader가 lease 안에서 확정한 keyed run id. 있으면 envelope·
    // health bridge가 같은 값을 공유하고, 없으면 기존처럼 resolve한다.
    String? fixedRunId,
    // 누적 P2-A: 고정 id와 함께 확정한 전체 scope snapshot. 진입·전송
    // fence에서 현재 상태와 대조하고, 다르면 고정 id와 새 scope를 섞지 않고
    // 중단한다(다음 실행이 새 scope로 다시 시작).
    UploadRunSnapshot? fixedRunScope,
    LegacyOriginVerifier? legacyOriginVerifier,
    UploadSlice? slice,
  }) async {
    final selected = sharing;
    if (selected == null) {
      throw const V3Failure('sharing_service_required', retryable: false);
    }
    if (leaseOwner == null) {
      throw const V3Failure('upload_lease_owner_required', retryable: false);
    }
    return NormalV3Writer.run(
      store: store,
      sharing: selected,
      owner: identity.owner,
      readSession: auth.externalAuthSession,
      participation: participation,
      body: (writer) => CloudAvailability.withWriteExecutor(writer.atomic, () {
        Future<Map<String, int>> run() => _uploadNormal(
          context,
          version,
          trigger,
          writer: writer,
          sharing: selected,
          leaseOwner: leaseOwner,
          fixedRunId: fixedRunId,
          fixedRunScope: fixedRunScope,
          legacyOriginVerifier: legacyOriginVerifier,
          slice: slice,
        );
        return slice == null
            ? run()
            : V3Http.withNetworkCheckpoint(selected.checkpointUpload, run);
      }),
    );
  }

  Future<Map<String, int>> _uploadNormal(
    Map<String, Object?> context,
    String version,
    String trigger, {
    required NormalV3Writer writer,
    required SharingStatusService sharing,
    required String leaseOwner,
    String? fixedRunId,
    UploadRunSnapshot? fixedRunScope,
    LegacyOriginVerifier? legacyOriginVerifier,
    UploadSlice? slice,
  }) => V3Http.withNormalCloud(() async {
    if (slice != null && !await slice.matches(store, capture: true)) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final checkpoint = slice == null ? null : sharing.checkpointUpload;
    await checkpoint?.call();
    final local = await store.localDatasetId();
    final scope = v3StateScope(
      owner: identity.owner,
      dataset: context['dataset_key'],
      local: local,
    );
    final state = writer.state(scope);
    await state.initialize();
    // 진입 fence: 광고 대기 중 회전한 옛 snapshot이면 새 baseline으로
    // 진행하지 않고 즉시 중단한다.
    if (fixedRunScope != null) {
      final liveCtx = await store.activeContext();
      if (!fixedRunScope.matches(
        owner: identity.owner,
        context: liveCtx,
        local: local,
      )) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
    }
    // Upload lease renewal inside a native-permitted write transaction.
    Future<bool> renewInTx(DatabaseExecutor tx) =>
        store.renewLease('upload', leaseOwner, uploadLeaseDuration, tx);
    // The checks of "is this attempt still current" after the lease (unchanged).
    Future<bool> stillCurrent({bool sending = false}) async {
      if (await auth.workLogIdentity() != identity) return false;
      final liveLocal = await store.localDatasetId();
      if (liveLocal != local) return false;
      // 전송 fence: 진입 뒤 회전도 고정 snapshot 기준에서 벗어나면 중단한다.
      if (fixedRunScope != null && liveLocal != fixedRunScope.localDatasetId) {
        return false;
      }
      final send = sending ? await readSendContext(store.db) : null;
      if (send?.pending == true) throw const AuthFreshSharingRequired();
      final now = send == null ? await store.activeContext() : send.context;
      final ok =
          now != null &&
          [
            'dataset_key',
            'connection_id',
            'consent_grant_id',
            'writer_epoch',
            'contributor_fingerprint',
          ].every((k) => now[k] == context[k]);
      if (!ok) return false;
      if (fixedRunScope != null &&
          !fixedRunScope.matches(
            owner: identity.owner,
            context: now,
            local: liveLocal,
          )) {
        return false;
      }
      return true;
    }

    // Before signing/sequence allocation (upload.dart fence before sign): the
    // native-permitted lease renewal of the old current() (S2′).
    Future<bool> currentWithPermit() async {
      if (!await writer.atomic(renewInTx)) return false;
      return stillCurrent();
    }

    // S2′: the same judgement as the old current() in a read transaction
    // (no native permit, no exclusive write). The upload lease must be this
    // attempt's and alive; it is renewed only when less than
    // [uploadLeaseRenewBefore] is left (every send renews it anyway).
    // null: this attempt no longer owns the upload lease (another run took it
    // or it expired) — a different fact from "not current" (false).
    Future<bool?> currentOrLeaseLost({bool sending = false}) async {
      final lease = await writer.verifyRead(
        (tx) => store.leaseRow('upload', tx),
      );
      final now = DateTime.now().toUtc();
      if (lease == null ||
          lease['owner'] != leaseOwner ||
          !FenceFacts.sqliteGreaterThanText(lease['until'], isoUtc(now))) {
        return null;
      }
      final until = lease['until'];
      final left = until is String
          ? DateTime.tryParse(until)?.difference(now)
          : null;
      if (left == null || left < uploadLeaseRenewBefore) {
        V3AppRuntime.debugVerifyLeaseRenewals++;
        if (!await writer.atomic(renewInTx)) return null;
      }
      return stillCurrent(sending: sending);
    }

    Future<bool> current() async => await currentOrLeaseLost() ?? false;

    // The send window: a run that lost the upload lease sends NOTHING more —
    // not even an ownership read (before, the gate folded "not the lease owner"
    // into OwnershipUnknown and the ownership-status read still left).
    // "Ownership not known yet" stays OwnershipUnknown (recovery reads go on).
    Future<bool> currentForSend() async {
      final state = await currentOrLeaseLost(sending: true);
      if (state == null) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      return state;
    }

    Future<bool> renewForSend(DatabaseExecutor tx) async {
      if (!await renewInTx(tx)) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      return true;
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
      v3NormalQueueScope(
        namespace: projectNamespace(api.origin),
        owner: identity.owner,
        local: local,
        context: context,
      ),
      writeExecutor: writer.atomic,
      ownershipStateScope: scope,
      current: v3QueueFence(
        store: store,
        local: local,
        context: context,
        leaseOwner: leaseOwner,
      ),
    );
    await queue.initialize();
    Future<void> acknowledge(List<V3Settlement> settlements) async {
      if (settlements.isEmpty) return;
      await checkpoint?.call();
      final acknowledged = await RuntimeDiagnostics.uploadStep(
        UploadStep.acknowledgeSettlements,
        () async {
          try {
            return await queue.acknowledgeSettlements(
              settlements,
              state: state,
              stateIn: (tx) => writer.stateIn(tx, scope),
            );
          } on AuthFreshSharingRequired {
            if (slice == null) rethrow;
            return null;
          }
        },
      );
      if (acknowledged == null) throw const AuthFreshSharingRequired();
      slice?.settledItems.addAll(
        acknowledged.entries
            .where((entry) => entry.value == 'acknowledged')
            .map((entry) => entry.key),
      );
    }

    if (slice != null && slice.deferredObservations.isNotEmpty) {
      final durable = <V3Settlement>[];
      for (final item in slice.deferredObservations) {
        final raw = await state.read(
          'settlement:${v3Hash(item.scope)}:${item.itemId}',
        );
        if (raw != null) durable.add(V3Settlement.fromJson(raw));
      }
      await acknowledge(durable);
      slice.deferredObservations = const [];
    }
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final localFence = v3QueueFence(
      store: store,
      local: local,
      context: context,
      leaseOwner: leaseOwner,
    );
    // D124: the legacy scan opens a driver + a U-C.local unit + several writes. Do that only when a read-only look
    // says there is something to evaluate: new outbox rows, an unfinished scan, a due waiting/deferred row — or
    // [force], set when THIS run stored/settled something that can change a legacy row's verdict. An idle run (the
    // common case once the legacy rows are dispositioned) therefore costs no unit at all.
    Future<void> consumeLegacy({bool force = false}) async {
      final legacyScope = LegacyScope(
        owner: identity.owner,
        dataset: context['dataset_key'] as String,
        local: local,
        fingerprint: context['contributor_fingerprint'] as String,
        binding: {
          for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
            k: context[k],
        },
      );
      if (!await LegacyOutbox.scanNeeded(store.db, legacyScope, force: force)) {
        return;
      }
      final legacy = LegacyOutbox(
        db: store.db,
        writeExecutor: writer.atomic,
        sqlState: writer.stateIn,
        scope: legacyScope,
        verifyOrigin: legacyOriginVerifier,
        load: loadStoredRawSnapshot,
        current: (tx) async =>
            await localFence(tx) && await writer.currentInTx(tx),
      );
      await legacy.initialize();
      await legacy.scan();
    }

    if (slice?.legacyPrepared != true) {
      await consumeLegacy();
      slice?.legacyPrepared = true;
    }
    await checkpoint?.call();

    // The transport's own owner/DB/login gate (ordinary uploads are not a
    // prepared unit); fall back to the current unit's gate.
    final external = await auth.externalAuthSession();
    final dbUuid = await store.meta('db_incarnation');
    if (external == null ||
        !external.usable ||
        external.ownerId != identity.owner ||
        external.loginInstance == null ||
        external.loginInstance!.isEmpty ||
        dbUuid == null) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final ownershipGate = OwnershipUploadGate(
      owner: identity.owner,
      loginInstance: external.loginInstance!,
      dbNamespace: dbUuid,
      readIdentity: () async {
        final session = await auth.externalAuthSession();
        return session == null
            ? null
            : authsql.AuthSessionIdentity(
                owner: session.ownerId!,
                loginInstance: session.loginInstance!,
                usable: session.usable,
              );
      },
      sql: <T>(action) => writer.atomic((tx) => action(tx)),
      // S5: reads that write nothing use the read-only judgement.
      sqlRead: <T>(action) => writer.verifyRead((tx) => action(tx)),
      current: current,
      currentForSend: currentForSend,
      renewInTx: renewForSend,
      currentInTx: (tx) async =>
          await localFence(tx) &&
          (AuthWriteContext.current != null
              ? await writer.currentInTx(tx)
              : await writer.currentInRead(tx)),
    );
    api.ownershipGate = ownershipGate;
    final control = await ownershipGate.read();
    await NormalProductAuthority.renewingUploadLease(
      renewInTx,
      () => reconcileV3OwnershipPending(
        state,
        dataset: context['dataset_key'] as String,
        owner: identity.owner,
        grant: context['consent_grant_id'],
        controlRevision: control?.revision,
        blocked: control?.blocked == true,
      ),
    );
    final shareScope = ShareUploadScope(
      projectNamespace: projectNamespace(api.origin),
      ownerId: identity.owner,
      datasetKey: context['dataset_key'] as String,
      localDatasetId: local,
      consentGrantId: context['consent_grant_id'] as String,
    );
    final rules = await ownershipGate.localRules();
    if (rules != null) {
      // reports live in the personal DB that V3StoredSource reads, not in
      // community.db.
      await requeueOwnershipReuploads(
        gate: ownershipGate,
        queue: queue,
        db: source.db,
        scope: shareScope,
        fingerprint: context['contributor_fingerprint'] as String,
        context: context,
      );
    }
    final bridge = NormalCaptureBridge(
      queue: queue,
      source: source,
      state: state,
      stateIn: (tx) => writer.stateIn(tx, scope),
      scope: shareScope,
      context: context,
      sharing: sharing,
      reuploadRequiredSourceKeys: rules?.owed.keys.toSet() ?? const {},
      excludedSourceKeys: rules?.excluded ?? const {},
    );
    await bridge.initialize();
    if (slice?.bridgePrepared != true ||
        await queue.pendingActionableCount(
              DateTime.now().millisecondsSinceEpoch,
            ) <
            20) {
      await resyncRawObservationMismatches(
        store: store,
        scope: shareScope,
        context: context,
        isRebuildBlocked: isRebuildBlocked,
        recordOutcome: bridge.recordRecaptureOutcome,
        recordOutcomes: bridge.recordRecaptureOutcomes,
      );
      await bridge.link(pageBudget: slice == null ? 5 : 1);
      slice?.bridgePrepared = true;
    }
    await checkpoint?.call();
    Future<V3OutboxDrain> collect() => collectV3OutboxInputs(
      discoverStored: false,
      inputFor: bridge.inputFor,
      holdLinkedCompact: bridge.holdLinkedCompact,
      source: source,
      queue: queue,
      excludedSourceKeys: rules?.excluded ?? const {},
    );
    var drain = await collect();
    // B2 run_id source: one durable id per
    // (account, dataset_key, local dataset identity, campaign_generation).
    // P2-C: the caller (uploader) fixes this inside the upload lease and
    // shares it, so concurrent first runs cannot diverge.
    Future<String> runId() async =>
        fixedRunId ??
        await writer
            .atomic(
              (tx) => resolveUploadRunSnapshot(
                store: store,
                context: context,
                owner: identity.owner,
                executor: tx,
                sqlState: writer.stateIn(tx, scope),
              ),
            )
            .then((value) => value.runId);
    final result =
        await V3Upload(
          renewRejectedSession: true,
          freshnessCheckpoint: checkpoint,
          api: api,
          state: state,
          legacyCurrent: (tx) async =>
              await localFence(tx) && await writer.currentInTx(tx),
          journalEvidence: bridge.journalEvidence,
          recoverSuperseded: (at) async {
            final reserved = await bridge.recoverSuperseded(
              api,
              now: at,
              checkpoint: checkpoint,
            );
            if (reserved == 0) return null;
            return drain = await collect();
          },
          legacyRevisionFloor: bridge.legacyRevisionFloor,
          current: current,
          currentWithPermit: currentWithPermit,
          renewUploadLease: renewInTx,
          runId: runId,
          session:
              testUploadSession ??
              () => issueV3UploadSession(
                api: api,
                state: state,
                context: context,
                owner: identity.owner,
                prove: (onAttemptId, binding) => prove(
                  'upload',
                  normalWrite: writer.atomic,
                  normalState: writer.stateIn,
                  context: context,
                  sessionBinding: binding,
                  onAttemptId: onAttemptId,
                  renewUploadLease: renewInTx,
                ),
                current: currentForSend,
                runId: runId,
              ),
          sequence: (id) => RuntimeDiagnostics.uploadStep(
            UploadStep.attestationSequence,
            () => provider.nextSequence(v3Hash(id)),
          ),
          sign: (bytes) => RuntimeDiagnostics.uploadStep(
            UploadStep.attestationSign,
            () => provider.sign(bytes),
          ),
        ).run(
          inputs: drain.inputs,
          observations: drain.observations,
          accountId: identity.owner,
          version: version,
          trigger: trigger,
          datasetKey: context['dataset_key'] as String,
          binding: {
            for (final k in [
              'connection_id',
              'consent_grant_id',
              'writer_epoch',
            ])
              k: context[k],
          },
        );
    slice?.completedEvents.addAll(result.completedEvents);
    // Keep the original observations to discover committed settlements after
    // a yield. A cold restart also finds them through the durable pending queue.
    slice?.deferredObservations = drain.observations;
    if (result['yielded_for_fresh_status'] == 1) return result;
    try {
      await acknowledge(result.settlements);
      slice?.deferredObservations = const [];
      // second look only when this run settled something that can change a legacy row's verdict (D124)
      await consumeLegacy(force: result.settlements.isNotEmpty);
      // Diagnostic signal (§16) for rows that kept failing transiently:
      // observable in the v3 lane, retried daily, never stalling the queue.
      for (final row in drain.exhausted) {
        await state.write('unavailable_exhausted:${row.sourceId}', {
          'source_id': row.sourceId,
          'retries': row.retries,
          'at_ms': DateTime.now().millisecondsSinceEpoch,
        });
      }
    } on AuthFreshSharingRequired {
      if (slice == null) rethrow;
      result['yielded_for_fresh_status'] = 1;
    }
    return result;
  });
}

/// In-memory progress across freshly admitted units. These flags only skip
/// completed preparation. They grant no sharing or native authority.
final class UploadSlice {
  String? _stamp;

  Future<bool> matches(CommunityStore store, {bool capture = false}) async {
    if (_stamp == null && !capture) return true;
    final auth = CommunityAuthService.instance;
    final revision = auth.accountIdentityRevision;
    final session = await auth.externalAuthSession();
    if (session == null || !session.usable || session.ownerId == null) {
      return false;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    String settings() => jsonEncode([
      prefs.getString(AppPrefsKeys.appMode),
      prefs.getString(AppPrefsKeys.standaloneUsername),
      prefs.getInt('native_config_generation') ?? 0,
      prefs.getString(accessRevisionKey) ?? '0',
      prefs.getBool('user_action.writer_superseded') ?? false,
    ]);
    final before = settings();
    final stamp = await store.transaction((tx) async {
      final db = await store.meta('db_incarnation', tx);
      final context = await store.activeContext(tx);
      if (db == null ||
          context == null ||
          await store.meta('access_explicit_denial_v1', tx) != null ||
          await store.meta('revoke_pending', tx) != null) {
        return null;
      }
      final authority = await AuthCommitFence(
        store: store,
        dbUuid: db,
      ).readAuthority(tx);
      if (authority?.phase != AuthPhase.stable ||
          authority?.ownerId != session.ownerId ||
          authority?.loginInstance != session.loginInstance) {
        return null;
      }
      return jsonEncode([
        db,
        authority!.stamp,
        revision,
        session.ownerId,
        session.loginInstance,
        before,
        await store.meta('local_dataset_id', tx),
        await store.meta('work_generation', tx),
        await store.meta('access_denial_revision_v1', tx),
        await store.meta(ownershipUploadKey(db, session.ownerId!), tx),
        for (final field in contextFields) context[field],
      ]);
    });
    await prefs.reload();
    final after = await auth.externalAuthSession();
    if (stamp == null ||
        before != settings() ||
        auth.accountIdentityRevision != revision ||
        after?.usable != true ||
        !after!.matches(session.ownerId, session.loginInstance)) {
      return false;
    }
    if (capture) _stamp ??= stamp;
    return _stamp == stamp;
  }

  bool keyedLogEntered = false;
  bool legacyPrepared = false;
  bool bridgePrepared = false;
  List<V3QueueObservation> deferredObservations = const [];
  final Set<String> completedEvents = {};
  final Set<String> settledItems = {};
  int get progress => completedEvents.length + settledItems.length;
}

/// Queue owed re-reads (`reupload_required`) through the normal source path.
/// Idempotent per requirement id+revision (bookkeeping commits with the queue
/// row); a requirement that is not found locally is left for the next pass.
/// The raw is reloaded at send time like any other row; the revision floor is
/// applied by [V3Upload]. Returns the number of rows queued.
Future<int> requeueOwnershipReuploads({
  required OwnershipUploadGate gate,
  required V3SourceQueue queue,
  required DatabaseExecutor db,
  required ShareUploadScope scope,
  required String fingerprint,
  required Map<String, Object?> context,
}) async {
  final owed = await gate.pendingReuploads();
  if (owed.isEmpty) return 0;
  final wanted = {for (final r in owed) r.ref.sourceReportKey: r};
  final found = <String, String>{}; // key -> local report id
  for (final row in await db.rawQuery(
    'SELECT ID FROM reports ORDER BY ID COLLATE BINARY',
  )) {
    final id = row['ID'] as String;
    final key = v3SourceKey(id);
    if (wanted.containsKey(key)) found[key] = id;
    if (found.length == wanted.length) break;
  }
  var queued = 0;
  for (final entry in found.entries) {
    final r = wanted[entry.key]!;
    final inserted = await queue.requeueForReupload(
      entry.value,
      'reupload:${r.id}:${r.revision}',
      (tx) => gate.markReuploadQueued(tx, r),
      attribution: {
        'project_namespace': scope.projectNamespace,
        'owner': scope.ownerId,
        'contributor_fingerprint': fingerprint,
        'local_dataset_id': scope.localDatasetId,
        'dataset_key': scope.datasetKey,
        'consent_grant_id': scope.consentGrantId,
        'connection_id': context['connection_id'],
        'writer_epoch': context['writer_epoch'],
      },
    );
    if (inserted) queued++;
  }
  return queued;
}
