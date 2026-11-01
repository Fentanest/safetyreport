import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../community_store.dart';
import 'persistence.dart';

/// Durable v3 lane run identity, keyed by
/// (account, dataset_key, local dataset identity, campaign_generation).
///
/// Same key → same run_id across restarts; any key change → new run_id.
/// This is the B2 run_id source: `work_log.run_id = envelope.run_id =
/// community_v3_receipts.run_id`. No time-window approximation.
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
    final current = V3RunRecord.tryDecode(await state.read('run_identity'));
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
    await state.write('run_identity', record.toJson());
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

/// Resolve the v3 lane run id for an upload execution. Single shared helper
/// so the uploader (work_log row, uploader run record) and the v3 lane
/// (envelope) compute the identical value. Never throws for a missing
/// dataset key — callers fall back to a fresh uuid and keep uploading.
Future<String> resolveUploadRunId({
  required CommunityStore store,
  required Map<String, Object?> context,
  required String owner,
}) async {
  final dataset = context['dataset_key'];
  if (dataset is! String) return newUuidV4();
  final local = await store.localDatasetId();
  final state = SqlV3State(
      store.db, v3StateScope(owner: owner, dataset: dataset, local: local));
  await state.initialize();
  return SqlV3RunIdResolver(state).resolveRunId(
    account: owner,
    datasetKey: dataset,
    localDatasetId: local,
    campaignGeneration: context['campaign_generation'],
  );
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
}) async {
  try {
    final attemptId = request['attempt_id'];
    if (attemptId is! String || attemptId.isEmpty) return null;
    final dataset = context['dataset_key'];
    if (dataset is! String) return null;
    final local = await store.localDatasetId();
    final state = SqlV3State(
        store.db, v3StateScope(owner: identity.owner, dataset: dataset, local: local));
    await state.initialize();
    await state.write('attempt_session:$attemptId', {
      'session_id': null,
      'at_ms': DateTime.now().millisecondsSinceEpoch,
    });
    final runId = await SqlV3RunIdResolver(state).resolveRunId(
      account: identity.owner,
      datasetKey: dataset,
      localDatasetId: local,
      campaignGeneration: context['campaign_generation'],
    );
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
