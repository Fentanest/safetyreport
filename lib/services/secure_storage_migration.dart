import 'app_storage_scope.dart';
import '../community/auth/auth_commit_fence.dart';
// v11 cannot migrate v9 ciphertext. Check the v10 marker before opening storage;
// never reinterpret a read failure as an empty account or erase it to proceed.
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';

enum SecureStorageReadiness { ready, reauthenticationRequired, unavailable }

class SecureStorageMigration {
  SecureStorageMigration._();

  static const _storage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );
  static const _channel = MethodChannel(
    'com.fentanest.mysafetyreport/secure_storage',
  );

  static Future<bool> isDone([SharedPreferences? prefs]) async {
    try {
      final p = prefs ?? await SharedPreferences.getInstance();
      if (prefs == null) await p.reload();
      return p.getBool(AppPrefsKeys.secureStorageV10Migrated) == true ||
          p.getBool(AppPrefsKeys.secureStorageV11Initialized) == true;
    } catch (_) {
      return false;
    }
  }

  /// Fresh installs get a separate v11 marker, never a fabricated v10 migration.
  /// Android inspection reads only key names, before the plugin can touch v9 data.
  static Future<SecureStorageReadiness> checkReady({
    @visibleForTesting FlutterSecureStorage? storage,
    @visibleForTesting Future<int> Function()? storedEntries,
    @visibleForTesting bool? isAndroid,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ready = await isDone(prefs);
      if (!ready &&
          (isAndroid ??
              (!kIsWeb && defaultTargetPlatform == TargetPlatform.android))) {
        final count = await (storedEntries ?? _storedEntries)();
        if (count < 0) return SecureStorageReadiness.unavailable;
        if (count > 0 || prefs.getKeys().isNotEmpty) {
          return SecureStorageReadiness.reauthenticationRequired;
        }
      }
      // Also check marked installs: a Keystore error is not a logged-out state.
      await (storage ?? _storage).readAll();
      if (!ready) {
        if (!await prefs.setBool(
          AppPrefsKeys.secureStorageV11Initialized,
          true,
        )) {
          return SecureStorageReadiness.unavailable;
        }
      }
      return SecureStorageReadiness.ready;
    } catch (_) {
      return SecureStorageReadiness.unavailable;
    }
  }

  /// Called only after the recovery screen's explicit confirmation. v9 data
  /// cannot be decrypted by v11, so Android clears only the plugin's private
  /// preferences before its first initialization. App settings and DBs stay intact.
  ///
  /// Two paths, split by whether a sharing obligation exists:
  /// - No session transitions (unlinked phone): local-only reset. Native
  ///   install (`ensureInstalled`) is never started, and 206 is never touched.
  ///   A remaining community session refuses instead of being wiped —
  ///   that case needs CONTROL's protected reset.
  /// - Session transitions present: existing protected `apply` path (unchanged).
  static Future<void> resetForReauthentication({
    @visibleForTesting FlutterSecureStorage? storage,
    @visibleForTesting Future<bool> Function()? clearAndroidStorage,
    @visibleForTesting bool? isAndroid,
  }) async {
    final secure = storage ?? _storage;
    if (AuthCommitFenceBindings.sessionTransitions == null) {
      // 공유 의무가 없는 폰의 로컬 복구. ensureInstalled에 묶지 않는다.
      final Map<String, String> kept;
      try {
        kept = await secure.readAll();
      } catch (_) {
        // 읽기 실패는 빈 세션이 아니다. 지우지 않고 기다린다.
        throw const AuthStorageWait();
      }
      if (kept.containsKey(AppPrefsKeys.communitySession)) {
        // 공유 세션이 실제로 남아 있으면 무시하고 지우지 않는다.
        // 보호 reset은 CONTROL 갈래의 계약이 필요하다.
        throw const AuthFenceWait('secure_reset_session_remaining');
      }
      if (kept.isEmpty) {
        // 신규 빈 저장소: 표시만 남기고 끝낸다. 지울 것도 설치할 것도 없다.
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.setBool(
          AppPrefsKeys.secureStorageV11Initialized,
          true,
        )) {
          throw StateError('secure_storage_marker_failed');
        }
        return; // No credential reset, native clear, or authority grant.
      }
      if (isAndroid ??
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)) {
        final cleared =
            await (clearAndroidStorage ??
                () async =>
                    await _channel.invokeMethod<bool>(
                      'resetSecureStorageForReauthentication',
                    ) ==
                    true)();
        if (!cleared) throw StateError('secure_storage_reset_failed');
      } else {
        await secure.deleteAll();
      }
      if ((await secure.readAll()).isNotEmpty) {
        throw StateError('secure_storage_reset_incomplete');
      }
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setBool(
        AppPrefsKeys.secureStorageV11Initialized,
        true,
      )) {
        throw StateError('secure_storage_marker_failed');
      }
      return; // Phone DB owner/reports are never touched here.
    }
    await AuthProductLifecycle.ensureInstalled();
    final transitions = AuthCommitFenceBindings.sessionTransitions;
    if (transitions == null) {
      throw const AuthFenceWait('transition_provider_unavailable');
    }
    await transitions.apply(
      AuthSessionChange(AuthTransitionTarget.logout(), explicitRecovery: true),
      effect: () async {
        if (isAndroid ??
            (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)) {
          final cleared =
              await (clearAndroidStorage ??
                  () async =>
                      await _channel.invokeMethod<bool>(
                        'resetSecureStorageForReauthentication',
                      ) ==
                      true)();
          if (!cleared) throw StateError('secure_storage_reset_failed');
        } else {
          await secure.deleteAll();
        }
        if ((await secure.readAll()).isNotEmpty) {
          throw StateError('secure_storage_reset_incomplete');
        }
        final prefs = await SharedPreferences.getInstance();
        if (!await prefs.setBool(
          AppPrefsKeys.secureStorageV11Initialized,
          true,
        )) {
          throw StateError('secure_storage_marker_failed');
        }
      },
      readSession: () async {
        AuthCommitFence.requireOutsideSql();
        final raw = await secure.read(key: AppPrefsKeys.communitySession);
        if (raw != null) {
          throw const AuthFenceWait('secure_reset_session_remaining');
        }
        return null;
      },
    );
  }

  static Future<int> _storedEntries() async =>
      (await _channel.invokeMethod<int>('storedSecureEntries')) ?? -1;
}
