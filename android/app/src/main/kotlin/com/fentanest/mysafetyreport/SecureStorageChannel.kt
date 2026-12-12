package com.fentanest.mysafetyreport

import android.content.Context
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * flutter_secure_storage 9 → 10 이관 확인용 채널(lib/services/secure_storage_migration.dart).
 * 값은 읽지 않고 키 이름만 센다.
 */
class SecureStorageChannel(private val context: Context, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler(::onMethodCall)
    }

    internal fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "unmigratedLegacyEntries" -> result.success(unmigratedLegacyEntries())
            // v11: count every entry, including default-cipher v9 data and keysets.
            // Do not initialize the secure-storage plugin or inspect/log values.
            // Explicit recovery confirmation only; never touch FlutterSharedPreferences
            // or any database. Clear v9 ciphertext/keysets without initializing v11.
            "resetSecureStorageForReauthentication" -> result.success(try {
                SecureStorageRecovery.reset(context, call.argument<String>("namespace"))
            } catch (_: Exception) { false })
            // Escape counter in noBackup (never transfers).
            "noteSecureStorageUnreadableStart" -> try {
                result.success(SecureStorageRecovery.noteUnreadableStart(context))
            } catch (e: Exception) {
                result.error("secure_storage_unreadable_starts", e.javaClass.simpleName, null)
            }
            "clearSecureStorageUnreadableStarts" -> result.success(try {
                SecureStorageRecovery.clearUnreadableStarts(context)
            } catch (_: Exception) { false })
            // Does the key that decrypts the store still exist (KeyStore read without an exception)?
            "secureStorageKeyMaterial" -> result.success(SecureStorageRecovery.keyMaterial(context, call.argument<String>("namespace")))
            // Names only (no values, no plugin initialization) for the per-key undecryptable check.
            "secureStorageKeyNames" -> try {
                result.success(SecureStorageRecovery.keyNames(context, call.argument<String>("namespace")))
            } catch (e: Exception) {
                result.error("secure_storage_key_names", e.javaClass.simpleName, null)
            }
            "storedSecureEntries" -> result.success(try {
                context.getSharedPreferences(SECURE_STORAGE_PREFS, Context.MODE_PRIVATE).all.size
            } catch (_: Exception) { -1 })
            else -> result.notImplemented()
        }
    }

    /**
     * v9 EncryptedSharedPreferences 로 저장돼 아직 새 cipher 로 옮겨지지 않은 항목 수.
     * v9 ESP 항목은 이름이 암호화돼 플러그인 접두사가 없고, v10 이관이 끝나면 접두사 있는 항목과 keyset 두 줄만 남는다
     * (에뮬레이터에서 이관 전후 파일로 확인). 값은 읽지 않는다. 파일을 못 읽으면 -1(미확인 — 이관 완료로 보지 않음).
     */
    internal fun unmigratedLegacyEntries(): Int = try {
        context.getSharedPreferences(SECURE_STORAGE_PREFS, Context.MODE_PRIVATE).all.keys.count { key ->
            !key.startsWith(SECURE_STORAGE_KEY_PREFIX) && !key.startsWith(ESP_KEYSET_PREFIX) &&
                key !in SECURE_STORAGE_META_KEYS
        }
    } catch (e: Exception) {
        -1
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    companion object {
        const val CHANNEL = "com.fentanest.mysafetyreport/secure_storage"
        // flutter_secure_storage 의 자료 파일·키 접두사(v9·v10 같음)와 Jetpack EncryptedSharedPreferences keyset 항목 이름.
        private const val SECURE_STORAGE_PREFS = "FlutterSecureStorage"
        private const val SECURE_STORAGE_KEY_PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg_"
        private const val ESP_KEYSET_PREFIX = "__androidx_security_crypto_encrypted_prefs_"
        // v9 가 알고리즘 변경 때 같은 파일에 적을 수 있는 메타 키(자료 아님) — 남은 ESP 항목으로 세지 않는다.
        private val SECURE_STORAGE_META_KEYS = setOf(
            "FlutterSecureSAlgorithmKey",
            "FlutterSecureSAlgorithmStorage",
            com.fentanest.app_file_storage.OwnerCredentialDurability.pendingKey,
        )
    }
}
