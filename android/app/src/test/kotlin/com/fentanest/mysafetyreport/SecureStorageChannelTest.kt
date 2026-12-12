package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class SecureStorageChannelTest {
    private lateinit var context: Application
    private lateinit var channel: SecureStorageChannel
    private lateinit var result: RecordingResult

    private val prefix = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_"
    private val wrapped = "AESVGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK"

    @Before fun setUp() {
        context = RuntimeEnvironment.getApplication()
        for (file in listOf("FlutterSecureStorage", "FlutterSecureKeyStorage", "FlutterSharedPreferences")) {
            context.getSharedPreferences(file, Context.MODE_PRIVATE).edit().clear().commit()
        }
        java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts").delete()
        channel = SecureStorageChannel(context, RecordingMessenger())
        result = RecordingResult()
    }

    @After fun tearDown() {
        SecureStorageRecovery.aliasProbeForTest = null
        java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts").delete()
    }

    private fun prefs(file: String = "FlutterSecureStorage") =
        context.getSharedPreferences(file, Context.MODE_PRIVATE)

    private fun invoke(method: String, arguments: Any? = null) {
        result = RecordingResult()
        channel.onMethodCall(MethodCall(method, arguments), result)
    }

    @Test fun unmigratedEntriesCountOnlyUnprefixedCipherData() {
        prefs().edit()
            .putString("${prefix}community_session_v1", "cipher-a")
            .putString("__androidx_security_crypto_encrypted_prefs__entry", "keyset")
            .putString("FlutterSecureSAlgorithmKey", "marker")
            .putString("FlutterSecureSAlgorithmStorage", "marker")
            .putString(com.fentanest.app_file_storage.OwnerCredentialDurability.pendingKey, "marker")
            .putString("opaqueLegacyCipherEntry", "v9-data")
            .putString("anotherOpaqueLegacyCipherEntry", "v9-data")
            .commit()

        assertEquals(2, channel.unmigratedLegacyEntries())

        invoke("unmigratedLegacyEntries")
        assertTrue(result.succeeded)
        assertEquals(2, result.successValue)
    }

    @Test fun storedEntriesCountEveryPreferenceKey() {
        prefs().edit()
            .putString("${prefix}a", "1")
            .putString("${prefix}b", "2")
            .putString("FlutterSecureSAlgorithmKey", "3")
            .commit()
        assertEquals(3, prefs().all.size)

        invoke("storedSecureEntries")
        assertTrue(result.succeeded)
        assertEquals(3, result.successValue)
    }

    @Test fun theUnreadableStartCounterNotesClearsAndReportsCorruption() {
        invoke("noteSecureStorageUnreadableStart")
        assertEquals(1, result.successValue)
        invoke("noteSecureStorageUnreadableStart")
        assertEquals(2, result.successValue)

        invoke("clearSecureStorageUnreadableStarts")
        assertEquals(true, result.successValue)
        assertFalse("the counter file is gone", java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts").exists())

        java.io.File(context.noBackupFilesDir, "secure_storage_unreadable_starts").writeText("not-a-number")
        invoke("noteSecureStorageUnreadableStart")
        assertEquals("secure_storage_unreadable_starts", result.errorCode)
        assertFalse(result.succeeded)
    }

    @Test fun keyNamesListThePluginEntriesWithoutValues() {
        prefs().edit()
            .putString("${prefix}standalone_password", "cipher-a")
            .putString("${prefix}community_session_v1", "cipher-b")
            .putString("FlutterSecureSAlgorithmKey", "marker")
            .commit()

        invoke("secureStorageKeyNames")
        assertTrue(result.succeeded)
        assertEquals(listOf("community_session_v1", "standalone_password"), result.successValue)

        prefs("staging").edit().putString("${prefix}staging_only", "cipher-c").commit()
        invoke("secureStorageKeyNames", mapOf("namespace" to "staging"))
        assertEquals(listOf("staging_only"), result.successValue)
    }

    @Test fun keyMaterialUsesTheRecoveryProbe() {
        SecureStorageRecovery.aliasProbeForTest = { throw java.security.KeyStoreException("busy") }
        invoke("secureStorageKeyMaterial")
        assertEquals("unknown", result.successValue)

        SecureStorageRecovery.aliasProbeForTest = { false }
        invoke("secureStorageKeyMaterial")
        assertEquals("gone", result.successValue)

        prefs("FlutterSecureKeyStorage").edit().putString(wrapped, "wrapped").commit()
        SecureStorageRecovery.aliasProbeForTest = { true }
        invoke("secureStorageKeyMaterial")
        assertEquals("present", result.successValue)
    }

    @Test fun resetClearsOnlyTheStorageFiles() {
        prefs().edit().putString("${prefix}a", "1").commit()
        prefs("FlutterSecureKeyStorage").edit().putString(wrapped, "wrapped").commit()
        prefs("FlutterSharedPreferences").edit().putString("flutter.setting", "kept").commit()

        invoke("resetSecureStorageForReauthentication")
        assertTrue(result.succeeded)
        assertEquals(true, result.successValue)
        assertEquals(0, prefs().all.size)
        assertEquals(0, prefs("FlutterSecureKeyStorage").all.size)
        assertEquals("app settings are never touched", 1, prefs("FlutterSharedPreferences").all.size)
    }

    @Test fun unknownMethodsAreNotImplemented() {
        invoke("somethingElse")
        assertTrue(result.notImplemented)
        assertFalse(result.succeeded)
    }

    private class RecordingMessenger : BinaryMessenger {
        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}

        override fun send(channel: String, message: ByteBuffer?) {}

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            callback?.reply(null)
        }
    }

    private class RecordingResult : MethodChannel.Result {
        var successValue: Any? = null
        var succeeded = false
        var errorCode: String? = null
        var notImplemented = false

        override fun success(result: Any?) {
            succeeded = true
            successValue = result
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            this.errorCode = errorCode
        }

        override fun notImplemented() {
            notImplemented = true
        }
    }
}
