import 'package:flutter/foundation.dart' show visibleForTesting;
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
  /// 네이티브 `NativeInstallation.inspectExisting`에 대응하는 private 채널 호출(attestation 플러그인
  /// `inspectExistingInstallation`, D270에서 핸들러를 달았다).
  static const _channel =
      MethodChannel('com.fentanest.mysafetyreport/attestation');
  static const _method = 'inspectExistingInstallation';

  /// CREATION-SCOPE §2 (F2) D228 입양 경계: native가 strict 판독이 Absent일 때만 설치 ID를 할당하고
  /// (community_install.lock 아래, NativeInstallation.id) 다시 strict 판독한 값을 돌려준다. Present는
  /// 재사용하고, 그 밖 판독 결과는 그대로 돌려준다(고치지 않음).
  static const _ensureMethod = 'ensureInstallationForAdoption';

  /// 현재 설치 ID를 strict read-existing으로 읽는다. [channel]은 시험 주입용
  /// (기본은 위 private 채널). 어떤 실패도 unavailable로만 돌린다.
  static Future<InstallationIdentityRead> inspectExisting({
    Future<Map<Object?, Object?>?> Function()? channel,
  }) => _call(channel, _method);

  /// 입양 경계의 설치 ID(없으면 native가 할당). Present가 아니면 호출자가 typed 거절한다.
  static Future<InstallationIdentityRead> ensureForAdoption({
    Future<Map<Object?, Object?>?> Function()? channel,
  }) => _call(channel, _ensureMethod);

  /// CREATION-SCOPE B행·F1: 원 생성(genesis)도 설치 ID를 할당하거나 재사용하고, 그 ID가 Present인 상태로
  /// OWNER 기록·SQL v2 receipt를 쓴다. 입양 경계와 **같은 native 동작**(`ensureInstallationForAdoption`:
  /// strict 판독이 Absent일 때만 community_install.lock 아래 할당, Present는 재사용, 그 밖 판독 결과는 그대로)을
  /// 부른다 — native를 새로 만들지 않고 genesis 쪽 이름만 더한다. Present가 아니면 호출자가 typed 거절한다.
  static Future<InstallationIdentityRead> ensureForGenesis({
    Future<Map<Object?, Object?>?> Function()? channel,
  }) {
    final hostRead = genesisReadForTest;
    if (channel == null && hostRead != null) return hostRead();
    return _call(channel, _ensureMethod);
  }

  /// 호스트 시험 전용: native 플러그인이 없는 시험 프로세스에서 genesis의 설치 ID 판독을 대신한다
  /// (`test/flutter_test_config.dart`가 시험마다 합성 Present 값으로 둔다). 제품 코드는 설정하지 않는다.
  /// genesis 자체를 시험하는 곳은 null로 두고 채널을 직접 흉내 내거나 실패 값을 넣는다.
  @visibleForTesting
  static Future<InstallationIdentityRead> Function()? genesisReadForTest;

  static Future<InstallationIdentityRead> _call(
    Future<Map<Object?, Object?>?> Function()? channel,
    String method,
  ) async {
    try {
      final raw = await (channel != null
          ? channel()
          : _channel.invokeMapMethod<Object?, Object?>(method));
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
