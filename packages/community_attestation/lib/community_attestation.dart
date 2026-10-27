import 'package:flutter/services.dart';

/// Provider boundary: the caller supplies already canonical bytes / opaque hash.
/// No account IDs, report content, nonce format or v3 envelope are invented here.
abstract interface class AttestationProvider {
  Future<Map<String, Object?>> key();
  Future<Uint8List> sign(Uint8List bytes);
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  });
}

class AndroidAttestationProvider implements AttestationProvider {
  const AndroidAttestationProvider();
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );

  @override
  Future<Map<String, Object?>> key() async =>
      (await channel.invokeMapMethod<String, Object?>('key'))!;
  @override
  Future<Uint8List> sign(Uint8List bytes) async =>
      (await channel.invokeMethod<Uint8List>('sign', {'bytes': bytes}))!;
  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) async => (await channel.invokeMethod<String>('token', {
    'cloud_project_number': cloudProjectNumber,
    'request_hash': requestHash,
  }))!;

  Future<int> nextSequence(String scopeHash) async => (await channel
      .invokeMethod<int>('nextSequence', {'scope_hash': scopeHash}))!;
  Future<Map<String, Object?>> deviceInfo() async =>
      (await channel.invokeMapMethod<String, Object?>('deviceInfo'))!;

  /// Explicit diagnostic only; never scheduled automatically by app startup.
  /// Returns a WorkManager ID, not proof that the work has run.
  Future<String> scheduleSpike({int? cloudProjectNumber}) async =>
      (await channel.invokeMethod<String>('scheduleSpike', {
        'cloud_project_number': cloudProjectNumber,
      }))!;
}
