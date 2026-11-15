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

    /** The key names the plugin's readAll would decrypt (same prefix rule as readAllUnsafe); values untouched. */
    fun keyNames(context: Context, namespace: String?): List<String> =
        context.getSharedPreferences(namespace ?: DEFAULT_DATA, Context.MODE_PRIVATE).all.keys
            .filter { it.contains(KEY_PREFIX) }
            .map { it.replaceFirst("${KEY_PREFIX}_", "") }
            .sorted()
}
