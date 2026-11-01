// Campaign reconcile coverage (A2-2, stage 1 skeleton).
//
// Pure offline logic. Coverage asks: does the caller's dataset hold a
// receipt for the SAME content key that finished parsing? Public visibility
// is NOT a coverage condition (not_public but covered stays covered).
// Completion additionally requires a verified server certificate and
// unresolved == 0; clients never mark complete on their own.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/canonical.dart';

/// Reasons a target entry can show up in reconcile `missing`.
class ReconcileReasons {
  static const rawMissing = 'raw_missing';
  static const unresolved = 'unresolved';
  static const parsePending = 'parse_pending';
  static const parseFailed = 'parse_failed';
  static const needsSourceDevice = 'needs_source_device';
  static const superseded = 'superseded';
}

class ReconcileMissing {
  const ReconcileMissing({
    required this.sourceReportKey,
    required this.rawSha256,
    required this.supplementSha256,
    required this.contentRevision,
    required this.reason,
  });

  final String sourceReportKey;
  final String? rawSha256;
  final String? supplementSha256;
  final int? contentRevision;
  final String reason;

  Map<String, Object?> toJson() => {
    'source_report_key': sourceReportKey,
    'raw_sha256': rawSha256,
    'supplement_sha256': supplementSha256,
    'content_revision': contentRevision,
    'reason': reason,
  };
}

/// Minimal receipt view needed for offline coverage. `protocol`/`generation`
/// distinguish v2 or other-generation receipts (never covering).
class ReconcileReceipt {
  const ReconcileReceipt({
    required this.contentKey,
    required this.generation,
    required this.protocol,
    required this.parseState,
    required this.isPublic,
    this.approvedExclusion = false,
  });

  final String contentKey;
  final int generation;
  final int protocol;

  /// `parsed`, `parse_pending`, `parse_failed_retryable`,
  /// `parse_failed_permanent`.
  final String parseState;
  final bool isPublic;
  final bool approvedExclusion;
}

class ReconcileResult {
  const ReconcileResult({
    required this.targetCount,
    required this.coveredCount,
    required this.approvedExclusionCount,
    required this.unresolvedCount,
    required this.missing,
    required this.coveredKeys,
  });

  final int targetCount;
  final int coveredCount;
  final int approvedExclusionCount;
  final int unresolvedCount;
  final List<ReconcileMissing> missing;
  final Set<String> coveredKeys;

  Map<String, Object?> toJson() => {
    'target_count': targetCount,
    'covered_count': coveredCount,
    'approved_exclusion_count': approvedExclusionCount,
    'unresolved_count': unresolvedCount,
    'missing': [for (final m in missing) m.toJson()],
  };
}

/// Logical content key: account + dataset + source key + raw + supplement +
/// revision (contract README). Canonical-hashed so key derivation is stable.
String reconcileContentKey({
  required String accountId,
  required String datasetKey,
  required String sourceReportKey,
  required String? rawSha256,
  required String? supplementSha256,
  required int contentRevision,
}) {
  final value = {
    'account_id': accountId,
    'dataset_key': datasetKey,
    'source_report_key': sourceReportKey,
    'raw_sha256': rawSha256,
    'supplement_sha256': supplementSha256,
    'content_revision': contentRevision,
  };
  return sha256.convert(utf8.encode(canonicalV3(value))).toString();
}

/// Local coverage estimate for one scope (device or account).
///
/// REFERENCE ONLY — never a completion or diff basis. Completion and the
/// coverage diff are decided from the server reconcile response alone
/// (see `reconcile_client.dart`); this estimate only helps the client
/// decide what to put in the next reconcile request.
/// * target = device list ∪ server list ∪ previous unmet − approved exclusions
/// * raw null → unresolved (`raw_missing`)
/// * same content key with finished parsing → covered even when not_public
/// * any failed parse (retryable or permanent, like the server) → missing
/// * v2 or other-generation receipts → not covering (missing/superseded)
/// * previous goals absent from both lists → `needs_source_device`
ReconcileResult computeLocalCoverageEstimate({
  required Set<String> deviceKeys,
  required Map<String, ReconcileReceipt> serverByContentKey,
  required Set<String> serverKeys,
  required Set<String> approvedExclusions,
  required Set<String> previousUnmet,
  required Map<String, ({String? raw, String? supplement, int? revision, String sourceKey})> metaByContentKey,
  required int generation,
}) {
  final target = <String>{...deviceKeys, ...serverKeys, ...previousUnmet}
    ..removeAll(approvedExclusions);
  final missing = <ReconcileMissing>[];
  final covered = <String>{};
  var approvedCount = 0;
  for (final key in approvedExclusions) {
    if (deviceKeys.contains(key) || serverKeys.contains(key) || previousUnmet.contains(key)) {
      approvedCount++;
    }
  }

  String sourceOf(String key) => metaByContentKey[key]?.sourceKey ?? key;
  for (final key in target.toList()..sort()) {
    final meta = metaByContentKey[key];
    if (meta == null || meta.raw == null) {
      missing.add(
        ReconcileMissing(
          sourceReportKey: sourceOf(key),
          rawSha256: meta?.raw,
          supplementSha256: meta?.supplement,
          contentRevision: meta?.revision,
          reason: previousUnmet.contains(key) && !deviceKeys.contains(key) && !serverKeys.contains(key)
              ? ReconcileReasons.needsSourceDevice
              : ReconcileReasons.rawMissing,
        ),
      );
      continue;
    }
    final receipt = serverByContentKey[key];
    if (receipt == null) {
      if (previousUnmet.contains(key) && !deviceKeys.contains(key)) {
        missing.add(
          ReconcileMissing(
            sourceReportKey: sourceOf(key),
            rawSha256: meta.raw,
            supplementSha256: meta.supplement,
            contentRevision: meta.revision,
            reason: ReconcileReasons.needsSourceDevice,
          ),
        );
      } else {
        missing.add(
          ReconcileMissing(
            sourceReportKey: sourceOf(key),
            rawSha256: meta.raw,
            supplementSha256: meta.supplement,
            contentRevision: meta.revision,
            reason: ReconcileReasons.parsePending,
          ),
        );
      }
      continue;
    }
    if (receipt.protocol != 3 || receipt.generation != generation) {
      missing.add(
        ReconcileMissing(
          sourceReportKey: sourceOf(key),
          rawSha256: meta.raw,
          supplementSha256: meta.supplement,
          contentRevision: meta.revision,
          reason: ReconcileReasons.superseded,
        ),
      );
      continue;
    }
    switch (receipt.parseState) {
      case 'parsed':
        // Covered even when not_public (visibility is not coverage).
        covered.add(key);
      case 'parse_pending':
        missing.add(
          ReconcileMissing(
            sourceReportKey: sourceOf(key),
            rawSha256: meta.raw,
            supplementSha256: meta.supplement,
            contentRevision: meta.revision,
            reason: ReconcileReasons.parsePending,
          ),
        );
      case 'parse_failed_retryable':
      case 'parse_failed_permanent':
        // Server parity: parse_state failed/dead is always parse_failed
        // (missing), never covered. The reconcile missing reason enum has
        // no permanent/retryable split.
        missing.add(
          ReconcileMissing(
            sourceReportKey: sourceOf(key),
            rawSha256: meta.raw,
            supplementSha256: meta.supplement,
            contentRevision: meta.revision,
            reason: ReconcileReasons.parseFailed,
          ),
        );
      default:
        missing.add(
          ReconcileMissing(
            sourceReportKey: sourceOf(key),
            rawSha256: meta.raw,
            supplementSha256: meta.supplement,
            contentRevision: meta.revision,
            reason: ReconcileReasons.unresolved,
          ),
        );
    }
  }
  return ReconcileResult(
    targetCount: target.length,
    coveredCount: covered.length,
    approvedExclusionCount: approvedCount,
    unresolvedCount: missing.length,
    missing: missing,
    coveredKeys: covered,
  );
}

/// Device completion: the caller's own device target fully covered.
/// Account completion: the active-writer fixed list fully covered. Both
/// additionally require a verified server certificate (checked by
/// [completeAllowed]).
bool deviceScopeComplete(ReconcileResult result) =>
    result.unresolvedCount == 0 && result.targetCount > 0;

bool accountScopeComplete(ReconcileResult result, Set<String> activeWriterFixed) {
  if (activeWriterFixed.isEmpty) return false;
  for (final key in activeWriterFixed) {
    if (!result.coveredKeys.contains(key)) return false;
  }
  return true;
}

/// Completion gate: unresolved must be 0 AND a verified server certificate
/// must be present. The client never completes on certificate == null.
bool completeAllowed(ReconcileResult result, {required bool certificateVerified}) =>
    result.unresolvedCount == 0 && certificateVerified;

/// Takeover diff between the previous board and the current one: dropped
/// previous goals stay pending as needing the source device.
({List<String> kept, List<String> added, List<String> droppedNeedsSourceDevice}) takeoverDiff(
  Set<String> previous,
  Set<String> current,
) => (
  kept: (previous.intersection(current).toList()..sort()),
  added: (current.difference(previous).toList()..sort()),
  droppedNeedsSourceDevice: (previous.difference(current).toList()..sort()),
);
