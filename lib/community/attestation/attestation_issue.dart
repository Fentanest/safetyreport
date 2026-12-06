import 'dart:convert';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../community_store.dart' show contextFields, projectNamespace;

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

  /// What the user can do next. null when [message] already says it or no
  /// action is required.
  String? get nextStep => switch (reason) {
    'device_integrity_failed' =>
      '이 휴대폰에서는 지도에 신고를 보낼 수 없어요. 휴대폰 소프트웨어를 바꿨다면(루팅 등) 이 확인을 통과하지 못해요. 다른 휴대폰에서 공유해 주세요.',
    'app_unrecognized' =>
      'Play 스토어에서 설치한 앱에서만 보낼 수 있어요. Play 스토어에서 앱을 설치해 주세요.',
    'play_services_unavailable' => 'Google Play 서비스를 켜거나 업데이트한 뒤 다시 확인해 주세요.',
    'attestation_temporary' => null,
    'attestation_configuration_error' => '서버를 고치면 자동으로 이어서 보내요. 따로 할 일은 없어요.',
    _ => switch (code) {
      // These codes come from the transfer (takeover) wait, which the user
      // starts again; no upload wake is armed for them.
      'rate_limited' || 'attestation_busy' => '잠시 뒤 다시 시도해 주세요.',
      _ when retryable =>
        '잠시 뒤 자동으로 다시 시도해요. 계속되면 설정의 도움·문의로 알려 주세요.',
      _ => '설정의 도움·문의로 알려 주세요.',
    },
  };
}

/// Scope of the upload that requested device verification. Only the digest
/// is saved with the issue. The map computes its comparison locally.
String? uploadAttestationIssueScope({
  required String origin,
  required String? authSession,
  required Map<String, Object?> context,
  required String localDataset,
  required String? dbIncarnation,
}) {
  if (authSession == null ||
      authSession.isEmpty ||
      localDataset.isEmpty ||
      dbIncarnation == null ||
      dbIncarnation.isEmpty) {
    return null;
  }
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            projectNamespace(origin),
            authSession,
            localDataset,
            dbIncarnation,
            for (final key in contextFields) context[key],
          ]),
        ),
      )
      .toString();
}

class AttestationIssueStore {
  static final changed = ValueNotifier<int>(0);
  static const _uploadViewSignal =
      'safetyreport.uploadAttestationIssue.changed';
  static RawReceivePort? _uploadViewPort;
  static int _uploadViewCount = 0;

  /// Share the invalidation across the foreground and background engines.
  /// The signal carries no issue data. Each reader reloads its own scope.
  static void addUploadViewListener(VoidCallback listener) {
    changed.addListener(listener);
    if (++_uploadViewCount != 1) return;
    final port = RawReceivePort((_) => changed.value++);
    if (IsolateNameServer.registerPortWithName(
      port.sendPort,
      _uploadViewSignal,
    )) {
      _uploadViewPort = port;
    } else {
      port.close();
    }
  }

  static void removeUploadViewListener(VoidCallback listener) {
    changed.removeListener(listener);
    if (--_uploadViewCount != 0) return;
    final port = _uploadViewPort;
    if (port == null) return;
    IsolateNameServer.removePortNameMapping(_uploadViewSignal);
    port.close();
    _uploadViewPort = null;
  }

  static Future<void> save(
    String owner,
    AttestationIssue? issue, {
    String? uploadScope,
  }) async {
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
          'upload_scope': ?uploadScope,
        }),
      );
    }
    changed.value++;
    final view = IsolateNameServer.lookupPortByName(_uploadViewSignal);
    if (view != _uploadViewPort?.sendPort) view?.send(null);
  }

  static Future<AttestationIssue?> loadForUpload(
    String owner,
    String scope,
  ) async {
    final issue = await load(owner, uploadScope: scope);
    if (issue == null || issue.reason == null) return null;
    if (issue.retryable ||
        (issue.code == 'attestation_failed' &&
            const {
              'device_integrity_failed',
              'app_unrecognized',
            }.contains(issue.reason))) {
      return issue;
    }
    return null;
  }

  static Future<AttestationIssue?> load(
    String? owner, {
    String? uploadScope,
  }) async {
    if (owner == null || owner.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final text = prefs.getString('attestation_issue_v3:$owner');
    if (text == null) return null;
    try {
      final value = jsonDecode(text) as Map;
      if (uploadScope != null && value['upload_scope'] != uploadScope) {
        return null;
      }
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
