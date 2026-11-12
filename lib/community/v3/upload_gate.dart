import '../attestation/session_contract.dart';
import '../attestation/upload_session_cache.dart';
import 'persistence.dart' show SecureAttestationPending;
import 'client.dart';

enum V3UploadOperation { canIssueUploadSession, canUploadBatch }

/// The session-issuance gate deliberately does not require an existing session.
/// Unknown or malformed decisions never grant permission.
Future<Map<String, Object?>> requireV3UploadOperation(
  V3Api api,
  Map<String, Object?> context,
  V3UploadOperation operation,
) async {
  final response = await api.post('community-account/status', {
    'protocol': 1,
    'connection_id': context['connection_id'],
  });
  final operations = response['upload_allowed'];
  final key = operation == V3UploadOperation.canIssueUploadSession
      ? 'can_issue_upload_session'
      : 'can_upload_batch';
  final decision = operations is Map ? operations[key] : null;
  if (decision is! Map || decision['allowed'] is! bool) {
    throw const V3Failure('capability_unavailable', retryable: true);
  }
  if (decision['allowed'] == true) {
    if (decision['code'] != 'allowed') {
      throw const V3Failure('capability_unavailable', retryable: true);
    }
    return response;
  }
  const codes = {
    'authentication_required',
    'consent_required',
    'consent_revoked',
    'consent_outdated',
    'upgrade_reconsent_required',
    'recovery_required',
    'capability_unavailable',
    'ingest_paused',
    'ingest_stopped',
    'contract_unsupported',
    'connection_required',
    'writer_superseded',
    'session_binding_mismatch',
    'official_binding_mismatch',
    'upload_session_expired',
    'upload_session_required',
    'ownership_blocked',
  };
  final code = codes.contains(decision['code'])
      ? decision['code'] as String
      : 'blocked_gate';
  final reattest =
      code == 'upload_session_required' || code == 'upload_session_expired';
  throw V3Failure(
    code,
    queueHold: code == 'ownership_blocked',
    retryable:
        reattest ||
        {
          'capability_unavailable',
          'ingest_paused',
          'ingest_stopped',
        }.contains(code),
    mode: reattest ? AttestationRetryMode.reattest : null,
  );
}

Future<IssuedUploadSession> prepareV3UploadSession({
  required V3Api api,
  required Map<String, Object?> context,
  required String owner,
  required Future<Map<String, Object?>> Function() prove,
  required Future<bool> Function() current,
  Future<Map<String, Object?>> Function(Map<String, Object?> binding)?
  proveBound,
}) async {
  final binding = Map<String, Object?>.unmodifiable(context);
  Future<void> fence() async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  await fence();
  final before = await requireV3UploadOperation(
    api,
    binding,
    V3UploadOperation.canIssueUploadSession,
  );
  final account = before['account'];
  final epoch = account is Map ? account['consent_epoch'] : null;
  if (epoch is! int || epoch < 1) {
    throw const V3Failure('capability_unavailable', retryable: true);
  }
  await fence();
  final proofBinding = {
    for (final key in IssuedUploadScope.keys)
      key: key == 'account_id'
          ? owner
          : key == 'consent_epoch'
          ? epoch
          : binding[key],
  };
  final issued = IssuedUploadSession.fromJson(
    await (proveBound == null ? prove() : proveBound(proofBinding)),
  );
  await fence();
  if (issued.scope.fields['account_id'] != owner ||
      issued.scope.fields['consent_epoch'] != epoch ||
      [
        'dataset_key',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
        'policy_version',
      ].any((key) => issued.scope.fields[key] != binding[key])) {
    throw const V3Failure('context_mismatch', retryable: false);
  }
  // Status derives batch permission from the newly committed session for this
  // JWT auth-session + connection. It does not supply or replace signing scope.
  try {
    await requireV3UploadOperation(
      api,
      issued.scope.fields,
      V3UploadOperation.canUploadBatch,
    );
  } on V3Failure catch (error) {
    if (uploadSessionRejected(
      error.code,
      status: error.httpStatus,
      mode: error.mode,
    )) {
      await SecureAttestationPending.rejectUploadSession(issued.sessionId);
    }
    rethrow;
  }
  await fence();
  return issued;
}
