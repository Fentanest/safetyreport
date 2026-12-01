import 'dart:convert';

import 'package:community_attestation/community_attestation.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import '../../services/community_auth_config.dart';
import '../community_store.dart';
import '../gate/community_device_label.dart';
import '../lease_liveness.dart';
import '../ownership/upload_gate.dart';
import '../v3/app_runtime.dart' show v3CloudProject;
import '../v3/client.dart';
import '../v3/persistence.dart' show SecureAttestationPending;
import 'attestation_issue.dart';
import 'handshake.dart';
import 'session_contract.dart';

const _leaseName = 'v3-attestation';
const _leaseDuration = Duration(minutes: 5);
const takeoverAttestationPendingKey = 'attestation_takeover_pending_v1';
const takeoverSourceApp = 'safetyreport-mobile';

typedef TakeoverProofAcquirer =
    Future<IssuedTakeoverProof> Function({
      required CommunityStore store,
      required String owner,
      required String authGeneration,
      required String dataset,
      required Map<String, Object?> binding,
      required Future<bool> Function() current,
    });

String normalizeTakeoverDeviceLabel(String name) =>
    CommunityDeviceLabel.normalize(
      unorm.nfc(name.replaceAll(RegExp(r'[\s\uFEFF]+'), ' ').trim()),
    );

String hashTakeoverSecret(String secret) =>
    sha256.convert(utf8.encode(secret)).toString();

AttestationIssue takeoverAttestationIssue(Object error) {
  final code = switch (error) {
    AttestationExchangeFailure(rateLimited: true) => 'rate_limited',
    AttestationExchangeFailure(:final code) => code,
    PlatformException(:final code) when publicAttestationReason(code) != null =>
      code,
    // The Android plugin exposes StandardIntegrityErrorCode as integrity_<n>.
    PlatformException(
      code: 'integrity_-1' ||
          'integrity_-2' ||
          'integrity_-6' ||
          'integrity_-9' ||
          'integrity_-14' ||
          'integrity_-15',
    ) =>
      'play_services_unavailable',
    PlatformException(code: 'integrity_-5' || 'integrity_-7') =>
      'app_unrecognized',
    PlatformException(code: 'integrity_-8') => 'rate_limited',
    PlatformException(code: 'integrity_-16' || 'attestation_input_invalid') =>
      'attestation_configuration_error',
    MissingPluginException() => 'play_services_unavailable',
    _ => 'attestation_temporary',
  };
  final reason =
      (error is V3Failure ? error.reason : null) ??
      publicAttestationReason(code) ??
      switch (code) {
        'attestation_busy' ||
        'attestation_unavailable' => 'attestation_temporary',
        _ => null,
      };
  return AttestationIssue(
    code: code,
    reason: reason,
    retryable: error is AttestationExchangeFailure && error.retryable,
  );
}

String takeoverAttestationMessage(AttestationIssue issue) =>
    switch (issue.code) {
      'rate_limited' => '기기 확인 요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.',
      'attestation_busy' => '다른 기기 확인이 진행 중이에요. 잠시 뒤 다시 시도해 주세요.',
      _ => issue.message,
    };

Future<IssuedTakeoverProof> acquireTakeoverProof({
  required CommunityStore store,
  required CommunityAuthConfig config,
  required String accessToken,
  required String owner,
  required String authGeneration,
  required String dataset,
  required Map<String, Object?> binding,
  required Future<bool> Function() current,
  http.Client? client,
  AttestationProvider provider = const AndroidAttestationProvider(),
  int cloudProjectNumber = v3CloudProject,
}) async {
  final lease = LeaseLiveness.system.mint();
  var locked = false;
  http.Client? owned;
  try {
    if (cloudProjectNumber <= 0) {
      throw const V3Failure('attestation_configuration_error', retryable: true);
    }
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    locked = await store.acquireLease(_leaseName, lease, _leaseDuration);
    if (!locked) {
      throw const V3Failure('attestation_busy', retryable: true);
    }

    Future<bool> stillCurrent() async =>
        await current() &&
        await store.renewLease(_leaseName, lease, _leaseDuration);

    if (!await stillCurrent()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final api = V3Http(
      origin: config.supabaseUrl,
      publicKey: config.publishableKey,
      client: client ?? (owned = http.Client()),
      ownershipGate: await OwnershipUploadGate.forStore(store),
      token: ({String? rejected}) async =>
          rejected == null ? accessToken : null,
      current: stillCurrent,
    );
    final info = provider is AndroidAttestationProvider
        ? await provider.deviceInfo()
        : const <String, Object?>{};
    final response =
        await AttestationHandshake(
          provider: provider,
          transport: api,
          pending: const SecureAttestationPending(
            storageKey: takeoverAttestationPendingKey,
          ),
          current: stillCurrent,
        ).run(
          nonceScope: {
            'purpose': 'takeover',
            'account_id': owner,
            'dataset_key': dataset,
            'connection_id': null,
            'policy_version': null,
            'policy_sha256': null,
            'takeover_binding': Map<String, Object?>.unmodifiable(binding),
          },
          authGeneration: authGeneration,
          cloudProjectNumber: cloudProjectNumber,
          device: {
            for (final key in [
              'manufacturer',
              'model',
              'android_release',
              'sdk',
              'security_patch',
            ])
              key: info[key],
          },
          maxAttempts: 1,
        );
    await AttestationIssueStore.save(owner, null);
    return IssuedTakeoverProof.fromJson(response);
  } catch (error) {
    if (error is! AttestationExchangeFailure ||
        error.code != 'context_mismatch') {
      await AttestationIssueStore.save(owner, takeoverAttestationIssue(error));
    }
    rethrow;
  } finally {
    owned?.close();
    if (locked) await store.releaseLease(_leaseName, lease);
  }
}
