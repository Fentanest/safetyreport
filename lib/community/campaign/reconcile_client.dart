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

ReconcileClientFault _checkDevice(Object? device) {
  if (device is! Map) return ReconcileClientFault.badDevice;
  for (final field in [
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
    'certificate',
    'state',
  ]) {
    if (!device.containsKey(field)) return ReconcileClientFault.badDevice;
  }
  final counts = _checkCounts(device.cast<String, Object?>());
  if (counts != ReconcileClientFault.none) return ReconcileClientFault.badDevice;
  if (!deviceStates.contains(device['state'])) {
    return ReconcileClientFault.badDevice;
  }
  final cert = device['certificate'];
  if (cert != null) {
    if (cert is! Map) return ReconcileClientFault.badDevice;
    if (_checkCertificate(cert.cast<String, Object?>(), deviceScope: 'device') !=
        ReconcileClientFault.none) {
      return ReconcileClientFault.badDevice;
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
    'device',
  ]) {
    if (!response.containsKey(field)) return ReconcileClientFault.missingField;
  }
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
  if (_checkDevice(response['device']) != ReconcileClientFault.none) {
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
    required this.completionAllowed,
  });

  /// Own-device target fully covered (device block complete + unresolved 0).
  final bool deviceComplete;

  /// Top-level (account) scope fully covered.
  final bool accountComplete;

  /// Either scope may complete only with a consistent, verified certificate.
  final bool completionAllowed;
}

/// Completion view of a validated response. `certificateVerified` is the
/// app-side verification result; false (or a missing/inconsistent
/// certificate) never completes — the certificate gate.
ReconcileCompletionView reconcileCompletionView(
  Map<String, Object?> response, {
  required bool certificateVerified,
}) {
  final device = (response['device'] as Map).cast<String, Object?>();
  final deviceComplete =
      device['state'] == 'complete' && (device['unresolved_count'] as int) == 0;
  final accountComplete = response['state'] == 'complete' &&
      (response['unresolved_count'] as int) == 0;
  final cert = response['certificate'];
  final consistent = cert != null &&
      validateReconcileResponse(response) == ReconcileClientFault.none;
  return ReconcileCompletionView(
    deviceComplete: deviceComplete,
    accountComplete: accountComplete,
    completionAllowed:
        (deviceComplete || accountComplete) && consistent && certificateVerified,
  );
}
