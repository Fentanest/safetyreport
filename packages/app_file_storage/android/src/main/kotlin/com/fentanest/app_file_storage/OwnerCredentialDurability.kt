package com.fentanest.app_file_storage

import android.content.Context
import android.content.SharedPreferences
import java.util.UUID

/** Wait for the pinned secure-storage adapter's encrypted writes to reach disk. */
object OwnerCredentialDurability {
    // Keep the inventory's temporary-key classification in sync with this name.
    const val pendingKey = "safetyreport_owner_credential_commit_v1"

    internal fun commit(context: Context, namespace: String?, includeOwnerPreferences: Boolean = false) {
        require(namespace == null || namespace == "staging")
        // These are the three files used by flutter_secure_storage 11.2.0:
        // ciphertext, wrapped key, and cipher selection. Use the application's
        // same-process SharedPreferences instances. A real edit is required:
        // older Android can return success on an empty commit even after a
        // queued apply() failed to write its values to disk.
        val data = namespace ?: "FlutterSecureStorage"
        val wrappedKey = if (namespace == null) "FlutterSecureKeyStorage" else "FlutterSecureKeyStorage:$namespace"
        for (name in listOf(wrappedKey, "FlutterSecureStorageConfiguration:$data", data)) {
            commitPendingWrites(context.getSharedPreferences(name, Context.MODE_PRIVATE))
        }
        if (includeOwnerPreferences) {
            commitPendingWrites(context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE))
        }
    }

    private fun commitPendingWrites(preferences: SharedPreferences) {
        val commit = preferences.edit()
        commit.putString(pendingKey, UUID.randomUUID().toString())
        check(commit.commit()) { "owner_credential_commit_failed" }

        val cleanup = preferences.edit()
        cleanup.remove(pendingKey)
        check(cleanup.commit()) { "owner_credential_cleanup_failed" }
    }
}
