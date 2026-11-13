import 'package:flutter/foundation.dart';

/// App Store 주소는 발급 전이다. Android 배포 주소를 iOS에 대신 쓰지 않는다.
abstract final class AppStoreLinks {
  static const play =
      'https://play.google.com/store/apps/details?id=com.fentanest.mysafetyreport';
  static const String? appStore = null;

  /// Notices used to ignore invalid destinations on Android; keep that rule.
  static Uri? noticeTarget(String target, {TargetPlatform? platform}) {
    if ((platform ?? defaultTargetPlatform) == TargetPlatform.iOS) {
      return appStore == null ? null : Uri.parse(appStore!);
    }
    return Uri.tryParse(target);
  }

  static Uri? updateTarget(String? server, {TargetPlatform? platform}) {
    if ((platform ?? defaultTargetPlatform) == TargetPlatform.iOS) {
      return appStore == null ? null : Uri.parse(appStore!);
    }
    final parsed = server == null ? null : Uri.tryParse(server);
    return parsed != null && parsed.scheme == 'https'
        ? parsed
        : Uri.parse(play);
  }
}
