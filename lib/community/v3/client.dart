import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import '../attestation/handshake.dart';
import '../attestation/session_contract.dart';
import '../attestation/attestation_issue.dart';
import 'canonical.dart';

class V3Failure extends AttestationExchangeFailure {
  const V3Failure(
    super.code, {
    required super.retryable,
    super.mode,
    super.retryAfter,
    this.reason,
  });
  final String? reason;
}

abstract class V3Api {
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  });
}

class V3Http implements V3Api, AttestationTransport {
  V3Http({
    required this.origin,
    required this.publicKey,
    required this.client,
    required this.token,
    required this.current,
  });
  final String origin, publicKey;
  final http.Client client;
  final Future<String?> Function({String? rejected}) token;
  final Future<bool> Function() current;
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> body) =>
      post('community-ingest-v3/attestation/nonce', body);
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> body) =>
      post('community-ingest-v3/attestation/session', body);
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    if (!RegExp(
      r'^community-(ingest-v3|account)(/[a-z/-]+)?$',
    ).hasMatch(route)) {
      throw ArgumentError('route');
    }
    final plain = utf8.encode(canonicalV3(body));
    if (plain.length > 3 * 1024 * 1024) {
      throw const V3Failure('envelope_too_large', retryable: false);
    }
    final bytes = compressed ? gzip.encode(plain) : plain;
    String? rejected;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!await current()) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      final access = await token(rejected: rejected);
      if (access == null || !await current()) {
        throw const V3Failure('needs_auth', retryable: false);
      }
      final req = http.Request('POST', Uri.parse('$origin/functions/v1/$route'))
        ..headers.addAll({
          'Authorization': 'Bearer $access',
          'apikey': publicKey,
          'Content-Type': 'application/json',
          if (compressed) 'Content-Encoding': 'gzip',
        })
        ..bodyBytes = bytes;
      final response = await client
          .send(req)
          .timeout(const Duration(seconds: 30));
      final responseBytes = <int>[];
      await (() async {
        await for (final chunk in response.stream) {
          if (responseBytes.length + chunk.length > 1024 * 1024) {
            throw const FormatException('response_too_large');
          }
          responseBytes.addAll(chunk);
        }
      })().timeout(const Duration(seconds: 30));
      if (response.statusCode == 401 && attempt == 0) {
        rejected = access;
        continue;
      }
      final value = jsonDecode(utf8.decode(responseBytes));
      if (value is! Map) throw const FormatException('response_invalid');
      if (!await current()) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final e = value['error'] is Map ? value['error'] as Map : const {};
        final code = e['code'];
        final seconds =
            int.tryParse(response.headers['retry-after'] ?? '') ??
            (e['retry_after_seconds'] is int
                ? e['retry_after_seconds'] as int
                : 30);
        throw V3Failure(
          code is String && RegExp(r'^[a-z0-9_]{1,80}$').hasMatch(code)
              ? code
              : 'request_failed',
          retryable:
              e['retryable'] == true ||
              response.statusCode == 429 ||
              response.statusCode >= 500,
          mode: attestationRetryMode(e['retry_mode']),
          reason: publicAttestationReason(e['reason_code']),
          retryAfter: Duration(seconds: seconds.clamp(1, 86400)),
        );
      }
      return value.cast<String, Object?>();
    }
    throw const V3Failure('needs_auth', retryable: false);
  }
}
