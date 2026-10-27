package com.fentanest.community_attestation

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.util.Base64
import java.security.interfaces.ECPublicKey
import com.google.android.gms.tasks.Tasks
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityManager
import java.io.File
import java.io.RandomAccessFile
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.TimeUnit

/** Shared by all Flutter engines and Workers. No Activity or auth prompt. */
class AttestationRuntime private constructor(context: Context) {
    private val app = context.applicationContext
    private val root = File(app.noBackupFilesDir, "community_attestation").apply { mkdirs() }
    private val mutex = Any()
    private var provider: StandardIntegrityManager.StandardIntegrityTokenProvider? = null
    private var preparedProject: Long? = null

    companion object {
        private const val ALIAS = "community_attestation_ec_v1"
        @Volatile private var instance: AttestationRuntime? = null
        fun get(context: Context): AttestationRuntime = instance ?: synchronized(this) {
            instance ?: AttestationRuntime(context).also { instance = it }
        }
        fun sha256(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256")
            .digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
    }

    /** OS lock coordinates independent engines/processes; process death releases it. */
    private fun <T> locked(body: () -> T): T = synchronized(mutex) {
        RandomAccessFile(File(root, "runtime.lock"), "rw").use { file ->
            file.channel.lock().use { body() }
        }
    }
    private fun keys(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun ensureKey(store: KeyStore) {
        if (store.containsAlias(ALIAS)) return
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
            initialize(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setUserAuthenticationRequired(false).build())
        }.generateKeyPair()
    }
    fun key(): Map<String, Any> = locked {
        val store = keys(); ensureKey(store)
        val publicKey = store.getCertificate(ALIAS).publicKey as ECPublicKey
        fun coordinate(value: java.math.BigInteger): String {
            val source = value.toByteArray()
            val fixed = ByteArray(32)
            val size = minOf(source.size, 32)
            System.arraycopy(source, source.size - size, fixed, 32 - size, size)
            return Base64.encodeToString(fixed, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        }
        mapOf("algorithm" to "ECDSA_SHA256_DER", "public_key_spki" to publicKey.encoded,
            "spki_sha256" to sha256(publicKey.encoded),
            "public_key_jwk" to mapOf("kty" to "EC", "crv" to "P-256", "x" to coordinate(publicKey.w.affineX), "y" to coordinate(publicKey.w.affineY)))
    }
    fun sign(bytes: ByteArray): ByteArray = locked {
        require(bytes.isNotEmpty() && bytes.size <= 4 * 1024 * 1024) { "sign_input_invalid" }
        val store = keys(); ensureKey(store)
        val privateKey = store.getKey(ALIAS, null) as java.security.PrivateKey
        Signature.getInstance("SHA256withECDSA").run { initSign(privateKey); update(bytes); sign() }
    }
    fun verify(bytes: ByteArray, signature: ByteArray): Boolean = locked {
        Signature.getInstance("SHA256withECDSA").run {
            initVerify(keys().getCertificate(ALIAS).publicKey); update(bytes); verify(signature)
        }
    }
    /** Durable allocation. Skipped allocations are never silently reused. */
    fun nextSequence(scopeHash: String): Long = locked {
        require(Regex("^[0-9a-f]{64}$").matches(scopeHash)) { "scope_hash_invalid" }
        val state = AtomicFile(File(root, "sequence-$scopeHash"))
        val previous = if (state.baseFile.exists() || File(state.baseFile.path + ".bak").exists()) state.openRead().use {
            it.readBytes().toString(Charsets.US_ASCII).toLong()
        } else 0L
        check(previous >= 0 && previous < 9007199254740991L) { "sequence_exhausted" }
        val next = previous + 1
        val output = state.startWrite()
        try { output.write(next.toString().toByteArray(Charsets.US_ASCII)); state.finishWrite(output) }
        catch (e: Exception) { state.failWrite(output); throw e }
        next
    }
    /** Run only on plugin IO executor or Worker, never the UI thread. */
    fun token(cloudProjectNumber: Long, requestHash: String): String = locked {
        require(cloudProjectNumber > 0) { "cloud_project_number_required" }
        require(Regex("^(?:[0-9a-f]{64}|[A-Za-z0-9_-]{43})$").matches(requestHash)) { "request_hash_invalid" }
        if (provider == null || preparedProject != cloudProjectNumber) {
            provider = Tasks.await(IntegrityManagerFactory.createStandard(app).prepareIntegrityToken(
                StandardIntegrityManager.PrepareIntegrityTokenRequest.builder()
                    .setCloudProjectNumber(cloudProjectNumber).build()), 60, TimeUnit.SECONDS)
            preparedProject = cloudProjectNumber
        }
        try {
            Tasks.await(provider!!.request(StandardIntegrityManager.StandardIntegrityTokenRequest.builder()
                .setRequestHash(requestHash).build()), 60, TimeUnit.SECONDS).token()
        } catch (e: Exception) {
            provider = null; preparedProject = null
            throw e // No fail-open and no hidden request loops.
        }
    }
    fun deviceInfo(): Map<String, Any?> = mapOf(
        "manufacturer" to Build.MANUFACTURER, "model" to Build.MODEL,
        "android_version" to Build.VERSION.RELEASE, "sdk" to Build.VERSION.SDK_INT,
        "security_patch" to Build.VERSION.SECURITY_PATCH, "source" to "client_reported_device",
        "app_version" to app.packageManager.getPackageInfo(app.packageName, 0).versionName,
    )
}
