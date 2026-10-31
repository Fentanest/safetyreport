import 'client.dart';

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
