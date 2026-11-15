package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.After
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

    @After
    fun tearDown() {
        SecureStorageRecovery.aliasProbeForTest = null
    }

    private val wrapped = "AESVGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK"
    private fun alias(suffix: String) = "${context.packageName}.FlutterSecureStoragePluginKeyOAEP$suffix"

    /** D256 review P1: "gone" only from a KeyStore read without an exception (the plugin inspector maps any
     * KeyStore exception to missingKeyMaterial, so that alone proves nothing). */
    @Test
    fun keyMaterialIsGoneOnlyWhenTheKeyStoreWasReadAndNeitherLocationHoldsTheKey() {
        assertEquals("the real AndroidKeyStore is unavailable here: unknown, never gone", "unknown", SecureStorageRecovery.keyMaterial(context, null))
        SecureStorageRecovery.aliasProbeForTest = { throw java.security.KeyStoreException("busy") }
        put("FlutterSecureKeyStorage", wrapped, "w")
        assertEquals("a KeyStore exception is unknown", "unknown", SecureStorageRecovery.keyMaterial(context, null))
        SecureStorageRecovery.aliasProbeForTest = { it == alias("") }
        assertEquals("alias + wrapped key here", "present", SecureStorageRecovery.keyMaterial(context, null))
        SecureStorageRecovery.aliasProbeForTest = { false }
        assertEquals("no alias anywhere", "gone", SecureStorageRecovery.keyMaterial(context, null))
        context.getSharedPreferences("FlutterSecureKeyStorage", Context.MODE_PRIVATE).edit().clear().commit()
        SecureStorageRecovery.aliasProbeForTest = { it == alias("") }
        assertEquals("alias without its wrapped AES key", "gone", SecureStorageRecovery.keyMaterial(context, null))
        // The plugin's alternate (pre-namespace-switch) location still holds the key: not gone.
        put("FlutterSecureKeyStorage:FlutterSecureStorage", wrapped, "w")
        SecureStorageRecovery.aliasProbeForTest = { it == alias(".FlutterSecureStorage") }
        assertEquals("alternate location", "present", SecureStorageRecovery.keyMaterial(context, null))
        put("FlutterSecureKeyStorage:staging", wrapped, "w")
        SecureStorageRecovery.aliasProbeForTest = { it == alias(".staging") }
        assertEquals("staging namespace", "present", SecureStorageRecovery.keyMaterial(context, "staging"))
    }

    /** D256 review 3 P3-3: the escape counter lives in noBackup (never transfers); malformed is an error, not 0. */
    @Test
    fun unreadableStartsCountInNoBackupAndAMalformedCountIsAnError() {
        val file = java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts")
        assertEquals(1, SecureStorageRecovery.noteUnreadableStart(context))
        assertEquals(2, SecureStorageRecovery.noteUnreadableStart(context))
        assertEquals("2", file.readText())
        assertTrue(SecureStorageRecovery.clearUnreadableStarts(context))
        assertTrue(!file.exists())
        assertTrue("clearing nothing is fine", SecureStorageRecovery.clearUnreadableStarts(context))
        file.writeText("x")
        org.junit.Assert.assertThrows(IllegalStateException::class.java) { SecureStorageRecovery.noteUnreadableStart(context) }
        assertEquals("x", file.readText())
    }

    /** Review 4 P3-1 / file-write boundary: the counter is published by app_file_storage's atomic write (its checked
     * rename is pinned in PrivateFilesTest); a write that cannot complete is an error and keeps the committed count. */
    @Test
    fun theCounterIsWrittenThroughAppFileStorageAndAFailedWriteKeepsTheCommittedCount() {
        val file = java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts")
        assertEquals(1, SecureStorageRecovery.noteUnreadableStart(context))
        assertTrue("no temporary left", !java.io.File(file.path + ".file-storage-part").exists())
        // A non-empty directory where the counter's temporary must go: the write cannot complete.
        java.io.File(file.path + ".file-storage-part").apply { mkdirs(); java.io.File(this, "x").writeText("x") }
        org.junit.Assert.assertThrows(Exception::class.java) { SecureStorageRecovery.noteUnreadableStart(context) }
        assertEquals("the committed count is unchanged", "1", file.readText())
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
