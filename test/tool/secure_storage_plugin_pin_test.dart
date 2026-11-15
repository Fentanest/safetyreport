// D256 review P3-3: the readiness check and the native recovery rely on flutter_secure_storage 11.2.0 internals —
// file names, the key prefix, the RSA alias, the wrapped-key name, the inspector's reasons and the in-memory value
// decryption. This test pins the version and compares each relied-on fact with the plugin source actually resolved
// for this build, so a plugin upgrade fails here instead of silently changing what counts as "never readable".
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

String _pluginRoot() {
  final config =
      jsonDecode(File('.dart_tool/package_config.json').readAsStringSync())
          as Map;
  final entry = (config['packages'] as List).cast<Map>().singleWhere(
    (p) => p['name'] == 'flutter_secure_storage',
  );
  return Uri.parse(entry['rootUri'] as String).toFilePath();
}

String _java(String name) => File(
  '${_pluginRoot()}/android/src/main/java/com/it_nomads/fluttersecurestorage/$name',
).readAsStringSync();

const _kotlin =
    'android/app/src/main/kotlin/com/fentanest/mysafetyreport/SecureStorageRecovery.kt';

void main() {
  test('the resolved plugin is exactly 11.2.0', () {
    final lock = File('pubspec.lock').readAsStringSync();
    final block = RegExp(
      r'\n  flutter_secure_storage:\n(?:    .*\n)+',
    ).firstMatch(lock)!.group(0)!;
    expect(block, contains('version: "11.2.0"'));
    expect(_pluginRoot(), endsWith('flutter_secure_storage-11.2.0'));
  });

  test('native names and prefix match the plugin source', () {
    final config = _java('FlutterSecureStorageConfig.java');
    final ours = File(_kotlin).readAsStringSync();
    const prefix = 'VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg';
    expect(config, contains('DEFAULT_KEY_PREFIX = "$prefix"'));
    expect(config, contains('DEFAULT_PREF_NAME = "FlutterSecureStorage"'));
    expect(config, contains('"FlutterSecureKeyStorage:" + storageNamespace'));
    expect(
      _java('NamespacedConfigSource.java'),
      contains('"FlutterSecureStorageConfiguration:" + sharedPreferencesName'),
    );
    expect(ours, contains('KEY_PREFIX = "$prefix"'));
    // keyNames mirrors readAllUnsafe: contains(prefix) then replaceFirst(prefix + '_', "").
    expect(
      _java('FlutterSecureStorage.java'),
      contains(
        "replaceFirst(config.getSharedPreferencesKeyPrefix() + '_', \"\")",
      ),
    );
    expect(ours, contains(r'.replaceFirst("${KEY_PREFIX}_", "")'));
  });

  test(
    'the key-material evidence uses the plugin alias and wrapped-key name',
    () {
      final ours = File(_kotlin).readAsStringSync();
      expect(
        _java('ciphers/KeyCipherImplementationRSAOAEP.java'),
        contains(
          'context.getPackageName() + ".FlutterSecureStoragePluginKeyOAEP" + config.getKeyAliasSuffix()',
        ),
      );
      expect(ours, contains('.FlutterSecureStoragePluginKeyOAEP'));
      const wrapped =
          'AESVGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK';
      expect(
        _java('ciphers/StorageCipherImplementationGCM.java'),
        contains('SHARED_PREFERENCES_KEY = "$wrapped"'),
      );
      expect(ours, contains('WRAPPED_KEY = "$wrapped"'));
    },
  );

  test('the inspector reasons behave as the readiness check assumes', () {
    final inspector = _java('UpgradeInspector.java');
    // Ambiguous: any KeyStore exception becomes "missing key material"; any Throwable in the trial is "decrypt failed".
    expect(
      inspector,
      matches(
        RegExp(
          r'ks\.containsAlias\(alias\);\s*\} catch \(Exception e\) \{\s*return false;',
        ),
      ),
    );
    expect(inspector, contains('REASON_DECRYPT_FAILED, entryCount'));
    expect(inspector, contains('} catch (Throwable e) {'));
    // Permanent: decided from the plugin files before any KeyStore call.
    final keyCheck = inspector.indexOf('hasRsaKeyStoreEntry(context, config)');
    for (final reason in [
      'REASON_LEGACY_BACKEND_PRESENT',
      'REASON_MISSING_ALGORITHM_MARKERS',
      'REASON_REMOVED_CIPHER',
    ]) {
      final at = inspector.indexOf('$reason,');
      expect(at, greaterThan(0), reason: reason);
      expect(
        at,
        lessThan(keyCheck),
        reason: '$reason is decided before the KeyStore is touched',
      );
    }
    // After initialize every value is decrypted in memory with the unwrapped software AES-GCM key.
    final gcm = _java('ciphers/StorageCipherImplementationGCM.java');
    expect(gcm, contains('return Cipher.getInstance("AES/GCM/NoPadding");'));
    expect(
      gcm,
      contains('secretKey = rsaCipher.unwrap(encrypted, KEY_ALGORITHM);'),
    );
  });
}
