package com.fentanest.mysafetyreport

import android.content.Context

/**
 * The flutter_secure_storage 11.2.0 plugin's own files (FlutterSecureStorageConfig.getEffectiveDataPrefsName /
 * getEffectiveKeyStoragePrefsName, NamespacedConfigSource) for ONE storage namespace (null = the plugin default).
 * No app settings, other namespaces or DBs. Values are never read here.
 */
internal object SecureStorageRecovery {
    private const val DEFAULT_DATA = "FlutterSecureStorage"
    private const val KEY_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg"

    fun preferenceFiles(namespace: String?): List<String> = if (namespace == null) {
        listOf(
            DEFAULT_DATA,
            "FlutterSecureKeyStorage",
            // Old algorithm markers or wrapped AES keys can otherwise prevent a fresh v11 open.
            "FlutterSecureStorageConfiguration",
            "FlutterSecureStorageConfiguration:$DEFAULT_DATA",
        )
    } else {
        listOf(namespace, "FlutterSecureKeyStorage:$namespace", "FlutterSecureStorageConfiguration:$namespace")
    }

    /** Only invoked after explicit confirmation, while the plugin holds no cipher for this namespace. */
    fun reset(context: Context, namespace: String?): Boolean {
        for (name in preferenceFiles(namespace)) {
            if (!context.getSharedPreferences(name, Context.MODE_PRIVATE).edit().clear().commit()) {
                return false
            }
        }
        return true
    }

    private const val WRAPPED_KEY = "AESVGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK"

    /** Test seam: answers "does AndroidKeyStore hold this alias"; throwing = the KeyStore could not be read. */
    @Volatile internal var aliasProbeForTest: ((String) -> Boolean)? = null

    private fun hasAlias(alias: String): Boolean = aliasProbeForTest?.invoke(alias)
        ?: java.security.KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.containsAlias(alias)

    /**
     * D256 review P1: independent evidence for the plugin's ambiguous `missingKeyMaterial` (its inspector turns ANY
     * KeyStore exception into "missing", UpgradeInspector.java hasRsaKeyStoreEntry). The key that decrypts the store
     * is "gone" ONLY when the KeyStore was read without an exception and neither this namespace nor the plugin's
     * alternate (pre-switch) location holds BOTH its RSA alias and its wrapped AES key (the inspector's own rule).
     * "unknown" when the KeyStore could not be read. Never initializes the plugin, never reads a value.
     */
    fun keyMaterial(context: Context, namespace: String?): String {
        val pkg = context.packageName
        // (alias suffix, wrapped-key prefs file) for this config and its alternate (FlutterSecureStorageConfig).
        val here = if (namespace == null) "" to "FlutterSecureKeyStorage" else ".$namespace" to "FlutterSecureKeyStorage:$namespace"
        val alternate = if (namespace == null) ".$DEFAULT_DATA" to "FlutterSecureKeyStorage:$DEFAULT_DATA" else "" to "FlutterSecureKeyStorage"
        return try {
            val present = listOf(here, alternate).any { (suffix, keyFile) ->
                hasAlias("$pkg.FlutterSecureStoragePluginKeyOAEP$suffix") &&
                    context.getSharedPreferences(keyFile, Context.MODE_PRIVATE).getString(WRAPPED_KEY, null) != null
            }
            if (present) "present" else "gone"
        } catch (_: Exception) {
            "unknown"
        }
    }

    private const val STARTS_FILE = "secure_storage_unreadable_starts"

    /**
     * D256 escape counter (review 3 P3-3): consecutive app starts whose readiness ended unavailable. It lives in
     * noBackupFilesDir so a device transfer never carries it to a new phone. Missing = 0; anything but a decimal
     * count is an error (never read as 0). Every write and delete goes through app_file_storage (file-write boundary):
     * `PrivateFiles.write` publishes it atomically (fsynced temporary + checked rename, temporary removed on failure)
     * under its process/OS lock; `PrivateFiles.remove` deletes it or fails.
     */
    fun noteUnreadableStart(context: Context): Int {
        val file = java.io.File(context.applicationContext.noBackupFilesDir, STARTS_FILE)
        val current = if (file.exists()) file.readText().trim().toIntOrNull()?.takeIf { it >= 0 }
            ?: throw IllegalStateException("secure_storage_unreadable_starts_malformed") else 0
        val next = current + 1
        com.fentanest.app_file_storage.PrivateFiles.write(context, file.path, next.toString().toByteArray(), false)
        return next
    }

    fun clearUnreadableStarts(context: Context): Boolean {
        com.fentanest.app_file_storage.PrivateFiles.remove(
            context,
            java.io.File(context.applicationContext.noBackupFilesDir, STARTS_FILE).path,
            false,
        )
        return true
    }

    /** The key names the plugin's readAll would decrypt (same prefix rule as readAllUnsafe); values untouched. */
    fun keyNames(context: Context, namespace: String?): List<String> =
        context.getSharedPreferences(namespace ?: DEFAULT_DATA, Context.MODE_PRIVATE).all.keys
            .filter { it.contains(KEY_PREFIX) }
            .map { it.replaceFirst("${KEY_PREFIX}_", "") }
            .sorted()
}
