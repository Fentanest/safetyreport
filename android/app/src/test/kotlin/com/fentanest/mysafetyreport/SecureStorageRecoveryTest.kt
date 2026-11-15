package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** D256: the plugin's own files per storage namespace; names without values; nothing else touched. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [29])
class SecureStorageRecoveryTest {
    private lateinit var context: Application
    private val prefix = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg"

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
    }

    private fun put(file: String, key: String, value: String) =
        context.getSharedPreferences(file, Context.MODE_PRIVATE).edit().putString(key, value).commit()

    private fun size(file: String) = context.getSharedPreferences(file, Context.MODE_PRIVATE).all.size

    @Test
    fun keyNamesAreThePluginNamesWithoutValues() {
        put("FlutterSecureStorage", "${prefix}_community_session_v1", "cipher-a")
        put("FlutterSecureStorage", "${prefix}_standalone_password", "cipher-b")
        put("FlutterSecureStorage", "FlutterSecureSAlgorithmKey", "marker")
        assertEquals(
            listOf("community_session_v1", "standalone_password"),
            SecureStorageRecovery.keyNames(context, null),
        )
        put("staging", "${prefix}_staging_only", "cipher-c")
        assertEquals(listOf("staging_only"), SecureStorageRecovery.keyNames(context, "staging"))
    }

    @Test
    fun resetClearsOnlyTheNamespaceFiles() {
        put("staging", "${prefix}_a", "x")
        put("FlutterSecureKeyStorage:staging", "wrapped", "k")
        put("FlutterSecureStorageConfiguration:staging", "marker", "m")
        put("FlutterSecureStorage", "${prefix}_production", "y")
        put("FlutterSharedPreferences", "flutter.setting", "kept")
        assertTrue(SecureStorageRecovery.reset(context, "staging"))
        assertEquals(0, size("staging"))
        assertEquals(0, size("FlutterSecureKeyStorage:staging"))
        assertEquals(0, size("FlutterSecureStorageConfiguration:staging"))
        assertEquals("another namespace is never touched", 1, size("FlutterSecureStorage"))
        assertEquals("app settings are never touched", 1, size("FlutterSharedPreferences"))
    }

    @Test
    fun defaultResetKeepsAppSettings() {
        put("FlutterSecureStorage", "${prefix}_a", "x")
        put("FlutterSecureKeyStorage", "wrapped", "k")
        put("FlutterSharedPreferences", "flutter.setting", "kept")
        assertTrue(SecureStorageRecovery.reset(context, null))
        assertEquals(0, size("FlutterSecureStorage"))
        assertEquals(0, size("FlutterSecureKeyStorage"))
        assertEquals(1, size("FlutterSharedPreferences"))
    }
}
