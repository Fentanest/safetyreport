import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const publicAttestationReasons = {
  'device_integrity_failed',
  'app_unrecognized',
  'play_services_unavailable',
  'attestation_temporary',
  'attestation_configuration_error',
};
String? publicAttestationReason(Object? value) =>
    value is String && publicAttestationReasons.contains(value) ? value : null;

class AttestationIssue {
  const AttestationIssue({
    required this.code,
    this.reason,
    this.retryable = false,
  });
  final String code;
  final String? reason;
  final bool retryable;
  String get displayCode => reason ?? code;
  String get message => switch (reason) {
    'device_integrity_failed' => '이 휴대폰은 기기 확인(Google Play 확인)을 통과하지 못했어요.',
    'app_unrecognized' => 'Google Play에서 이 앱을 확인하지 못했어요.',
    'play_services_unavailable' => 'Google Play 서비스를 쓸 수 없어요.',
    'attestation_temporary' => '기기 확인을 지금은 할 수 없어요. 나중에 다시 시도해요.',
    'attestation_configuration_error' => '기기 확인 서버 설정을 점검 중이에요.',
    _ => '이 휴대폰의 기기 확인을 마치지 못했어요.',
  };
}

class AttestationIssueStore {
  static final changed = ValueNotifier<int>(0);
  static Future<void> save(String owner, AttestationIssue? issue) async {
    final prefs = await SharedPreferences.getInstance();
    if (issue == null) {
      await prefs.remove('attestation_issue_v3:$owner');
    } else {
      await prefs.setString(
        'attestation_issue_v3:$owner',
        jsonEncode({
          'code': issue.code,
          'reason': publicAttestationReason(issue.reason),
          'retryable': issue.retryable,
          'at': DateTime.now().toUtc().toIso8601String(),
        }),
      );
    }
    changed.value++;
  }

  static Future<AttestationIssue?> load(String? owner) async {
    if (owner == null || owner.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final text = prefs.getString('attestation_issue_v3:$owner');
    if (text == null) return null;
    try {
      final value = jsonDecode(text) as Map;
      final code = value['code'];
      if (code is! String || !RegExp(r'^[a-z0-9_-]{1,80}$').hasMatch(code)) {
        return null;
      }
      return AttestationIssue(
        code: code,
        reason: publicAttestationReason(value['reason']),
        retryable: value['retryable'] == true,
      );
    } catch (_) {
      return null;
    }
  }
}
