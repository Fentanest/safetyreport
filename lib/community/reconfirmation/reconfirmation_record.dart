import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../campaign/control/control_v2_codec.dart';

const reconfirmationKey = 'official_account_change_reconfirmation_v1';
const reapprovalProgressKey = 'official_account_change_reapproval_progress_v1';
const reconfirmationFenceKey = 'official_account_change_shared_scope_v1';
const reconfirmationReceiptPrefix = 'official_account_change_receipt:';
const reconfirmationChannel = MethodChannel(
  'com.fentanest.mysafetyreport/attestation',
);

final reconfirmationHash = RegExp(r'^[a-f0-9]{64}$');
final reconfirmationUuid = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-[1-5][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);
final reconfirmationV4 = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);

String reconfirmationDigest(String domain, Object? value) => sha256
    .convert(
      utf8.encode(
        controlV2Canonical([
          'official_account_change_reconfirmation_v1',
          domain,
          value,
        ]),
      ),
    )
    .toString();

bool reconfirmationKeys(Object? raw, Set<String> keys) =>
    raw is Map && raw.length == keys.length && raw.keys.every(keys.contains);

bool reconfirmationMatch(RegExp pattern, Object? value) =>
    value is String && pattern.hasMatch(value);

bool reconfirmationGeneration(Object? value) =>
    value == null ||
    value is String &&
        RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(value) &&
        int.tryParse(value) != null;

bool reconfirmationUtc(Object? value) {
  if (value is! String ||
      !RegExp(
        r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
      ).hasMatch(value)) {
    return false;
  }
  final parsed = DateTime.tryParse(value);
  return parsed != null &&
      parsed.toIso8601String().substring(0, 19) == value.substring(0, 19);
}

/// A status refresh can restore the exact former binding with a new timestamp.
/// The receipt's inactive row remains the baseline for both representations.
bool matchesReconfirmationContext(
  Map<String, Object?>? context, {
  required Map before,
  required Map stored,
  required bool allowActive,
}) =>
    context != null &&
    (controlV2Canonical(context) == controlV2Canonical(stored) ||
        allowActive &&
            context['state'] == 'active' &&
            context['inactive_reason'] == null &&
            reconfirmationUtc(context['verified_at']) &&
            controlV2Canonical({
                  ...context,
                  'verified_at': before['verified_at'],
                }) ==
                controlV2Canonical(before));

/// Only the two inactive states written by the account-change guard or its
/// subsequent Kakao gate check can be used as a reconfirmation baseline.
String? reconfirmationInactiveReason(Object? denial) => switch (denial) {
  'kakao_required' => 'gate:kakao_required',
  'reauth_required' => 'official_account_change',
  _ => null,
};

final class ReconfirmationRecord {
  const ReconfirmationRecord._(this.fields);
  final Map<String, Object?> fields;

  String get encoded => controlV2Canonical(fields);
  String get confirmationId => fields['confirmation_id'] as String;
  Map get original => fields['original'] as Map;
  Map get subject => fields['subject'] as Map;
  Map get _seal => fields['seal'] as Map;

  static Future<ReconfirmationRecord> seal(Map<String, Object?> fields) async {
    final digest = reconfirmationDigest('seal', fields);
    final mac = await reconfirmationChannel.invokeMethod<String>(
      'sealOfficialAccountReconfirmation',
      {'digest': digest},
    );
    return parse(
      controlV2Canonical({
        ...fields,
        'seal': {'v': 1, 'digest': digest, 'mac': mac},
      }),
    );
  }

  Future<bool> verify() async =>
      await reconfirmationChannel.invokeMethod<bool>(
        'verifyOfficialAccountReconfirmation',
        {'digest': _seal['digest'], 'mac': _seal['mac']},
      ) ==
      true;

  static ReconfirmationRecord parse(Object? raw) {
    const invalid = FormatException('official_account_reconfirmation_invalid');
    if (raw is! String) throw invalid;
    final fields = jsonDecode(raw);
    bool hashes(Map row, Set<String> keys) =>
        keys.every((key) => reconfirmationMatch(reconfirmationHash, row[key]));
    bool version(Map row) => row['v'] is int && row['v'] == 1;
    if (fields is! Map ||
        !reconfirmationKeys(fields, {
          'v',
          'purpose',
          'confirmation_id',
          'action',
          'confirmed_at',
          'original',
          'subject',
          'baseline',
          'server',
          'seal',
        }) ||
        !version(fields) ||
        fields['purpose'] != reconfirmationKey ||
        fields['action'] != 'keep_current_connection' ||
        !reconfirmationMatch(reconfirmationV4, fields['confirmation_id']) ||
        !reconfirmationUtc(fields['confirmed_at'])) {
      throw invalid;
    }
    final original = fields['original'];
    final subject = fields['subject'];
    final baseline = fields['baseline'];
    final server = fields['server'];
    final seal = fields['seal'];
    if (original is! Map ||
        !reconfirmationKeys(original, {
          'change_id',
          'operation_id',
          'fence',
          'receipt_key',
          'receipt',
          'scope',
        }) ||
        !reconfirmationMatch(reconfirmationV4, original['change_id']) ||
        !reconfirmationMatch(reconfirmationV4, original['operation_id']) ||
        original['change_id'] == original['operation_id'] ||
        !hashes(original, {'fence', 'receipt_key', 'receipt', 'scope'}) ||
        subject is! Map ||
        !reconfirmationKeys(subject, {
          'installation',
          'native_pin',
          'files',
          'personal',
          'login',
          'target',
          'dataset',
          'local_dataset',
          'db_incarnation',
          'work_generation',
          'source_generation',
          'journal',
        }) ||
        !reconfirmationMatch(reconfirmationUuid, subject['installation']) ||
        !reconfirmationMatch(reconfirmationHash, subject['native_pin']) ||
        !reconfirmationMatch(reconfirmationUuid, subject['local_dataset']) ||
        (subject['db_incarnation'] != null &&
            !reconfirmationMatch(
              reconfirmationUuid,
              subject['db_incarnation'],
            )) ||
        !reconfirmationGeneration(subject['work_generation']) ||
        !reconfirmationGeneration(subject['source_generation']) ||
        !hashes(subject, {
          'files',
          'personal',
          'login',
          'target',
          'dataset',
          'journal',
        }) ||
        baseline is! Map ||
        !(reconfirmationKeys(baseline, {'external', 'sql'}) ||
            (reconfirmationKeys(baseline, {
                  'external',
                  'sql',
                  'denial_reason',
                }) &&
                reconfirmationInactiveReason(baseline['denial_reason']) !=
                    null)) ||
        !hashes(baseline, {'external', 'sql'}) ||
        server is! Map ||
        !reconfirmationKeys(server, {
          'origin',
          'connection',
          'permissions',
          'server_time',
          'received_at',
          'session',
        }) ||
        !hashes(server, {'origin', 'connection', 'permissions', 'session'}) ||
        server['session'] != subject['login'] ||
        !reconfirmationUtc(server['server_time']) ||
        !reconfirmationUtc(server['received_at']) ||
        seal is! Map ||
        !reconfirmationKeys(seal, {'v', 'digest', 'mac'}) ||
        !version(seal) ||
        !hashes(seal, {'digest', 'mac'})) {
      throw invalid;
    }
    final unsigned = Map<String, Object?>.from(fields)..remove('seal');
    if (seal['digest'] != reconfirmationDigest('seal', unsigned) ||
        DateTime.parse(
          server['received_at'] as String,
        ).isBefore(DateTime.parse(fields['confirmed_at'] as String))) {
      throw invalid;
    }
    return ReconfirmationRecord._(
      controlV2Freeze(fields) as Map<String, Object?>,
    );
  }

  /// Existing v1 records could only have been sealed for the Kakao denial.
  String get denialReason =>
      (fields['baseline'] as Map)['denial_reason'] as String? ??
      'kakao_required';

  String get ownerDigest => reconfirmationDigest('d370-owner', fields);

  bool matchesSnapshot({
    required String login,
    required String external,
    required String sql,
    String? legacySql,
    String? previousSql,
    String? previousNoticeSql,
    String? legacyExternal,
    String? previousExternal,
  }) =>
      subject['login'] == login &&
      ((fields['baseline'] as Map)['external'] == external ||
          (fields['baseline'] as Map)['external'] == previousExternal ||
          (fields['baseline'] as Map)['external'] == legacyExternal) &&
      ((fields['baseline'] as Map)['sql'] == sql ||
          (fields['baseline'] as Map)['sql'] == previousSql ||
          (fields['baseline'] as Map)['sql'] == previousNoticeSql ||
          (fields['baseline'] as Map)['sql'] == legacySql);

  bool matchesFiles({
    required String installation,
    required String filesDigest,
  }) =>
      subject['installation'] == installation &&
      subject['files'] == filesDigest;

  /// Verify exact retained writer bytes before considering the receipt.
  bool matchesOriginal(String fence, String key, String receipt) =>
      original['fence'] == sha256.convert(utf8.encode(fence)).toString() &&
      original['receipt_key'] == sha256.convert(utf8.encode(key)).toString() &&
      original['receipt'] == sha256.convert(utf8.encode(receipt)).toString() &&
      key == '$reconfirmationReceiptPrefix${original['operation_id']}';
}

String reconfirmationFilesDigest(
  String installation,
  String personalPath,
  String personalIdentity,
  String sharedPath,
  String sharedIdentity,
) => reconfirmationDigest('files', [
  installation,
  personalPath,
  personalIdentity,
  sharedPath,
  sharedIdentity,
]);
