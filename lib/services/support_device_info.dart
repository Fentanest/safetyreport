import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'permission_service.dart';

/// Public inquiry metadata. Read only OS release and hardware model from the
/// platform bridge; never read a user-assigned device name or identifiers.
class SupportDeviceInfo {
  const SupportDeviceInfo({
    required this.platform,
    this.release = '',
    this.model = '',
  });

  final String platform;
  final String release;
  final String model;
  String get osLabel => release.isEmpty ? '' : '$platform $release';

  static String platformLabel([TargetPlatform? platform]) =>
      switch (platform ?? PermissionService.platform) {
        TargetPlatform.android => 'Android',
        TargetPlatform.iOS => 'iOS',
        TargetPlatform.linux => 'Linux',
        TargetPlatform.macOS => 'macOS',
        TargetPlatform.windows => 'Windows',
        TargetPlatform.fuchsia => 'Fuchsia',
      };

  /// Android implements this contract today. iOS may omit the method until its
  /// native implementation is verified on macOS; unavailable fields stay blank.
  static Future<SupportDeviceInfo> read({TargetPlatform? platform}) async {
    final target = platform ?? PermissionService.platform;
    final label = platformLabel(target);
    if (target != TargetPlatform.android && target != TargetPlatform.iOS) {
      return SupportDeviceInfo(platform: label);
    }
    Object? result;
    try {
      result = await const MethodChannel(
        'com.fentanest.mysafetyreport/permissions',
      ).invokeMethod<Object?>('getDeviceModel');
    } on MissingPluginException {
      return SupportDeviceInfo(platform: label);
    } on PlatformException catch (error) {
      debugPrint('Support device information unavailable (${error.code}).');
      return SupportDeviceInfo(platform: label);
    }
    if (result == null) return SupportDeviceInfo(platform: label);
    if (result is! Map) {
      debugPrint('Support device information unavailable (invalid response).');
      return SupportDeviceInfo(platform: label);
    }
    String field(String key) => result is Map && result[key] is String
        ? (result[key] as String).trim()
        : '';
    return SupportDeviceInfo(
      platform: label,
      release: field('release'),
      model: field('model'),
    );
  }
}
