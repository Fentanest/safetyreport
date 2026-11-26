package com.fentanest.community_attestation

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.fentanest.app_file_storage.RecoveryReadStorage
import java.security.KeyStore
import java.security.MessageDigest
import javax.crypto.KeyGenerator
import javax.crypto.Mac
import javax.crypto.SecretKey

internal object OfficialAccountReconfirmation {
    private const val ALIAS = "safetyreport.official_account_change_reconfirmation.v1"
    private const val ALGORITHM = "HmacSHA256"
    private const val CATALOG = "b7d9a21b1ea3cdadcf7b67fbc8285a71ce80bd2df98c5e1b8d07be9c222126ee"
    private val hex = Regex("[0-9a-f]{64}")
    private val failures = setOf("native.shared_work", "native.shared_worklogs")

    fun originalPin(app: Context): String? {
        val bytes = RecoveryReadStorage(app).bytes(
            RecoveryReadStorage.Root.NO_BACKUP, ORIGIN_PIN, 16384,
        ) ?: return null
        val pin = OriginAuditPin.parse(ControlRecoveryJson.objectFrom(bytes))
        val audit = pin.audit.json()
        val sources = audit.getJSONObject("sources")
        if (pin.format != 1L || audit.text("catalogSha256") != CATALOG ||
            sources.length() != 12 ||
            sources.keys().asSequence().any {
                sources.text(it) != if (it in failures) "malformed" else "absent"
            } || failures.any { !sources.has(it) }
        ) return null
        return digestBytes(bytes)
    }

    @Synchronized
    private fun key(create: Boolean): SecretKey? {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (store.containsAlias(ALIAS)) {
            return store.getKey(ALIAS, null) as? SecretKey ?: error("reconfirmation_key")
        }
        if (!create) return null
        return KeyGenerator.getInstance(ALGORITHM, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                .setKeySize(256).build())
            generateKey()
        }
    }

    private fun decode(value: String): ByteArray {
        require(hex.matches(value))
        return ByteArray(32) { value.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    }

    internal fun authenticate(key: SecretKey, digest: String): ByteArray =
        Mac.getInstance(ALGORITHM).run {
            init(key)
            update("safetyreport/official-account-change-reconfirmation/v1\u0000".toByteArray(Charsets.UTF_8))
            doFinal(decode(digest))
        }

    fun seal(digest: String): String {
        require(hex.matches(digest))
        return authenticate(checkNotNull(key(true)), digest).joinToString("") { "%02x".format(it) }
    }

    fun verify(digest: String, mac: String): Boolean {
        val expected = decode(mac)
        val installed = key(false) ?: return false
        return MessageDigest.isEqual(authenticate(installed, digest), expected)
    }
}
