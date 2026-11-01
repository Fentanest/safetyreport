// Reconcile response validation + cursor handling (A2-2, stage 2).
//
// Offline only, no HTTP. Driven by the real contract
// `contracts/community-ingest-v3` (byte-identical to map 56f026e after the
// S1-mobile rebase) and its `vectors/reconcile.json`:
//   * request cursor: null or 64 lowercase hex (contract pattern)
//   * response next_cursor: opaque 1..200 chars, echoed back untouched
//   * `device` block: own-device counts + pending/complete + certificate
//   * completion: unresolved == 0 AND a consistent, verified certificate.
//     Missing/unverified/inconsistent certificate never completes.
library;

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

const reconcileStates = [
  'manifest_incomplete',
  'pending',
  'superseded_waiting',
  'complete',
];

const reconcileScopes = ['device', 'account'];

const reconcileMissingReasons = [
  'raw_missing',
  'unresolved',
  'parse_pending',
  'parse_failed',
  'needs_source_device',
  'superseded',
];

const deviceStates = ['pending', 'complete'];

const certificateStatuses = ['complete', 'completed_with_gaps'];

enum ReconcileClientFault {
  none,
  missingField,
  badEnum,
  countsMismatch,
  badCursor,
  badMissing,
  badDevice,
  badCertificate,
}

/// Request cursor rule (reconcile-request.schema.json): null or 64 hex.
bool isValidReconcileRequestCursor(String? cursor) =>
    cursor == null || _hex64.hasMatch(cursor);

/// Response cursor is opaque (1..200 chars); pass through untouched.
bool isValidReconcileResponseCursor(Object? cursor) =>
    cursor == null ||
    (cursor is String && cursor.isNotEmpty && cursor.length <= 200);

bool _isInt(Object? v) => v is int && v >= 0 && v <= 9007199254740991;

ReconcileClientFault _checkCounts(Map<String, Object?> m) {
  final target = m['target_count'];
  final covered = m['covered_count'];
  final approved = m['approved_exclusion_count'];
  final unresolved = m['unresolved_count'];
  if (!_isInt(target) || !_isInt(covered) || !_isInt(approved) || !_isInt(unresolved)) {
    return ReconcileClientFault.countsMismatch;
  }
  if ((target as int) != (covered as int) + (approved as int) + (unresolved as int)) {
    return ReconcileClientFault.countsMismatch;
  }
  return ReconcileClientFault.none;
}

ReconcileClientFault _checkMissing(Object? missing) {
  if (missing is! List || missing.length > 500) {
    return ReconcileClientFault.badMissing;
  }
  for (final entry in missing) {
    if (entry is! Map) return ReconcileClientFault.badMissing;
    final key = entry['source_report_key'];
    if (key is! String || !_hex64.hasMatch(key)) {
      return ReconcileClientFault.badMissing;
    }
    for (final hexField in ['raw_sha256', 'supplement_sha256']) {
      final value = entry[hexField];
      if (value != null && (value is! String || !_hex64.hasMatch(value))) {
        return ReconcileClientFault.badMissing;
      }
    }
    final revision = entry['content_revision'];
    if (revision != null && (!_isInt(revision) || (revision as int) < 1)) {
      return ReconcileClientFault.badMissing;
    }
    if (!reconcileMissingReasons.contains(entry['reason'])) {
      return ReconcileClientFault.badMissing;
    }
  }
  return ReconcileClientFault.none;
}

/// Device block validation. The block is optional in the contract: a null
/// (absent) device block means "device verdict unavailable", never an
/// error (P3-3). A present block must carry its 6 fields, satisfy the
/// counts invariant, and — when it carries a certificate — that device
/// certificate must agree with the enclosing response ids and the device
/// block counts (shape alone is not enough, P2-1).
ReconcileClientFault _checkDevice(Object? device, Map<String, Object?> response) {
  if (device == null) return ReconcileClientFault.none;
  if (device is! Map) return ReconcileClientFault.badDevice;
  final block = device.cast<String, Object?>();
  for (final field in [
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
    'certificate',
    'state',
  ]) {
    if (!block.containsKey(field)) return ReconcileClientFault.badDevice;
  }
  final counts = _checkCounts(block);
  if (counts != ReconcileClientFault.none) return ReconcileClientFault.badDevice;
  if (!deviceStates.contains(block['state'])) {
    return ReconcileClientFault.badDevice;
  }
  final cert = block['certificate'];
  if (cert != null) {
    if (cert is! Map) return ReconcileClientFault.badDevice;
    final certMap = cert.cast<String, Object?>();
    if (_checkCertificate(certMap, deviceScope: 'device') !=
        ReconcileClientFault.none) {
      return ReconcileClientFault.badDevice;
    }
    for (final field in ['campaign_generation', 'manifest_version', 'run_id']) {
      if (certMap[field] != response[field]) {
        return ReconcileClientFault.badDevice;
      }
    }
    for (final field in ['target_count', 'covered_count', 'approved_exclusion_count', 'unresolved_count']) {
      if (certMap[field] != block[field]) {
        return ReconcileClientFault.badDevice;
      }
    }
  }
  return ReconcileClientFault.none;
}

/// Certificate consistency (completion.schema.json shape + cross-checks
/// against the enclosing reconcile counts/ids). `deviceScope` is the scope
/// the certificate must claim ('device' inside the device block, the
/// response scope at top level).
ReconcileClientFault _checkCertificate(Map<String, Object?> cert, {required String deviceScope}) {
  for (final field in [
    'protocol',
    'certificate_id',
    'purpose',
    'account_id',
    'dataset_key',
    'campaign_generation',
    'manifest_version',
    'run_id',
    'writer_epoch',
    'target_sha256',
    'manifest_sha256',
    'status',
    'scope',
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
  ]) {
    if (!cert.containsKey(field)) return ReconcileClientFault.badCertificate;
  }
  if (cert['protocol'] != 3) return ReconcileClientFault.badCertificate;
  if (cert['purpose'] != 'campaign') return ReconcileClientFault.badCertificate;
  if (cert['scope'] != deviceScope) return ReconcileClientFault.badCertificate;
  if (!certificateStatuses.contains(cert['status'])) {
    return ReconcileClientFault.badCertificate;
  }
  final counts = _checkCounts(cert);
  if (counts != ReconcileClientFault.none) {
    return ReconcileClientFault.badCertificate;
  }
  if ((cert['unresolved_count'] as int) != 0) {
    return ReconcileClientFault.badCertificate;
  }
  final target = cert['target_sha256'];
  final manifest = cert['manifest_sha256'];
  if (target is! String || !_hex64.hasMatch(target)) {
    return ReconcileClientFault.badCertificate;
  }
  if (manifest is! String || !_hex64.hasMatch(manifest)) {
    return ReconcileClientFault.badCertificate;
  }
  return ReconcileClientFault.none;
}

/// Full offline validation of a reconcile response body.
ReconcileClientFault validateReconcileResponse(Map<String, Object?> response) {
  for (final field in [
    'protocol',
    'campaign_generation',
    'manifest_version',
    'run_id',
    'state',
    'scope',
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
    'next_cursor',
    'missing',
    'certificate',
  ]) {
    if (!response.containsKey(field)) return ReconcileClientFault.missingField;
  }
  // `device` is optional in the contract; absence means "device verdict
  // unavailable" (P3-3). Presence with a wrong shape is still a fault.
  if (response['protocol'] != 3) return ReconcileClientFault.badEnum;
  if (!reconcileStates.contains(response['state'])) {
    return ReconcileClientFault.badEnum;
  }
  final scope = response['scope'];
  if (!reconcileScopes.contains(scope)) return ReconcileClientFault.badEnum;
  if (response['campaign_generation'] is! int) {
    return ReconcileClientFault.badEnum;
  }
  if (_checkCounts(response) != ReconcileClientFault.none) {
    return ReconcileClientFault.countsMismatch;
  }
  if (!isValidReconcileResponseCursor(response['next_cursor'])) {
    return ReconcileClientFault.badCursor;
  }
  if (_checkMissing(response['missing']) != ReconcileClientFault.none) {
    return ReconcileClientFault.badMissing;
  }
  if (_checkDevice(response['device'], response) != ReconcileClientFault.none) {
    return ReconcileClientFault.badDevice;
  }
  final cert = response['certificate'];
  if (cert != null) {
    if (cert is! Map) return ReconcileClientFault.badCertificate;
    final certMap = cert.cast<String, Object?>();
    if (_checkCertificate(certMap, deviceScope: scope as String) !=
        ReconcileClientFault.none) {
      return ReconcileClientFault.badCertificate;
    }
    // Certificate must agree with the enclosing response.
    for (final field in ['campaign_generation', 'manifest_version', 'run_id', 'target_count', 'covered_count', 'approved_exclusion_count', 'unresolved_count']) {
      if (certMap[field] != response[field]) {
        return ReconcileClientFault.badCertificate;
      }
    }
  }
  return ReconcileClientFault.none;
}

class ReconcileCompletionView {
  const ReconcileCompletionView({
    required this.deviceComplete,
    required this.accountComplete,
    required this.deviceCompletionAllowed,
    required this.accountCompletionAllowed,
  });

  /// Own-device target fully covered (device block complete + unresolved 0).
  final bool deviceComplete;

  /// Top-level (account) scope fully covered.
  final bool accountComplete;

  /// Device scope may complete on its own device certificate
  /// (scope=device, consistent, verified) even while account is pending
  /// (P2-1: `device_complete_account_pending` vector).
  final bool deviceCompletionAllowed;

  /// Account scope needs the top-level certificate under the same rule.
  final bool accountCompletionAllowed;

  /// Either scope allowed. Kept for callers that only need "can finish".
  bool get completionAllowed =>
      deviceCompletionAllowed || accountCompletionAllowed;
}

/// Binds a certificate to this run and session (P3-1). The completion
/// schema has no signature field, so "verification" on the client is this
/// cross-check: the certificate must name the current account, dataset,
/// manifest digest, run_id, generation and manifest version. A certificate
/// cut for another run or board never counts, even when internally
/// consistent.
bool certificateBindingMatches(
  Map<String, Object?> cert, {
  required String accountId,
  required String datasetKey,
  required String manifestSha256,
  required String runId,
  required int generation,
  required String manifestVersion,
}) =>
    cert['account_id'] == accountId &&
    cert['dataset_key'] == datasetKey &&
    cert['manifest_sha256'] == manifestSha256 &&
    cert['run_id'] == runId &&
    cert['campaign_generation'] == generation &&
    cert['manifest_version'] == manifestVersion;

/// Completion view of a validated response, decided per scope (P2-1).
/// Each scope needs its own consistent, verified certificate; a missing,
/// inconsistent or unverified certificate never completes its scope.
ReconcileCompletionView reconcileCompletionView(
  Map<String, Object?> response, {
  required bool deviceCertificateVerified,
  required bool accountCertificateVerified,
}) {
  final deviceRaw = response['device'];
  final device = deviceRaw is Map ? deviceRaw.cast<String, Object?>() : null;
  final deviceComplete = device != null &&
      device['state'] == 'complete' &&
      (device['unresolved_count'] as int?) == 0;
  final accountComplete = response['state'] == 'complete' &&
      (response['unresolved_count'] as int?) == 0;
  final valid =
      validateReconcileResponse(response) == ReconcileClientFault.none;
  final deviceCert = device?['certificate'];
  final accountCert = response['certificate'];
  return ReconcileCompletionView(
    deviceComplete: deviceComplete,
    accountComplete: accountComplete,
    deviceCompletionAllowed: deviceComplete &&
        deviceCert != null &&
        valid &&
        deviceCertificateVerified,
    accountCompletionAllowed: accountComplete &&
        accountCert != null &&
        valid &&
        accountCertificateVerified,
  );
}
