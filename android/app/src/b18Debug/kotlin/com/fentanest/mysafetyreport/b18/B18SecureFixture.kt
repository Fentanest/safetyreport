package com.fentanest.mysafetyreport.b18

import android.content.Context
import android.util.Base64
import android.util.Log
import com.fentanest.mysafetyreport.SecureStorageRecovery
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest

internal class B18SecureFixture(private val app: Context) {
    private val prefs get() = app.getSharedPreferences("FlutterSecureStorage", Context.MODE_PRIVATE)

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "com.fentanest.mysafetyreport/secure_storage").setMethodCallHandler { call, result ->
            val namespace = call.argument<String>("namespace")
            when (call.method) {
                "storedSecureEntries" -> result.success(try { prefs.all.size } catch (_: Exception) { -1 })
                "secureStorageKeyMaterial" -> result.success(SecureStorageRecovery.keyMaterial(app, namespace))
                "secureStorageKeyNames" -> try {
                    result.success(SecureStorageRecovery.keyNames(app, namespace))
                } catch (e: Exception) {
                    result.error("secure_storage_key_names", e.javaClass.simpleName, null)
                }
                "noteSecureStorageUnreadableStart" -> try {
                    result.success(SecureStorageRecovery.noteUnreadableStart(app))
                } catch (e: Exception) {
                    result.error("secure_storage_unreadable_starts", e.javaClass.simpleName, null)
                }
                "clearSecureStorageUnreadableStarts" -> result.success(try {
                    SecureStorageRecovery.clearUnreadableStarts(app)
                } catch (_: Exception) { false })
                else -> result.notImplemented()
            }
        }
    }

    fun corrupt() {
        check(SecureStorageRecovery.keyNames(app, null).toSet() == keys.toSet())
        check(SecureStorageRecovery.keyMaterial(app, null) == "present")
        check(app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .getBoolean("flutter.secureStorageV11Initialized", false))
        val before = keys.associateWith(::ciphertext)
        val damaged = Base64.decode(before.getValue(broken), Base64.DEFAULT)
        check(damaged.size > 28)
        damaged[damaged.lastIndex] = (damaged.last().toInt() xor 1).toByte()
        check(prefs.edit().putString(prefix + broken, Base64.encodeToString(damaged, Base64.DEFAULT)).commit())
        for (key in keys) {
            val after = ciphertext(key)
            check((after != before.getValue(key)) == (key == broken))
            Log.i("SR_B18", "SR_B18_CIPHERTEXT pid=${android.os.Process.myPid()} key=$key before=${sha(before.getValue(key))} after=${sha(after)}")
        }
    }

    private fun ciphertext(key: String): String = checkNotNull(prefs.getString(prefix + key, null))

    private fun sha(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray())
        .joinToString("") { "%02x".format(it) }

    private companion object {
        const val prefix = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_"
        const val broken = "b18_p3_damaged"
        val keys = listOf("b18_p3_normal_a", "b18_p3_normal_b", broken)
    }
}
