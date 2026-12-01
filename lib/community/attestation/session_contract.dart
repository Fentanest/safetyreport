/// Attestation retry intent is separate from retryability. Failed/expired tokens
/// are never silently reused when the server asks for a fresh proof.
enum AttestationRetryMode { reattest, sameRequest }

AttestationRetryMode? attestationRetryMode(Object? value) => switch (value) {
  'reattest' => AttestationRetryMode.reattest,
  'same_request' => AttestationRetryMode.sameRequest,
  _ => null,
};

class IssuedUploadScope {
  IssuedUploadScope._(this.fields);
  final Map<String, Object?> fields;
  static const keys = [
    'account_id',
    'dataset_key',
    'connection_id',
    'consent_grant_id',
    'consent_epoch',
    'writer_epoch',
    'policy_version',
  ];
  factory IssuedUploadScope.fromJson(Map<String, Object?> value) {
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );
    for (final key in ['account_id', 'connection_id', 'consent_grant_id']) {
      if (value[key] is! String || !uuid.hasMatch(value[key] as String)) {
        throw const FormatException('upload_scope_invalid');
      }
    }
    if (value['dataset_key'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['dataset_key'] as String)) {
      throw const FormatException('upload_scope_invalid');
    }
    for (final key in ['consent_epoch', 'writer_epoch']) {
      final number = value[key];
      if (number is! int || number < 1 || number > 9007199254740991) {
        throw const FormatException('upload_scope_invalid');
      }
    }
    final policy = value['policy_version'];
    if (policy is! String || policy.isEmpty || policy.length > 40) {
      throw const FormatException('upload_scope_invalid');
    }
    return IssuedUploadScope._(
      Map.unmodifiable({for (final key in keys) key: value[key]}),
    );
  }
}

class IssuedUploadSession {
  IssuedUploadSession._({
    required this.sessionId,
    required this.keyId,
    required this.scope,
    required this.issuedAt,
    required this.expiresAt,
    required this.renewAfter,
  });
  final String sessionId, keyId;
  final IssuedUploadScope scope;
  final DateTime issuedAt, expiresAt, renewAfter;
  factory IssuedUploadSession.fromJson(Map<String, Object?> value) {
    if (value['protocol'] != 3 ||
        value['purpose'] != 'upload' ||
        value['upload_scope'] is! Map) {
      throw const FormatException('upload_session_invalid');
    }
    final scope = IssuedUploadScope.fromJson(
      (value['upload_scope'] as Map).cast<String, Object?>(),
    );
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );
    for (final key in ['session_id', 'key_id']) {
      if (value[key] is! String || !uuid.hasMatch(value[key] as String)) {
        throw const FormatException('upload_session_invalid');
      }
    }
    // Upload policy is authoritative inside upload_scope. The shared response
    // schema allows the consent-only top-level policy fields to be null.
    // A supplied non-null duplicate must still agree; never substitute it.
    if (!value.containsKey('policy_version') ||
        value['account_id'] != scope.fields['account_id'] ||
        (value['policy_version'] != null &&
            value['policy_version'] != scope.fields['policy_version'])) {
      throw const FormatException('upload_session_scope_mismatch');
    }
    DateTime time(String key) {
      final raw = value[key];
      final time = raw is String && raw.endsWith('Z')
          ? DateTime.tryParse(raw)
          : null;
      if (time == null) {
        throw const FormatException('upload_session_time_invalid');
      }
      return time;
    }

    final issued = time('issued_at'),
        expires = time('expires_at'),
        renew = time('renew_after');
    if (!expires.isAfter(issued) ||
        expires.difference(issued) > const Duration(hours: 1) ||
        renew.isBefore(issued) ||
        !renew.isBefore(expires)) {
      throw const FormatException('upload_session_time_invalid');
    }
    return IssuedUploadSession._(
      sessionId: value['session_id'] as String,
      keyId: value['key_id'] as String,
      scope: scope,
      issuedAt: issued,
      expiresAt: expires,
      renewAfter: renew,
    );
  }
  Map<String, Object?> get signingScope => Map.unmodifiable({
    ...scope.fields,
    'session_id': sessionId,
    'key_id': keyId,
  });
}

class IssuedConsentProof {
  IssuedConsentProof._(this.fields);
  final Map<String, Object?> fields;
  factory IssuedConsentProof.fromJson(Map<String, Object?> value) {
    final uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );
    if (value['protocol'] is! int ||
        value['protocol'] != 3 ||
        value['purpose'] != 'consent') {
      throw const FormatException('consent_proof_invalid');
    }
    for (final key in ['proof_id', 'account_id', 'challenge_id', 'key_id']) {
      if (value[key] is! String || !uuid.hasMatch(value[key] as String)) {
        throw const FormatException('consent_proof_invalid');
      }
    }
    if (value['policy_version'] is! String ||
        (value['policy_version'] as String).isEmpty ||
        value['policy_sha256'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(value['policy_sha256'] as String)) {
      throw const FormatException('consent_proof_invalid');
    }
    DateTime time(String key) {
      final raw = value[key];
      final parsed = raw is String && raw.endsWith('Z')
          ? DateTime.tryParse(raw)
          : null;
      if (parsed == null) {
        throw const FormatException('consent_proof_time_invalid');
      }
      return parsed;
    }

    final issued = time('issued_at'), expires = time('expires_at');
    if (!expires.isAfter(issued) ||
        expires.difference(issued) > const Duration(minutes: 10)) {
      throw const FormatException('consent_proof_time_invalid');
    }
    return IssuedConsentProof._(
      Map.unmodifiable(Map<String, Object?>.from(value)),
    );
  }
}

final _takeoverUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _takeoverHash = RegExp(r'^[0-9a-f]{64}$');

String? parseWriterTargetToken(Object? value) =>
    value is String && _takeoverHash.hasMatch(value) ? value : null;

final class IssuedTakeoverProof {
  IssuedTakeoverProof._(this.proofId, this.expiresAt);

  final String proofId;
  final DateTime expiresAt;

  factory IssuedTakeoverProof.fromJson(Map<String, Object?> value) {
    const invalid = FormatException('takeover_proof_invalid');
    if (value['protocol'] is! int ||
        value['protocol'] != 3 ||
        value['purpose'] != 'takeover') {
      throw invalid;
    }
    for (final key in [
      'proof_id',
      'account_id',
      'attempt_id',
      'challenge_id',
      'key_id',
    ]) {
      final id = value[key];
      if (id is! String || !_takeoverUuid.hasMatch(id)) throw invalid;
    }
    if ((value['attempt_id'] as String)[14] != '4' ||
        parseWriterTargetToken(value['dataset_key']) == null ||
        parseWriterTargetToken(value['expected_writer_token']) == null) {
      throw invalid;
    }
    DateTime parseTime(String key) {
      final raw = value[key];
      if (raw is! String ||
          !RegExp(
            r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
          ).hasMatch(raw)) {
        throw invalid;
      }
      final result = DateTime.tryParse(raw);
      if (result == null ||
          result.toIso8601String().substring(0, 19) != raw.substring(0, 19)) {
        throw invalid;
      }
      return result;
    }

    final issued = parseTime('issued_at');
    final expires = parseTime('expires_at');
    if (!expires.isAfter(issued) ||
        expires.difference(issued) > const Duration(minutes: 10)) {
      throw invalid;
    }
    return IssuedTakeoverProof._(value['proof_id'] as String, expires);
  }
}
