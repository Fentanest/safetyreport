// Debug canary adapter for the approved local harness. Never imported by app main.
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import '../community_store.dart' show newUuidV4;
import 'attestation_issue.dart';

class SpikeHarnessFailure implements Exception {
  const SpikeHarnessFailure(this.code, {this.reason});
  final String code;
  final String? reason;
}

class LocalSpikeHarness {
  LocalSpikeHarness(this.config, this.client);
  final Map<String, dynamic> config;
  final http.Client client;

  Uri endpoint(String name) {
    final uri = Uri.parse(config[name] as String);
    if (uri.scheme != 'http' ||
        !['127.0.0.1', 'localhost', '::1'].contains(uri.host) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const SpikeHarnessFailure('local_endpoint_required');
    }
    return uri;
  }

  Future<Map<String, dynamic>> post(
    String endpointName,
    Map<String, Object?> body, {
    bool diagnostics = false,
  }) async {
    final bytes = utf8.encode(jsonEncode(body));
    if (diagnostics && bytes.length > 16384) {
      throw const SpikeHarnessFailure('body_too_large');
    }
    final response = await client
        .post(
          endpoint(endpointName),
          headers: {
            'Authorization': 'Bearer ${config['jwt']}',
            'Content-Type': 'application/json',
            if (diagnostics) 'X-Diagnostics-Contract-Version': '1',
            if (diagnostics) 'Content-Encoding': 'gzip',
          },
          body: diagnostics ? gzip.encode(bytes) : bytes,
        )
        .timeout(const Duration(seconds: 20));
    if (response.bodyBytes.length > 65536) {
      throw const SpikeHarnessFailure('invalid_response');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw const SpikeHarnessFailure('invalid_response');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const SpikeHarnessFailure('invalid_response');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final error = decoded['error'];
      final code = error is Map ? error['code'] : error;
      throw SpikeHarnessFailure(
        code is String && RegExp(r'^[a-z0-9_]{1,80}$').hasMatch(code)
            ? code
            : 'request_failed',
        reason: error is Map
            ? publicAttestationReason(error['reason_code'])
            : null,
      );
    }
    return decoded;
  }

  Future<Map<String, dynamic>> nonce(Map<String, Object?> key) =>
      post('nonce_url', {
        'protocol': 3,
        'request_id': newUuidV4(),
        'purpose': 'consent',
        'account_id': config['account_id'],
        'key_public_jwk': key['public_key_jwk'],
        'policy_version': config['policy_version'],
        'policy_sha256': config['policy_sha256'],
        'connection_id': null,
        'dataset_key': null,
      });

  Future<void> session({
    required String attemptId,
    required Map<String, dynamic> challenge,
    required String token,
    required Map<String, Object?> device,
  }) async {
    await post('session_url', {
      'protocol': 3,
      'request_id': newUuidV4(),
      'attempt_id': attemptId,
      'challenge_id': challenge['challenge_id'],
      'provider': 'play_integrity',
      'integrity_token': token,
      'client_reported_device': {
        'manufacturer': device['manufacturer'],
        'model': device['model'],
        'android_release': device['android_version'],
        'sdk': device['sdk'],
        'security_patch': device['security_patch'],
      },
    });
  }

  Map<String, dynamic> diagnosticsBatch({
    required String attemptId,
    required bool accepted,
    String? failureCode,
    String? failurePhase,
    required Map<String, Object?> device,
  }) {
    final at = DateTime.now().toUtc().toIso8601String();
    final common = <String, Object?>{
      'contract_version': 1,
      'owner_user_id': config['account_id'],
      'install_id': config['install_id'],
    };
    final code = accepted ? 'completed' : 'request_failed';
    return {
      'attempt_id': attemptId,
      'owner_user_id': config['account_id'],
      'health_acked': false,
      'work_log_acked': false,
      'health': {
        ...common,
        'kind': 'health',
        'report_id': newUuidV4(),
        'observed_at_client': at,
        'app_version': device['app_version'] ?? '2.7.0',
        'stage': 'attestation',
        'result_code': code,
        'work_available_count': 1,
        'last_work_at_client': at,
        'next_work_at_client': null,
        'app_standby_bucket': 'unknown',
        'battery_restricted': null,
        'attempt_id': attemptId,
        if (!accepted && failureCode != null)
          ..._failureFields(failureCode, failurePhase),
        'client_reported_device': {
          'manufacturer': device['manufacturer'],
          'model': device['model'],
          'android_version': device['android_version'],
          'sdk': device['sdk'],
          'security_patch_date':
              RegExp(
                r'^\d{4}-\d{2}-\d{2}$',
              ).hasMatch('${device['security_patch'] ?? ''}')
              ? device['security_patch']
              : null,
        },
      },
      'work_log': {
        ...common,
        'kind': 'work_log',
        'stream_epoch': attemptId,
        'batch_id': newUuidV4(),
        'expected_ack_seq': 0,
        'gaps': <Object?>[],
        'rows': [
          {
            'seq': 1,
            'occurred_at_client': at,
            'run_id': attemptId,
            'category': 'attestation',
            'stage': 'attestation',
            'result_code': code,
            'counts': {
              'attempted': 1,
              'succeeded': accepted ? 1 : 0,
              'waiting': accepted ? 0 : 1,
            },
            'duration_ms': 0,
            'app_version': device['app_version'] ?? '2.7.0',
          },
        ],
      },
    };
  }

  Map<String, Object?> _failureFields(String code, String? phase) {
    final match = RegExp(r'^integrity_(-?[0-9]+)$').firstMatch(code);
    final number = match == null ? null : int.tryParse(match[1]!);
    if (number != null && number >= -100000 && number <= 100000) {
      return {
        'attestation_error_code': 'provider_sdk_error',
        'provider_error_code': number,
      };
    }
    return {
      'attestation_error_code': switch (phase) {
        'key' || 'sign' => 'key_unavailable',
        'token' => 'token_unavailable',
        'nonce' || 'session' => 'session_request_failed',
        'bootstrap' => 'background_session_unavailable',
        _ => 'unknown',
      },
    };
  }

  /// Store each ACK separately. A failed work_log never erases the health ACK.
  Future<void> sendDiagnostics(
    Map<String, dynamic> batch,
    Future<void> Function() persist,
  ) async {
    if (batch['owner_user_id'] != config['account_id']) {
      throw const SpikeHarnessFailure('owner_mismatch');
    }
    for (final kind in ['health', 'work_log']) {
      if (batch['${kind}_acked'] == true) continue;
      final request = (batch[kind] as Map).cast<String, Object?>();
      final ack = await post('diagnostics_url', request, diagnostics: true);
      final matches =
          ack['contract_version'] == 1 &&
          ack['kind'] == kind &&
          (kind == 'health'
              ? ack['report_id'] == request['report_id'] &&
                    ack['received_at'] is String
              : ack['batch_id'] == request['batch_id'] &&
                    ack['ack_seq'] == 1 &&
                    ack['received_count'] == 1 &&
                    ack['lost_count'] == 0);
      if (!matches) {
        throw const SpikeHarnessFailure('ack_conflict');
      }
      batch['${kind}_acked'] = true;
      await persist();
    }
  }
}
