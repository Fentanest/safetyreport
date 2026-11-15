import 'app_storage_scope.dart';
import '../community/auth/auth_commit_fence.dart';
// v11 cannot migrate v9 ciphertext. Check the v10 marker before opening storage;
// never reinterpret a read failure as an empty account or erase it to proceed.
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_prefs_keys.dart';

enum SecureStorageReadiness {
  ready,
  reauthenticationRequired,

  /// D256: values this phone can never decrypt (plugin evidence only, see [SecureStorageMigration.checkReady]).
  /// Offered the user-confirmed minimum reset; never retried as if it were a transient fault.
  undecryptable,
  unavailable,
}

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
    @visibleForTesting Future<List<String>> Function()? keyNames,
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
      final secure = storage ?? _storage;
      final android =
          isAndroid ??
          (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
      // D256: the plugin's read-only pre-initialize inspection. Unreadable = the key that decrypts the store is
      // gone or its trial decryption failed; retrying can never fix it.
      if (android &&
          (await secure.checkUpgradeStatus()).state ==
              SecureStorageUpgradeState.legacyDataUnreadable) {
        return SecureStorageReadiness.undecryptable;
      }
      // Also check marked installs: a Keystore error is not a logged-out state.
      try {
        await secure.readAll();
      } on PlatformException {
        // readAll fails as a whole when ANY value cannot be decrypted. Per-key reads tell a value this phone can
        // never decrypt (others read with the same cipher) from a transient fault (nothing reads).
        if (android &&
            (await _undecryptableKeys(secure, keyNames ?? _keyNames)) != null) {
          return SecureStorageReadiness.undecryptable;
        }
        rethrow;
      }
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
                      {'namespace': appSecureStorageNamespace},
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
                        {'namespace': appSecureStorageNamespace},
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

  static Future<List<String>> _keyNames() async =>
      (await _channel.invokeListMethod<String>('secureStorageKeyNames', {
        'namespace': appSecureStorageNamespace,
      })) ??
      (throw StateError('secure_storage_key_names_missing'));

  static Future<bool> _clearNamespace() async =>
      await _channel.invokeMethod<bool>(
        'resetSecureStorageForReauthentication',
        {'namespace': appSecureStorageNamespace},
      ) ==
      true;

  /// Keys whose own value cannot be decrypted while other values of the same store can (same cached cipher), or
  /// null when that is not established (nothing reads → transient or key-level; nothing fails → no such value).
  static Future<List<String>?> _undecryptableKeys(
    FlutterSecureStorage secure,
    Future<List<String>> Function() keyNames,
  ) async {
    final read = await _readEach(secure, keyNames);
    return read.readable.isNotEmpty && read.failed.isNotEmpty
        ? read.failed
        : null;
  }

  static Future<({List<String> readable, List<String> failed})> _readEach(
    FlutterSecureStorage secure,
    Future<List<String>> Function() keyNames,
  ) async {
    final readable = <String>[];
    final failed = <String>[];
    for (final key in await keyNames()) {
      try {
        await secure.read(key: key);
        readable.add(key);
      } on PlatformException {
        failed.add(key);
      }
    }
    return (readable: readable, failed: failed);
  }

  /// D256: after the user's explicit confirmation, delete exactly what this phone can never decrypt. The evidence
  /// is re-established here (never taken from the screen's earlier state):
  /// - some values read and others do not → only those keys, by name (`delete` never decrypts);
  /// - the plugin inspection says the store is unreadable and no value reads:
  ///   - the plugin still initializes (`containsKey` answers) → every stored key by name, so the wrapped key the
  ///     plugin has cached stays consistent with its files;
  ///   - it cannot initialize (no cipher is cached) → the plugin's own files of this build's namespace.
  /// Anything else deletes nothing (a transient fault waits). The report DB and app settings are never touched.
  /// An undecryptable community session can be neither used nor logged out: deleting it is not a logout.
  static Future<void> resetUndecryptable({
    @visibleForTesting FlutterSecureStorage? storage,
    @visibleForTesting Future<List<String>> Function()? keyNames,
    @visibleForTesting Future<bool> Function()? clearAndroidStorage,
  }) async {
    final secure = storage ?? _storage;
    final names = keyNames ?? _keyNames;
    final storeUnreadable =
        (await secure.checkUpgradeStatus()).state ==
        SecureStorageUpgradeState.legacyDataUnreadable;
    final read = await _readEach(secure, names);
    if (read.failed.isEmpty) {
      // Nothing undecryptable (any more): nothing to delete.
      if (!storeUnreadable) return;
      // Contradicting evidence (values read, the inspection says unreadable): delete nothing.
      if (read.readable.isNotEmpty) throw const AuthStorageWait();
      // An unreadable store with no plugin-named value (e.g. a removed backend's entries) lives only in the
      // plugin's own files; nothing was read, so the plugin holds no cipher.
      if (!await (clearAndroidStorage ?? _clearNamespace)()) {
        throw StateError('secure_storage_reset_failed');
      }
    } else if (read.readable.isNotEmpty) {
      for (final key in read.failed) {
        await secure.delete(key: key);
      }
    } else if (!storeUnreadable) {
      throw const AuthStorageWait(); // Nothing reads but the key is fine: transient.
    } else if (await _pluginInitializes(secure, read.failed.first)) {
      for (final key in read.failed) {
        await secure.delete(key: key);
      }
    } else if (!await (clearAndroidStorage ?? _clearNamespace)()) {
      throw StateError('secure_storage_reset_failed');
    }
    // What remains must read as a whole now.
    await secure.readAll();
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true)) {
      throw StateError('secure_storage_marker_failed');
    }
  }

  static Future<bool> _pluginInitializes(
    FlutterSecureStorage secure,
    String key,
  ) async {
    try {
      await secure.containsKey(key: key);
      return true;
    } on PlatformException {
      return false;
    }
  }
}
