import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../community_store.dart';
import 'persistence.dart';

/// Durable v3 lane run identity, keyed by
/// (account, dataset_key, local dataset identity, campaign_generation).
///
/// Same key → same run_id across restarts; any key change → new run_id.
/// This is the B2 run_id source for envelope and uploader run records.
/// (D26수정: work_log.run_id는 실행 고유 id를 쓰므로 W3 join에서 work_log는
/// unknown이다. No time-window approximation.
///
/// Storage model (M1b P2-B): normal lane and each campaign generation keep
/// SEPARATE persisted identities. The v3_client_state row key is
/// [runIdentityKey]: `run_identity` for the normal lane (generation null,
/// backward compatible) and `run_identity:campaign:<generation>` per
/// campaign generation. Interleaving normal→G1→normal→G1 (or G1/G2) never
/// replaces the other lane's row, so the same campaign key always resolves
/// to the same ID. No separate ID store lives in `campaign/**` (B2).
String runIdentityKey(Object? campaignGeneration) => campaignGeneration == null
    ? 'run_identity'
    : 'run_identity:campaign:$campaignGeneration';
class V3RunRecord {
  const V3RunRecord({
    required this.runId,
    required this.account,
    required this.datasetKey,
    required this.localDatasetId,
    this.campaignGeneration,
  });
  final String runId;
  final String account;
  final String datasetKey;
  final String localDatasetId;
  final Object? campaignGeneration;

  Map<String, Object?> toJson() => {
        'run_id': runId,
        'account': account,
        'dataset_key': datasetKey,
        'local_dataset_id': localDatasetId,
        'campaign_generation': campaignGeneration,
      };

  static V3RunRecord? tryDecode(Map<String, Object?>? json) {
    if (json == null) return null;
    final id = json['run_id'];
    final account = json['account'];
    final dataset = json['dataset_key'];
    final local = json['local_dataset_id'];
    if (id is! String ||
        account is! String ||
        dataset is! String ||
        local is! String) {
      return null;
    }
    return V3RunRecord(
      runId: id,
      account: account,
      datasetKey: dataset,
      localDatasetId: local,
      campaignGeneration: json['campaign_generation'],
    );
  }

  bool matches({
    required String account,
    required String datasetKey,
    required String localDatasetId,
    Object? campaignGeneration,
  }) =>
      this.account == account &&
      this.datasetKey == datasetKey &&
      this.localDatasetId == localDatasetId &&
      this.campaignGeneration == campaignGeneration;
}

/// Lookup interface for the durable v3 run id.
///
/// Shaped so W1's `campaign/**` `CampaignRunIdResolver` abstract type can
/// implement it: resolve is idempotent for the key and persists the id.
/// W1 keeps only the abstract type plus a fake and never persists run ids.
abstract class CampaignRunIdResolver {
  Future<String> resolveRunId({
    required String account,
    required String datasetKey,
    required String localDatasetId,
    Object? campaignGeneration,
  });
}

/// SqlV3State-backed resolver. Stored under `run_identity` (the old ad-hoc
/// `run` row is superseded; one fresh run_id is issued after upgrade).
class SqlV3RunIdResolver implements CampaignRunIdResolver {
  SqlV3RunIdResolver(this.state);
  final V3State state;

  @override
  Future<String> resolveRunId({
    required String account,
    required String datasetKey,
    required String localDatasetId,
    Object? campaignGeneration,
  }) async {
    final key = runIdentityKey(campaignGeneration);
    final current = V3RunRecord.tryDecode(await state.read(key));
    if (current != null &&
        current.matches(
          account: account,
          datasetKey: datasetKey,
          localDatasetId: localDatasetId,
          campaignGeneration: campaignGeneration,
        )) {
      return current.runId;
    }
    final record = V3RunRecord(
      runId: newUuidV4(),
      account: account,
      datasetKey: datasetKey,
      localDatasetId: localDatasetId,
      campaignGeneration: campaignGeneration,
    );
    await state.write(key, record.toJson());
    return record.runId;
  }
}

/// Stable attempt id per upload session, persisted in the v3 lane.
///
/// `health.attempt_id = upload session attempt_id`: the handshake request
/// attempt id is pinned *before* sending ([recordSessionAttemptRequest]) and
/// linked to the issued session id afterwards ([linkSessionAttempt]), so a
/// rejected session still joins its health report to the server verdict.
Future<String?> recordSessionAttemptRequest(
  V3State state,
  Map<String, Object?> requestBody,
) async {
  final attemptId = requestBody['attempt_id'];
  if (attemptId is! String || attemptId.isEmpty) return null;
  await state.write('attempt_session:$attemptId', {
    'session_id': null,
    'at_ms': DateTime.now().millisecondsSinceEpoch,
  });
  await _pruneSessionAttempts(state);
  return attemptId;
}

/// Link an issued session to its request attempt id (known only after the
/// server answers).
Future<void> linkSessionAttempt(
  V3State state, {
  required String sessionId,
  required String attemptId,
}) async {
  final nowMs = DateTime.now().millisecondsSinceEpoch;
  await state.write('session_attempt:$sessionId', {
    'attempt_id': attemptId,
    'at_ms': nowMs,
  });
  await state.write('attempt_session:$attemptId', {
    'session_id': sessionId,
    'at_ms': nowMs,
  });
  await _pruneSessionAttempts(state);
}

/// Session attempt rows accumulate per session; keep the newest slice.
/// Diagnostic hygiene only — the server holds the verdicts.
Future<void> _pruneSessionAttempts(V3State state) async {
  const prefixes = ['session_attempt:', 'attempt_session:'];
  for (final prefix in prefixes) {
    final rows = (await state.entries(prefix)).entries.toList()
      ..sort((a, b) => ((a.value['at_ms'] as int?) ?? 0)
          .compareTo((b.value['at_ms'] as int?) ?? 0));
    if (rows.length <= v3MaxSessionAttemptsKept) continue;
    for (final row in rows.take(rows.length - v3MaxSessionAttemptsKept)) {
      await state.remove(row.key);
    }
  }
}

/// Session attempt ids older than this are dropped on write (diagnostic
/// hygiene; the server holds the verdicts).
const int v3MaxSessionAttemptsKept = 100;

/// Fixed scope snapshot pinned together with a resolved upload run id
/// (cumulative P2-A). The uploader resolves the keyed run id for one scope,
/// then awaits the v3 advertisement fetch. A concurrent full-resync rotation
/// ([CommunityRebuild.rotateForFullResync]) can change `local_dataset_id`
/// during that await while owner/dataset/connection stay the same. Without
/// the snapshot the runtime re-reads the NEW local as its baseline but keeps
/// the OLD fixed id, so source/queue (new scope) and envelope run_id (old
/// scope) diverge. The snapshot travels with the id to the runtime; entry
/// and transmission fences compare it against the live state and abort the
/// run (`context_mismatch`) instead of mixing two baselines.
class UploadRunSnapshot {
  const UploadRunSnapshot({
    required this.runId,
    required this.owner,
    required this.datasetKey,
    required this.localDatasetId,
    this.campaignGeneration,
    this.connectionId,
    this.consentGrantId,
    this.writerEpoch,
    this.contributorFingerprint,
  });

  final String runId;
  final String owner;
  final String datasetKey;
  final String localDatasetId;
  final Object? campaignGeneration;
  final Object? connectionId;
  final Object? consentGrantId;
  final Object? writerEpoch;
  final Object? contributorFingerprint;

  /// True when the live state still matches the pinned scope. [context] is
  /// the currently active context (null when there is none), [local] the
  /// current `local_dataset_id`, [owner] the current session owner.
  bool matches({
    required String? owner,
    required Map<String, Object?>? context,
    required String local,
  }) {
    if (owner != this.owner) return false;
    if (context == null) return false;
    if (local != localDatasetId) return false;
    if (context['dataset_key'] != datasetKey) return false;
    if (context['campaign_generation'] != campaignGeneration) return false;
    if (context['connection_id'] != connectionId) return false;
    if (context['consent_grant_id'] != consentGrantId) return false;
    if (context['writer_epoch'] != writerEpoch) return false;
    if (context['contributor_fingerprint'] != contributorFingerprint) {
      return false;
    }
    return true;
  }
}

/// Resolve the v3 lane run id together with its scope snapshot in one go.
/// The local id is read ONCE so the returned id and snapshot can never
/// describe different locals (no double-read race around a concurrent
/// rotation). Callers that already read local (e.g. the campaign adapter's
/// pre-resolve fence) pass it as [localOverride] so the resolver reuses the
/// same value instead of reading a second time. Throws when the dataset key
/// is missing — callers fall back to a random uuid and keep uploading
/// (same policy as [resolveUploadRunId]).
///
/// The identity row key is [runIdentityKey]: normal and campaign generations
/// resolve against separate persisted rows (M1b P2-B).
Future<UploadRunSnapshot> resolveUploadRunSnapshot({
  required CommunityStore store,
  required Map<String, Object?> context,
  required String owner,
  // M1b item6: joint transaction 참여용 executor. 주면 그 executor로 읽고 쓰고
  // 트랜잭션을 새로 열지 않는다(호출자가 원자성을 소유). 안 주면 기존처럼
  // exclusive 트랜잭션으로 읽고 쓴다.
  DatabaseExecutor? executor,
  SqlV3State? sqlState,
  // M1b P2-A: 호출자가 fence용으로 이미 읽은 local. 주면 재조회하지 않는다.
  String? localOverride,
}) async {
  final dataset = context['dataset_key'];
  if (dataset is! String) throw StateError('dataset_key missing');
  final local = localOverride ?? await store.localDatasetId(executor);
  final scope = v3StateScope(owner: owner, dataset: dataset, local: local);
  final identityKey = runIdentityKey(context['campaign_generation']);
  if (sqlState != null &&
      (!identical(sqlState.executor, executor) || sqlState.stateScope != scope)) {
    throw StateError('foreign_run_identity_state');
  }
  await (sqlState ?? SqlV3State(executor ?? store.db, scope)).initialize();
  Future<String> readWrite(DatabaseExecutor ex) async {
    final rows = await ex.query(
      'v3_client_state',
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, identityKey],
    );
    final current = rows.isEmpty
        ? null
        : V3RunRecord.tryDecode(
            (jsonDecode(rows.single['value'] as String) as Map)
                .cast<String, Object?>());
    if (current != null &&
        current.matches(
          account: owner,
          datasetKey: dataset,
          localDatasetId: local,
          campaignGeneration: context['campaign_generation'],
        )) {
      return current.runId;
    }
    final record = V3RunRecord(
      runId: newUuidV4(),
      account: owner,
      datasetKey: dataset,
      localDatasetId: local,
      campaignGeneration: context['campaign_generation'],
    );
    await ex.insert(
      'v3_client_state',
      {'scope': scope, 'key': identityKey, 'value': jsonEncode(record.toJson())},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    return record.runId;
  }

  // Exclusive: concurrent first runs serialize here, so the second sees the
  // first run's committed row and returns the same id.
  final runId = executor != null
      ? await readWrite(executor)
      : await store.db.transaction(readWrite, exclusive: true);
  return UploadRunSnapshot(
    runId: runId,
    owner: owner,
    datasetKey: dataset,
    localDatasetId: local,
    campaignGeneration: context['campaign_generation'],
    connectionId: context['connection_id'],
    consentGrantId: context['consent_grant_id'],
    writerEpoch: context['writer_epoch'],
    contributorFingerprint: context['contributor_fingerprint'],
  );
}

/// Resolve the v3 lane run id for an upload execution. Single shared helper
/// so the uploader (uploader run record) and the v3 lane (envelope) compute
/// the identical value. Never throws for a missing dataset key — callers
/// fall back to a fresh uuid and keep uploading.
///
/// P2-C: the read-check-write is one exclusive SQLite transaction
/// (insert-if-absent), so two concurrent first runs on the same scope mint a
/// single id instead of racing past each other.
Future<String> resolveUploadRunId({
  required CommunityStore store,
  required Map<String, Object?> context,
  required String owner,
  DatabaseExecutor? executor,
  String? localOverride,
}) async {
  try {
    return (await resolveUploadRunSnapshot(
            store: store,
            context: context,
            owner: owner,
            executor: executor,
            localOverride: localOverride))
        .runId;
  } catch (_) {
    return newUuidV4();
  }
}

/// Strict snapshot resolve for the campaign boundary (M1b P2-C).
/// Returns the keyed snapshot on success and null when the dataset key is
/// missing or the store read/write fails — never a non-persisted fallback
/// UUID. A null means "not ready / retry", so the coordinator issues no
/// slice plan. The general uploader keeps its own `runIdKeyed` fallback
/// policy ([resolveUploadRunId]) unchanged.
Future<UploadRunSnapshot?> tryResolveUploadRunSnapshot({
  required CommunityStore store,
  required Map<String, Object?> context,
  required String owner,
  DatabaseExecutor? executor,
  String? localOverride,
}) async {
  try {
    return await resolveUploadRunSnapshot(
      store: store,
      context: context,
      owner: owner,
      executor: executor,
      localOverride: localOverride,
    );
  } catch (_) {
    return null;
  }
}

/// Common scope fence (M1b P2-A): an expected [UploadRunSnapshot] only
/// authorizes the live state when every pinned field still matches.
///
/// M1c/M1e usage points (same predicate, different moments):
/// - 진입(entry): resolve 직후 snapshot vs 재조회 live 대조. 다르면 옛 실행
///   거부(null/재시도)하고 다음 실행이 새 scope로 회복한다.
/// - 전송(transmission): HTTP 송신 직전 같은 대조. fence 실패 시 송신하지
///   않고 keyed 값도 싣지 않는다.
/// - 저장(storage): ACK·challenge·campaign 영속 쓰기와 같은 transaction에
///   snapshot 판독을 묶을 때 executor를 넘겨 참여한다(원자성은 호출자가 소유).
///   executor를 넘겼다고 자동 exclusive가 되지 않으므로, 단독 호출은 executor
///   없이 두어 내부 exclusive 트랜잭션을 쓰게 한다.
bool scopeSnapshotMatchesLive({
  required UploadRunSnapshot expected,
  required String? liveOwner,
  required Map<String, Object?>? liveContext,
  required String liveLocal,
}) {
  if (liveOwner == null || liveContext == null) return false;
  return expected.matches(
      owner: liveOwner, context: liveContext, local: liveLocal);
}

/// Pre-send session attempt bookkeeping (P1-1): call this with the handshake
/// session request *before* it is sent. Records `attempt_session:<id>` and
/// publishes the prefs bridge `{run_id, session_id: null, attempt_id}` so a
/// rejected session still joins its health report to the server verdict.
/// Never throws: bookkeeping must not break the exchange.
Future<String?> recordUploadSessionAttempt({
  required CommunityStore store,
  required ({String owner, String loginEpoch}) identity,
  required Map<String, Object?> context,
  required Map<String, Object?> request,
  DatabaseExecutor? executor,
}) async {
  try {
    final dataset = context['dataset_key'];
    if (dataset is! String) return null;
    final local = await store.localDatasetId(executor);
    final state = SqlV3State(executor ?? store.db,
        v3StateScope(owner: identity.owner, dataset: dataset, local: local));
    await state.initialize();
    // P3-A: shared write path with linkSessionAttempt — records AND prunes
    // to 100 rows, so sustained rejections cannot accumulate unboundedly.
    final attemptId = await recordSessionAttemptRequest(state, request);
    if (attemptId == null) return null;
    // P2-C: same atomic helper as the uploader/envelope path.
    final runId = await resolveUploadRunId(
        store: store, context: context, owner: identity.owner,
        executor: executor);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        v3CorrelationPrefsKey(identity.owner),
        jsonEncode(v3CorrelationEntry(runId: runId, attemptId: attemptId)));
    return attemptId;
  } catch (_) {
    return null;
  }
}

/// Best-effort cross-lane bridge: the v3 lane publishes the current
/// (run_id, session_id, attempt_id) for health payloads to join on.
/// Authoritative records stay in the v3 lane; prefs is only the bridge.
String v3CorrelationPrefsKey(String owner) => 'v3_corr:$owner';

Map<String, Object?> v3CorrelationEntry({
  required String runId,
  required String attemptId,
  String? sessionId,
}) => {
      'run_id': runId,
      'session_id': sessionId,
      'attempt_id': attemptId,
    };

/// Publish the current correlation triple. Best effort: never throws.
Future<void> publishV3Correlation({
  required String owner,
  required String runId,
  required String attemptId,
  String? sessionId,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        v3CorrelationPrefsKey(owner),
        jsonEncode(v3CorrelationEntry(
            runId: runId, attemptId: attemptId, sessionId: sessionId)));
  } catch (_) {}
}

/// Read back the attempt id for a health payload. Null when absent or
/// malformed — health keeps `attempt_id: null` exactly as before.
String? healthAttemptIdFromCorr(String? stored) {
  if (stored == null) return null;
  try {
    final decoded = jsonDecode(stored);
    if (decoded is! Map) return null;
    final id = decoded['attempt_id'];
    return id is String && id.isNotEmpty ? id : null;
  } catch (_) {
    return null;
  }
}
