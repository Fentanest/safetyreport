import 'dart:convert';
import 'package:community_attestation/community_attestation.dart';
import 'package:crypto/crypto.dart';
import '../v3/canonical.dart';
import '../community_store.dart' show newUuidV4;
import 'session_contract.dart';

class AttestationExchangeFailure implements Exception {
  const AttestationExchangeFailure(
    this.code, {
    required this.retryable,
    this.mode,
    this.retryAfter = const Duration(seconds: 30),
  });
  bool get rateLimited => code == 'rate_limited';
  final String code;
  final bool retryable;
  final AttestationRetryMode? mode;
  final Duration retryAfter;
}

class SessionRateLimited extends AttestationExchangeFailure {
  const SessionRateLimited({required super.retryAfter})
    : super('rate_limited', retryable: true);
}

abstract class AttestationTransport {
  Future<Map<String, Object?>> nonce(Map<String, Object?> request);
  Future<Map<String, Object?>> session(Map<String, Object?> request);
}

/// Production implementations must encrypt the pending token and clear it on
/// logout/scope loss. The server never needs the client to log that token.
abstract class AttestationPendingStore {
  Future<Map<String, Object?>?> load(String scope);
  Future<void> save(String scope, Map<String, Object?> request);
  Future<void> clear(String scope);
}

class AttestationHandshake {
  AttestationHandshake({
    required this.provider,
    required this.transport,
    required this.pending,
    required this.current,
    Future<void> Function(Duration)? delay,
  }) : delay = delay ?? Future<void>.delayed;
  final AttestationProvider provider;
  final AttestationTransport transport;
  final AttestationPendingStore pending;
  final Future<bool> Function() current;
  final Future<void> Function(Duration) delay;

  Future<Map<String, Object?>> run({
    required Map<String, Object?> nonceScope,
    required String authGeneration,
    required int cloudProjectNumber,
    required Map<String, Object?> device,
    int maxAttempts = 3,

    /// Called with the session request body right before it is sent
    /// (new, resumed and retried attempts alike). Receivers must not throw;
    /// the handshake awaits it so pre-send bookkeeping lands first.
    Future<void> Function(Map<String, Object?> request)? onRequest,
  }) async {
    if (maxAttempts < 1) throw ArgumentError.value(maxAttempts, 'maxAttempts');
    // Snapshot caller inputs before the first await; a status refresh must not
    // change the request scope halfway through an exchange.
    nonceScope = Map<String, Object?>.unmodifiable(nonceScope);
    device = Map<String, Object?>.unmodifiable(device);
    final key = await provider.key();
    final publicKey = key['public_key_jwk'];
    if (publicKey is! Map) throw const FormatException('device_key_missing');
    final jwk = Map<String, Object?>.unmodifiable(
      publicKey.cast<String, Object?>(),
    );
    final fingerprint = sha256
        .convert(utf8.encode(canonicalV3(jwk)))
        .toString();
    final scope = sha256
        .convert(
          utf8.encode(
            canonicalV3({
              'nonce_scope': nonceScope,
              'auth_generation': authGeneration,
              'key_fingerprint': fingerprint,
              'project_number': cloudProjectNumber,
            }),
          ),
        )
        .toString();
    final saved = await pending.load(scope);
    var request = saved?['request'] is Map
        ? (saved!['request'] as Map).cast<String, Object?>()
        : null;
    Map<String, Object?>? nonceMetadata = saved?['nonce'] is Map
        ? (saved!['nonce'] as Map).cast<String, Object?>()
        : null;
    if (request != null && nonceMetadata == null) {
      await pending.clear(scope);
      request = null;
    }
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (!await current()) {
        await pending.clear(scope);
        throw const AttestationExchangeFailure(
          'context_mismatch',
          retryable: false,
        );
      }
      if (request == null) {
        final nonce = await transport.nonce({
          ...nonceScope,
          'protocol': 3,
          'request_id': newUuidV4(),
          'key_public_jwk': jwk,
        });
        nonceMetadata = Map<String, Object?>.unmodifiable(nonce);
        final hash = nonce['request_hash'];
        if (nonce['protocol'] != 3 ||
            hash is! String ||
            !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(hash) ||
            nonce['key_fingerprint'] != fingerprint) {
          throw const FormatException('attestation_nonce_invalid');
        }
        if (!await current()) {
          await pending.clear(scope);
          throw const AttestationExchangeFailure(
            'context_mismatch',
            retryable: false,
          );
        }
        final token = await provider.token(
          cloudProjectNumber: cloudProjectNumber,
          requestHash: hash,
        );
        request = {
          'protocol': 3,
          'request_id': newUuidV4(),
          'attempt_id': newUuidV4(),
          'challenge_id': nonce['challenge_id'],
          'provider': 'play_integrity',
          'integrity_token': token,
          'client_reported_device': Map<String, Object?>.from(device),
        };
        await pending.save(scope, {'request': request, 'nonce': nonceMetadata});
      }
      if (!await current()) {
        await pending.clear(scope);
        throw const AttestationExchangeFailure(
          'context_mismatch',
          retryable: false,
        );
      }
      try {
        await onRequest?.call(request);
        final response = await transport.session(
          Map<String, Object?>.unmodifiable(request),
        );
        if (!await current()) {
          throw const AttestationExchangeFailure(
            'context_mismatch',
            retryable: false,
          );
        }
        if (response['protocol'] is! int ||
            response['protocol'] != 3 ||
            response['purpose'] != nonceScope['purpose'] ||
            response['account_id'] != nonceScope['account_id']) {
          throw const FormatException('attestation_response_scope_invalid');
        }
        if (nonceScope['purpose'] == 'upload') {
          final issued = IssuedUploadSession.fromJson(response);
          if (issued.keyId != nonceMetadata?['key_id']) {
            throw const FormatException('upload_session_key_mismatch');
          }
        } else if (nonceScope['purpose'] == 'takeover') {
          IssuedTakeoverProof.fromJson(response);
          final binding = nonceScope['takeover_binding'];
          if (binding is! Map ||
              response['challenge_id'] != request['challenge_id'] ||
              response['key_id'] != nonceMetadata?['key_id'] ||
              response['dataset_key'] != nonceScope['dataset_key'] ||
              response['attempt_id'] != binding['attempt_id'] ||
              response['expected_writer_token'] !=
                  binding['expected_writer_token']) {
            throw const FormatException('takeover_proof_scope_invalid');
          }
        } else {
          IssuedConsentProof.fromJson(response);
          if (response['challenge_id'] != request['challenge_id'] ||
              response['key_id'] != nonceMetadata?['key_id'] ||
              response['policy_version'] != nonceScope['policy_version'] ||
              response['policy_sha256'] != nonceScope['policy_sha256'] ||
              response['proof_id'] is! String) {
            throw const FormatException('consent_proof_scope_invalid');
          }
        }
        await pending.clear(scope);
        return response;
      } on AttestationExchangeFailure catch (error) {
        if (error.mode != AttestationRetryMode.sameRequest ||
            !error.retryable) {
          await pending.clear(scope);
          request = null;
        }
        if (error.rateLimited) {
          throw SessionRateLimited(retryAfter: error.retryAfter);
        }
        if (!error.retryable ||
            attempt + 1 >= maxAttempts ||
            error.retryAfter.isNegative ||
            error.retryAfter > const Duration(seconds: 30)) {
          rethrow;
        }
        // same_request retains the exact body/request/attempt/token in durable storage.
        await delay(error.retryAfter);
      } on FormatException {
        await pending.clear(scope);
        rethrow;
      }
    }
    throw const AttestationExchangeFailure(
      'attestation_unavailable',
      retryable: true,
    );
  }
}
