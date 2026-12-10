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
    @visibleForTesting Future<String> Function()? keyMaterial,
    @visibleForTesting Future<bool> Function()? clearUnreadableStarts,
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
      final names = keyNames ?? _keyNames;
      // D256: the plugin's read-only pre-initialize inspection. Its "unreadable" mixes permanent states with
      // transient KeyStore faults (review P1), so it counts only with deterministic evidence (_fromInspection);
      // anything not established is retry-only.
      if (android) {
        final status = await secure.checkUpgradeStatus();
        if (status.state == SecureStorageUpgradeState.legacyDataUnreadable) {
          return await _fromInspection(
                    status,
                    secure,
                    names,
                    keyMaterial ?? _keyMaterial,
                  ) !=
                  null
              ? SecureStorageReadiness.undecryptable
              : SecureStorageReadiness.unavailable;
        }
      }
      // Also check marked installs: a Keystore error is not a logged-out state.
      try {
        await secure.readAll();
      } on PlatformException {
        // readAll fails as a whole when ANY value cannot be decrypted; only values that fail after the plugin
        // initialized are established as undecryptable (_valueEvidence).
        if (android && await _valueEvidence(secure, names) != null) {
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
      // D256 escape: a ready read ends the run of unavailable starts (noBackup counter, Android).
      if (android &&
          !await (clearUnreadableStarts ?? _clearUnreadableStarts)()) {
        return SecureStorageReadiness.unavailable;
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
    @visibleForTesting Future<List<String>> Function()? keyNames,
    @visibleForTesting Future<String> Function()? keyMaterial,
  }) async {
    final secure = storage ?? _storage;
    final android =
        isAndroid ??
        (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
    if (AuthCommitFenceBindings.sessionTransitions == null) {
      // 공유 의무가 없는 폰의 로컬 복구. ensureInstalled에 묶지 않는다.
      Map<String, String> kept;
      try {
        kept = await secure.readAll();
      } on PlatformException {
        if (!android) {
          throw const AuthStorageWait();
        }
        final names = keyNames ?? _keyNames;
        final _Undecryptable? evidence;
        try {
          final status = await secure.checkUpgradeStatus();
          evidence =
              status.state == SecureStorageUpgradeState.legacyDataUnreadable
              ? await _fromInspection(
                  status,
                  secure,
                  names,
                  keyMaterial ?? _keyMaterial,
                )
              : await _valueEvidence(secure, names);
        } catch (_) {
          throw const AuthStorageWait();
        }
        if (evidence == null) {
          // 결정적 영구 복호화 불가 증거가 없으면 일시 장애로 보고 지우지 않는다.
          throw const AuthStorageWait();
        }
        await _deleteEstablishedUndecryptable(
          evidence: evidence,
          secure: secure,
          names: names,
          clearAndroidStorage: clearAndroidStorage,
        );
        try {
          kept = await secure.readAll();
        } catch (_) {
          throw const AuthStorageWait();
        }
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
      if (android) {
        final cleared = await (clearAndroidStorage ?? _clearNamespace)();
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
        if (android) {
          final cleared = await (clearAndroidStorage ?? _clearNamespace)();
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

  /// D256 escape (orchestrator decision): a store that keeps failing with nothing established offers, as a user
  /// choice only, to delete the login data and start again. Criterion: the "unavailable" state survived at least
  /// [userResetStarts] app starts in a row AND at least one recheck in this run — a transient KeyStore fault
  /// (not ready right after unlock, a failed side process) rarely survives a new process plus a manual recheck.
  static const userResetStarts = 2;

  /// Counts an app start that ended "unavailable" and returns the consecutive count. The count lives in a noBackup
  /// file (native `noteSecureStorageUnreadableStart`), so a device transfer never carries it to a new phone (review 3
  /// P3-3); a ready read clears it. Errors propagate (the recovery screen shows them).
  static Future<int> noteUnavailableStart() async =>
      await _channel.invokeMethod<int>('noteSecureStorageUnreadableStart') ??
      (throw StateError('secure_storage_unreadable_starts_missing'));

  /// false = the noBackup counter could not be removed. Review 4 P3-2: checkReady runs only in the UI engines
  /// (main.dart, staging_main.dart and the recovery screen), all on MainActivity, which registers this channel —
  /// so a missing channel is a wiring defect, never "nothing to clear": it propagates (checkReady → unavailable).
  static Future<bool> _clearUnreadableStarts() async =>
      await _channel.invokeMethod<bool>('clearSecureStorageUnreadableStarts') ==
      true;

  static bool offersUserReset({
    required int unavailableStarts,
    required int failedRechecks,
  }) => unavailableStarts >= userResetStarts && failedRechecks >= 1;

  /// D256 escape, ONLY after the user explicitly chose it on the recovery screen. Nothing is deleted when the store
  /// reads now. When evidence is established now, the D256 minimum applies ([resetUndecryptable]). Otherwise nothing
  /// decrypts because the plugin cannot initialize, so the only scope that holds the login data is the plugin's own
  /// files of this build's namespace — cleared while no cipher is cached (an initialized plugin here means the state
  /// changed: delete nothing). The report DB and app settings are never touched.
  static Future<void> resetUnreadableByUserChoice({
    @visibleForTesting FlutterSecureStorage? storage,
    @visibleForTesting Future<List<String>> Function()? keyNames,
    @visibleForTesting Future<String> Function()? keyMaterial,
    @visibleForTesting Future<bool> Function()? clearAndroidStorage,
    @visibleForTesting Future<bool> Function()? clearUnreadableStarts,
    @visibleForTesting bool? isAndroid,
  }) async {
    // Review 3 P3-4: the minimum scope is the plugin's own Android files; never rely on the screen alone.
    if (!(isAndroid ??
        (!kIsWeb && defaultTargetPlatform == TargetPlatform.android))) {
      throw StateError('secure_storage_user_reset_android_only');
    }
    final secure = storage ?? _storage;
    final prefs = await SharedPreferences.getInstance();
    Future<void> done() async {
      if (!await prefs.setBool(
            AppPrefsKeys.secureStorageV11Initialized,
            true,
          ) ||
          !await (clearUnreadableStarts ?? _clearUnreadableStarts)()) {
        throw StateError('secure_storage_marker_failed');
      }
    }

    try {
      await secure.readAll();
      await done(); // Reads now: nothing to delete.
      return;
    } on PlatformException {
      // Still unreadable: continue.
    }
    try {
      await resetUndecryptable(
        storage: secure,
        keyNames: keyNames,
        keyMaterial: keyMaterial,
        clearAndroidStorage: clearAndroidStorage,
      );
      await done();
      return;
    } on AuthStorageWait {
      // Nothing established: the user's choice decides.
    }
    final names = await (keyNames ?? _keyNames)();
    if (names.isNotEmpty && await _pluginInitializes(secure, names.first)) {
      throw StateError('secure_storage_state_changed');
    }
    if (!await (clearAndroidStorage ?? _clearNamespace)()) {
      throw StateError('secure_storage_reset_failed');
    }
    if ((await secure.readAll()).isNotEmpty) {
      throw StateError('secure_storage_reset_incomplete');
    }
    await done();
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

  static Future<String> _keyMaterial() async =>
      (await _channel.invokeMethod<String>('secureStorageKeyMaterial', {
        'namespace': appSecureStorageNamespace,
      })) ??
      'unknown';

  /// Inspection reasons decided from the plugin's own files alone (UpgradeInspector.java: algorithm markers absent,
  /// a removed/unrecognised cipher marker, entries of the removed Tink backend) — no KeyStore call, so no transient
  /// fault can produce them.
  static const _permanentReasons = {
    SecureStorageUpgradeReason.removedCipher,
    SecureStorageUpgradeReason.missingAlgorithmMarkers,
    SecureStorageUpgradeReason.legacyBackendPresent,
  };

  /// D256 review P1: what an "unreadable" inspection establishes.
  /// - a permanent reason → the whole store;
  /// - `missingKeyMaterial` (the inspector maps ANY KeyStore exception to it) → the whole store only when native
  ///   read the KeyStore without an exception and found no key (`secureStorageKeyMaterial` = gone). The plugin is
  ///   NOT initialized here: its initialization would mint a new RSA key and erase this evidence;
  /// - `decryptFailed` (the inspector catches every Throwable) or anything else → only value evidence.
  /// null = not established (retry only, nothing deleted).
  static Future<_Undecryptable?> _fromInspection(
    SecureStorageUpgradeStatus status,
    FlutterSecureStorage secure,
    Future<List<String>> Function() keyNames,
    Future<String> Function() keyMaterial,
  ) async {
    if (_permanentReasons.contains(status.reason)) return const _WholeStore();
    if (status.reason == SecureStorageUpgradeReason.missingKeyMaterial) {
      return await keyMaterial() == 'gone' ? const _WholeStore() : null;
    }
    return _valueEvidence(secure, keyNames);
  }

  /// Values that fail to decrypt AFTER the plugin initialized. Initialization is the only KeyStore step (the RSA
  /// unwrap of the AES key); afterwards every value is decrypted in memory with that software AES-GCM key
  /// (StorageCipherImplementationGCM.java:86-100), so such a failure is the value's own, never a KeyStore fault.
  /// An initialization failure itself establishes nothing (it may be transient).
  static Future<_Keys?> _valueEvidence(
    FlutterSecureStorage secure,
    Future<List<String>> Function() keyNames,
  ) async {
    final names = await keyNames();
    if (names.isEmpty || !await _pluginInitializes(secure, names.first)) {
      return null;
    }
    final failed = <String>[];
    for (final key in names) {
      try {
        await secure.read(key: key);
      } on PlatformException {
        failed.add(key);
      }
    }
    return failed.isEmpty ? null : _Keys(failed);
  }

  /// D256: after the user's explicit confirmation, delete exactly what this phone can never decrypt. The evidence
  /// is re-established here by the same rules (never taken from the screen's earlier state):
  /// - values that fail after the plugin initialized → only those keys, by name (`delete` never decrypts; the
  ///   wrapped key file the plugin has cached stays);
  /// - the whole store (permanent reason, or key material proven gone): if the plugin still initializes, its
  ///   failing values by name; otherwise the plugin's own files of this build's namespace (no cipher is cached).
  /// Not established → nothing is deleted (AuthStorageWait). The report DB and app settings are never touched.
  /// An undecryptable community session can be neither used nor logged out: deleting it is not a logout.
  static Future<void> resetUndecryptable({
    @visibleForTesting FlutterSecureStorage? storage,
    @visibleForTesting Future<List<String>> Function()? keyNames,
    @visibleForTesting Future<String> Function()? keyMaterial,
    @visibleForTesting Future<bool> Function()? clearAndroidStorage,
  }) async {
    final secure = storage ?? _storage;
    final names = keyNames ?? _keyNames;
    final status = await secure.checkUpgradeStatus();
    final evidence =
        status.state == SecureStorageUpgradeState.legacyDataUnreadable
        ? await _fromInspection(
            status,
            secure,
            names,
            keyMaterial ?? _keyMaterial,
          )
        : await _valueEvidence(secure, names);
    if (evidence == null) {
      throw const AuthStorageWait(); // Not established: delete nothing.
    }
    await _deleteEstablishedUndecryptable(
      evidence: evidence,
      secure: secure,
      names: names,
      clearAndroidStorage: clearAndroidStorage,
    );
    // What remains must read as a whole now.
    await secure.readAll();
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setBool(AppPrefsKeys.secureStorageV11Initialized, true)) {
      throw StateError('secure_storage_marker_failed');
    }
  }

  static Future<void> _deleteEstablishedUndecryptable({
    required _Undecryptable evidence,
    required FlutterSecureStorage secure,
    required Future<List<String>> Function() names,
    Future<bool> Function()? clearAndroidStorage,
  }) async {
    switch (evidence) {
      case _Keys(:final keys):
        for (final key in keys) {
          await secure.delete(key: key);
        }
      case _WholeStore():
        final all = await names();
        final initialized =
            all.isNotEmpty && await _pluginInitializes(secure, all.first);
        if (initialized) {
          for (final key
              in (await _valueEvidence(secure, names))?.keys ??
                  const <String>[]) {
            await secure.delete(key: key);
          }
        } else if (!await (clearAndroidStorage ?? _clearNamespace)()) {
          throw StateError('secure_storage_reset_failed');
        }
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

/// D256: what this phone can never decrypt, established only by deterministic evidence.
sealed class _Undecryptable {
  const _Undecryptable();
}

final class _WholeStore extends _Undecryptable {
  const _WholeStore();
}

final class _Keys extends _Undecryptable {
  const _Keys(this.keys);
  final List<String> keys;
}
