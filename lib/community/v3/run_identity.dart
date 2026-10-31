import 'dart:convert';

import '../community_store.dart' show newUuidV4;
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
/// `health.attempt_id = upload session attempt_id`: the same session always
/// maps to the same attempt id, across restarts. Health payloads read it
/// back through the prefs bridge ([v3CorrelationPrefsKey]).
Future<String> noteUploadSessionAttempt(V3State state, String sessionId) async {
  final key = 'session_attempt:$sessionId';
  final existing = await state.read(key);
  final id = existing?['attempt_id'];
  if (id is String && id.isNotEmpty) return id;
  final attemptId = newUuidV4();
  await state.write(key, {
    'attempt_id': attemptId,
    'at_ms': DateTime.now().millisecondsSinceEpoch,
  });
  return attemptId;
}

/// Best-effort cross-lane bridge: the v3 lane publishes the current
/// (run_id, session_id, attempt_id) for health payloads to join on.
/// Authoritative records stay in the v3 lane; prefs is only the bridge.
String v3CorrelationPrefsKey(String owner) => 'v3_corr:$owner';

Map<String, Object?> v3CorrelationEntry({
  required String runId,
  required String sessionId,
  required String attemptId,
}) => {
      'run_id': runId,
      'session_id': sessionId,
      'attempt_id': attemptId,
    };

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
