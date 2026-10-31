// Campaign run identity key and deterministic start dispersion (A2-1).
//
// Contract-independent pure part (stage 1): no dependency on
// contracts/community-ingest-v3. The run_id value itself is NOT persisted
// here; its source is W4 (v3 lane owner). This package only declares the
// abstract [CampaignRunIdResolver] interface and uses fakes in tests (B2).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Identifies one campaign run: account + dataset + local DB identity +
/// server campaign generation. The v3 lane (W4) owns the mapping of this key
/// to a persisted v4 UUID run_id.
class CampaignRunKey {
  CampaignRunKey({
    required this.accountId,
    required this.datasetKey,
    required this.localDatasetId,
    required this.generation,
  }) {
    if (generation < 1) {
      throw ArgumentError('generation must be >= 1');
    }
    if (datasetKey.length != 64) {
      throw ArgumentError('datasetKey must be 64 hex chars');
    }
  }

  final String accountId;
  final String datasetKey;
  final String localDatasetId;
  final int generation;

  String get keyString =>
      '$accountId|$datasetKey|$localDatasetId|$generation';

  /// Stable hash of the key, usable as a storage primary key.
  String get stableId =>
      sha256.convert(utf8.encode('campaign-run|$keyString')).toString();

  @override
  bool operator ==(Object other) =>
      other is CampaignRunKey && other.keyString == keyString;

  @override
  int get hashCode => keyString.hashCode;

  @override
  String toString() => 'CampaignRunKey($keyString)';
}

/// Deterministic start dispersion in [0, 60 minutes).
///
/// Derived from the first 4 bytes of sha256(keyString) mod 3600 seconds, so
/// every install/account/dataset/generation spreads blue without any random
/// source or server round trip. Pure and stable across restarts.
Duration campaignStartDelay(CampaignRunKey key) {
  final digest = sha256.convert(utf8.encode(key.keyString)).bytes;
  final value = (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3];
  return Duration(seconds: value % 3600);
}

/// Abstract run_id source owned by W4 (v3 lane).
///
/// Production implementations live outside `campaign/**`. Stage-1 code only
/// depends on this interface; tests use [FakeCampaignRunIdResolver].
abstract class CampaignRunIdResolver {
  Future<String?> resolveRunId(CampaignRunKey key);
}

/// In-memory fake for unit tests. Never persisted.
class FakeCampaignRunIdResolver implements CampaignRunIdResolver {
  FakeCampaignRunIdResolver([Map<String, String>? seed]) {
    if (seed != null) ids.addAll(seed);
  }

  final ids = <String, String>{};
  int calls = 0;

  void bind(CampaignRunKey key, String runId) => ids[key.keyString] = runId;

  @override
  Future<String?> resolveRunId(CampaignRunKey key) async {
    calls++;
    return ids[key.keyString];
  }
}
