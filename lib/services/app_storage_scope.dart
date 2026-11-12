import 'package:flutter/services.dart' show appFlavor;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Compile-time flavor, never a user/server-controlled runtime setting.
const bool isStagingBuild = appFlavor == 'staging';
const AndroidOptions appSecureStorageOptions = AndroidOptions(
  resetOnError: false,
  storageNamespace: isStagingBuild ? 'staging' : null,
);

// Match the private DB policy: defer work until the first device unlock.
// Keep credentials on this device and out of iCloud Keychain.
const IOSOptions appIosSecureStorageOptions = IOSOptions(
  accessibility: KeychainAccessibility.first_unlock_this_device,
  synchronizable: false,
);

class StagingSourceUnavailable implements Exception {
  const StagingSourceUnavailable();
  @override
  String toString() => '시험 환경에서는 합성 자료만 사용합니다.';
}

void requireProductionSource() {
  if (isStagingBuild) throw const StagingSourceUnavailable();
}
