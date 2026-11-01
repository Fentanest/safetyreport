import 'client.dart';

/// Bundled default mirrors `contracts/community-ingest-v3/compat.json`
/// `advertise_v3` (currently false). A dedicated test asserts the two stay
/// in sync, so flipping the contract without touching this gate fails loudly.
const bool kBundledAdvertiseV3 = false;

/// v3 vs legacy routing decision. A1-2 connects the runtime to the server
/// advertisement instead of the compile-time flavor gate.
enum V3Activation { v3, v2 }

/// Decide the upload lane for a single stateless check.
///
/// Sticky activation (D23) lives in the uploader around this kernel: once a
/// scope is active it stays v3, and fetch failures/malformed/`[1]`-shaped
/// answers become lane retries instead of v2.
///
/// - `isStagingBuild` → v3 (D24: staging builds always use v3, no fetch,
///   no advertisement gate; the staging server is the v3 reference env).
/// - Live status advertising 3 (`[3]`, `[2, 3]`, ...) → v3.
///   The runtime `upload_allowed` gate still applies per execution.
/// - Live status without 3 (`[]`, 3-less list) or malformed → v2 here.
///   An active scope is handled by the caller (lane `ingest_stopped` or
///   `capability_unavailable` retry), never silent legacy.
/// - Live status missing (fetch failed) → bundled default
///   (`advertise_v3: false` → v2).
/// - Once v3 is decided for a run, failures never silently fall back to v2
///   (`requireV3Capability` doc): the v3 lane finishes with
///   cooldown/blocked_gate and the legacy lane is untouched.
V3Activation resolveV3Activation({
  required bool isStagingBuild,
  required Map<String, Object?>? liveStatus,
  required bool bundledAdvertiseV3,
}) {
  if (isStagingBuild) return V3Activation.v3;
  if (liveStatus != null) {
    try {
      requireV3Capability(liveStatus);
      return V3Activation.v3;
    } on V3Failure {
      return V3Activation.v2;
    }
  }
  return bundledAdvertiseV3 ? V3Activation.v3 : V3Activation.v2;
}

/// A v3-capable client has no v2 fallback, including after attestation failure.
/// Missing/malformed capability is unavailable, not a definitive rejection.
void requireV3Capability(Map<String, Object?>? status) {
  final ingest = status?['ingest'];
  final contracts = ingest is Map ? ingest['contracts'] : null;
  if (contracts is! List || contracts.any((value) => value is! int)) {
    throw const V3Failure('capability_unavailable', retryable: true);
  }
  if (contracts.isEmpty) {
    throw const V3Failure('ingest_stopped', retryable: true);
  }
  if (!contracts.contains(3)) {
    throw const V3Failure('contract_unsupported', retryable: false);
  }
}
