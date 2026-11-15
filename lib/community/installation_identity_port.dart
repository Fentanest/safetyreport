import 'package:flutter/services.dart';

/// 네이티브 strict read-existing 설치 ID에 대한 OWNER private adapter
/// (계약 CREATION-SCOPE §2, Kotlin Muse `b358ea25`가 네이티브 쪽 구현).
///
/// caller 문자열·verified bool이 없다: 결과는 typed이며, "없음"은 성공이
/// 아니다. reader/creator는 unavailable을 승인 근거로 쓰지 않고, 불일치만
/// Fresh0으로 거절한다(F1). 네이티브 배선이 없을 때(현재 브랜치) 채널 호출이
/// 실패하면 unavailable이 된다 — INCOMPLETE이지 PASS가 아니다.
sealed class InstallationIdentityRead {
  const InstallationIdentityRead();

  const factory InstallationIdentityRead.present(String installId) =
      InstallationIdentityPresent;
  const factory InstallationIdentityRead.absent() =
      InstallationIdentityAbsent;
  const factory InstallationIdentityRead.unreadable() =
      InstallationIdentityUnreadable;
  const factory InstallationIdentityRead.unavailable() =
      InstallationIdentityUnavailable;
}

final class InstallationIdentityPresent extends InstallationIdentityRead {
  const InstallationIdentityPresent(this.installId);
  final String installId;
}

final class InstallationIdentityAbsent extends InstallationIdentityRead {
  const InstallationIdentityAbsent();
}

final class InstallationIdentityUnreadable extends InstallationIdentityRead {
  const InstallationIdentityUnreadable();
}

final class InstallationIdentityUnavailable extends InstallationIdentityRead {
  const InstallationIdentityUnavailable();
}

abstract final class InstallationIdentityPort {
  /// 네이티브 `inspectExisting`에 대응하는 private 채널 호출.
  /// Muse 배선 전까지 존재하지 않는 메서드라 실패 → unavailable.
  /// (기존 attestation 플러그인 채널을 쓰며, allowlist·핸들러 추가는 네이티브 몫.)
  static const _channel =
      MethodChannel('com.fentanest.mysafetyreport/attestation');
  static const _method = 'inspectExistingInstallation';

  /// 현재 설치 ID를 strict read-existing으로 읽는다. [channel]은 시험 주입용
  /// (기본은 위 private 채널). 어떤 실패도 unavailable로만 돌린다.
  static Future<InstallationIdentityRead> inspectExisting({
    Future<Map<Object?, Object?>?> Function()? channel,
  }) async {
    try {
      final raw = await (channel != null
          ? channel()
          : _channel.invokeMapMethod<Object?, Object?>(_method));
      if (raw == null) return const InstallationIdentityRead.unavailable();
      switch (raw['status']) {
        case 'present':
          final id = raw['installId'];
          if (id is String && id.isNotEmpty) {
            return InstallationIdentityRead.present(id);
          }
          return const InstallationIdentityRead.unavailable();
        case 'absent':
          return const InstallationIdentityRead.absent();
        case 'unreadable':
          return const InstallationIdentityRead.unreadable();
        default:
          // corrupt/lockUnavailable/unsupported/conflict 등: 종류를 불문하고
          // unavailable이다. 어느 것도 승인 근거가 되지 않는다.
          return const InstallationIdentityRead.unavailable();
      }
    } catch (_) {
      return const InstallationIdentityRead.unavailable();
    }
  }
}
