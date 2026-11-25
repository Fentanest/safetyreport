package com.fentanest.community_attestation

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.interfaces.ECPublicKey
import com.google.android.gms.tasks.Tasks
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityManager
import java.io.File
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.RecoverySourceFailure
import com.fentanest.app_file_storage.HeldStateLock
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.Signature
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.TimeUnit

/** Shared by all Flutter engines and Workers. No Activity or auth prompt. */
class AttestationRuntime private constructor(context: Context) {
    private val app = context.applicationContext
    private val alias = BASE_ALIAS + (app.packageManager.getApplicationInfo(app.packageName,android.content.pm.PackageManager.GET_META_DATA).metaData?.getString("sr.storage.namespace")?.let { "_$it" } ?: "")
    private val root by lazy { NativeStorage.attestationDirectory(app) }
    private val mutex = RecoveryReadStorage.InventoryLock.SEQUENCE
    private var provider: StandardIntegrityManager.StandardIntegrityTokenProvider? = null
    private var preparedProject: Long? = null

    companion object {
        private const val BASE_ALIAS = "community_attestation_ec_v1"
        @Volatile private var instance: AttestationRuntime? = null
        fun get(context: Context): AttestationRuntime =
            forRecoveryInventory(context).also { it.root }

        internal fun forRecoveryInventory(context: Context): AttestationRuntime = instance ?: synchronized(this) {
            instance ?: AttestationRuntime(context).also { instance = it }
        }
        fun sha256(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256")
            .digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
    }

    /** OS lock coordinates independent engines/processes; process death releases it. */
    private fun <T> locked(body: (HeldStateLock) -> T): T = synchronized(mutex) {
        NativeFileLocks.acquire(root,"runtime.lock").use { body(it.stateProof()) }
    }
    private fun keys(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun ensureKey(store: KeyStore) {
        if (store.containsAlias(alias)) return
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
            initialize(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setUserAuthenticationRequired(false).build())
        }.generateKeyPair()
    }
    private fun publicKeyMetadata(publicKey:ECPublicKey):Map<String,Any> {
        fun coordinate(value: java.math.BigInteger): String {
            val source = value.toByteArray()
            val fixed = ByteArray(32)
            val size = minOf(source.size, 32)
            System.arraycopy(source, source.size - size, fixed, 32 - size, size)
            return Base64.encodeToString(fixed, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)
        }
        return mapOf("algorithm" to "ECDSA_SHA256_DER", "public_key_spki" to publicKey.encoded,
            "spki_sha256" to sha256(publicKey.encoded),
            "public_key_jwk" to mapOf("kty" to "EC", "crv" to "P-256", "x" to coordinate(publicKey.w.affineX), "y" to coordinate(publicKey.w.affineY)))
    }
    fun key(): Map<String, Any> = locked {
        val store = keys(); ensureKey(store)
        publicKeyMetadata(store.getCertificate(alias).publicKey as ECPublicKey)
    }
    internal data class ExistingKeyIdentity(val spkiSha256:String,val canonicalJwkSha256:String,val publicKeyJwk:Map<String,String>)
    internal data class ExistingSequence(val current:Long?,val key:ExistingKeyIdentity?) {
        /** Call only after the coordinator checks current recovery/session binding. Never diagnostic data. */
        fun reply(recoveryId:String,scopeHash:String):org.json.JSONObject = obj("kind" to "controlRecoverySequence","state" to if(current==null)"absent" else "present","recoveryId" to recoveryId,"scopeHash" to scopeHash,
            "current" to current,"keyState" to if(key==null)"absent" else "present","existingKeyId" to key?.canonicalJwkSha256,"existingPublicKeyJwk" to key?.let {org.json.JSONObject(it.publicKeyJwk)}).also {
            check(controlV2Matches(controlV2Schemas.getJSONObject("recoverySequenceReply"),it))
        }
    }
    internal var inspectionKeyStoreForTest:(()->KeyStore)?=null
    /** Read only: no key()/ensureKey, checked-state recovery, nextSequence or sign. */
    internal fun inspectExistingSequence(scopeHash:String):ExistingSequence = locked {
        require(Regex("^[0-9a-f]{64}$").matches(scopeHash)){"scope_hash_invalid"}
        fun checked(name:String):File=File(root,name).also {require(it.canonicalFile==it.absoluteFile)}
        val base=checked("sequence-$scopeHash")
        if(listOf(base.name+".bak",base.name+".new",base.name+".creation.json.new",base.name+".creation.json.bak").any {checked(it).exists()})throw ControlError("Fault")
        val marker=checked(base.name+".creation.json")
        val creation=if(marker.exists()) {
            require(marker.isFile && marker.length() in 1..4096)
            ControlRecoveryJson.objectFrom(marker.readBytes()).also {m ->
                require(m.keys().asSequence().toSet()==setOf("format_version","writer","role","file","operation_id","phase"))
                require(m.number("format_version")==1L && m.text("writer")=="checked-return-v1" && m.text("role")=="sequence" && m.text("file")==base.name)
                requireRecoveryUuid(m.text("operation_id"));require(m.text("phase") in setOf("preparing","publish_started"))
            }
        }else null
        val current=if(base.exists()) {
            require(base.isFile && base.length() in 1..32)
            val bytes=base.readBytes();validateSequenceBytes(bytes);bytes.toString(Charsets.US_ASCII).toLong()
        }else {
            if(creation?.text("phase")=="publish_started")throw ControlError("Fault")
            if(creation==null && root.listFiles()?.any {it.name.startsWith(base.name+".unacknowledged-")}!=false)throw ControlError("Fault")
            null // absence is not counter zero
        }
        val store=inspectionKeyStoreForTest?.invoke() ?: keys()
        val key=if(!store.containsAlias(alias))null else {
            val publicKey=store.getCertificate(alias)?.publicKey as? ECPublicKey ?: throw ControlError("Fault")
            validateExistingP256(publicKey)
            val metadata=publicKeyMetadata(publicKey)
            @Suppress("UNCHECKED_CAST") val jwk=metadata.getValue("public_key_jwk") as Map<String,String>
            ExistingKeyIdentity(metadata.getValue("spki_sha256") as String,sha256(canonical(org.json.JSONObject(jwk)).toByteArray(Charsets.UTF_8)),jwk.toMap())
        }
        ExistingSequence(current,key)
    }
    private fun validateExistingP256(key:ECPublicKey) {
        val parameters=java.security.AlgorithmParameters.getInstance("EC").apply {init(ECGenParameterSpec("secp256r1"))}.getParameterSpec(java.security.spec.ECParameterSpec::class.java)
        val actual=key.params
        require(actual.curve==parameters.curve && actual.generator==parameters.generator && actual.order==parameters.order && actual.cofactor==parameters.cofactor){"existing_key_curve_invalid"}
        val point=key.w;val x=point.affineX ?: throw ControlError("Fault");val y=point.affineY ?: throw ControlError("Fault")
        val p=(parameters.curve.field as java.security.spec.ECFieldFp).p
        require(x.signum()>=0 && y.signum()>=0 && x<p && y<p){"existing_key_point_invalid"}
        require(y.multiply(y).mod(p)==x.multiply(x).multiply(x).add(parameters.curve.a.multiply(x)).add(parameters.curve.b).mod(p)){"existing_key_point_invalid"}
        val decoded=java.security.KeyFactory.getInstance("EC").generatePublic(java.security.spec.X509EncodedKeySpec(key.encoded)) as? ECPublicKey ?: throw ControlError("Fault")
        require(decoded.w==point && decoded.params.curve==parameters.curve && decoded.params.order==parameters.order){"existing_key_encoding_invalid"}
    }
    /** Complete alias/counter inventory for D228; F0 never bypasses these reads. */
    private fun <T> inspectRecoveryFiles(
        body: (RecoveryReadStorage, List<String>) -> T,
    ): T = synchronized(mutex) {
        val source = RecoveryReadStorage(app)
        source.withInventoryLock(RecoveryReadStorage.InventoryLock.SEQUENCE) {
            body(source, it)
        } ?: body(source, emptyList())
    }

    internal fun inspectRecoveryKeyHistory():String = inspectRecoveryFiles { _, _ ->
        val store=inspectionKeyStoreForTest?.invoke() ?: keys()
        val allAliases=store.aliases().toList()
        require(allAliases.none {it.startsWith("community_attestation") && it!=BASE_ALIAS && !it.startsWith(BASE_ALIAS+"_")})
        val aliases=allAliases.filter {it==BASE_ALIAS || it.startsWith(BASE_ALIAS+"_")}
        for(name in aliases) {
            val key=store.getCertificate(name)?.publicKey as? ECPublicKey ?: throw ControlError("Fault")
            validateExistingP256(key)
        }
        if(aliases.isEmpty())"absent" else "present"
    }
    internal fun inspectRecoveryCounterHistory(): String = inspectRecoveryFiles { source, names ->
        val role = RecoveryReadStorage.Root.NO_BACKUP
        var present = false
        for (name in names.filter { it.startsWith("sequence-") }) {
            val value = Regex("""^sequence-[0-9a-f]{64}(?:[.]bak|[.]new|[.]unacknowledged-[0-9a-f-]{36})?$""").matches(name)
            val witness = Regex("""^sequence-[0-9a-f]{64}[.]creation[.]json(?:[.]bak|[.]new)?$""").matches(name)
            require(value || witness)
            val bytes = source.bytes(role, "community_attestation/$name", if (value) 32 else 4096)
                ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            if (value) validateSequenceBytes(bytes)
            else {
                val m = ControlRecoveryJson.objectFrom(bytes)
                require(m.keys().asSequence().toSet() == setOf("format_version","writer","role","file","operation_id","phase"))
                require(m.number("format_version")==1L && m.text("writer")=="checked-return-v1" && m.text("role")=="sequence")
                require(m.text("phase") in setOf("preparing","publish_started"))
                requireRecoveryUuid(m.text("operation_id"))
                require(m.text("file") == name.substringBefore(".creation.json"))
            }
            present = true
        }
        if (present) "present" else "absent"
    }

    internal fun inspectRecoveryUnclassified(): String = inspectRecoveryFiles { source, names ->
        for (name in names) {
            if (name == "runtime.lock") continue
            source.size(RecoveryReadStorage.Root.NO_BACKUP, "community_attestation/$name")
                ?: throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)
            if (!name.startsWith("sequence-")) throw ControlError("Fault")
        }
        "absent"
    }

    private fun validateSequenceBytes(bytes:ByteArray) {
        val text=bytes.toString(Charsets.US_ASCII)
        check(Regex("[0-9]+").matches(text)){"sequence_invalid"}
        check(text.toLong() in 0..9007199254740991L){"sequence_invalid"}
    }
    fun sign(bytes: ByteArray): ByteArray = locked {
        require(bytes.isNotEmpty() && bytes.size <= 4 * 1024 * 1024) { "sign_input_invalid" }
        val store = keys(); ensureKey(store)
        val privateKey = store.getKey(alias, null) as java.security.PrivateKey
        Signature.getInstance("SHA256withECDSA").run { initSign(privateKey); update(bytes); sign() }
    }
    fun verify(bytes: ByteArray, signature: ByteArray): Boolean = locked {
        Signature.getInstance("SHA256withECDSA").run {
            initVerify(keys().getCertificate(alias).publicKey); update(bytes); verify(signature)
        }
    }
    /** Durable allocation. Skipped allocations are never silently reused. */
    fun nextSequence(scopeHash: String): Long = locked { held ->
        require(Regex("^[0-9a-f]{64}$").matches(scopeHash)) { "scope_hash_invalid" }
        val state=NativeStorage.checkedState(app,File(root,"sequence-$scopeHash").path,held)
        val previous=state.read(::validateSequenceBytes)?.toString(Charsets.US_ASCII)?.toLong()?:0L
        check(previous < 9007199254740991L) { "sequence_exhausted" }
        val next=previous+1
        NativeStorage.commitState(state,next.toString().toByteArray(Charsets.US_ASCII),::validateSequenceBytes)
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
        "install_id" to NativeInstallation.id(app),
        "manufacturer" to Build.MANUFACTURER, "model" to Build.MODEL,
        "android_version" to Build.VERSION.RELEASE, "sdk" to Build.VERSION.SDK_INT,
        "security_patch" to Build.VERSION.SECURITY_PATCH, "source" to "client_reported_device",
        "app_version" to app.packageManager.getPackageInfo(app.packageName, 0).versionName,
        "app_standby_bucket" to if(Build.VERSION.SDK_INT>=28) runCatching {
            when((app.getSystemService(Context.USAGE_STATS_SERVICE) as android.app.usage.UsageStatsManager).appStandbyBucket) {
                10 -> "active";20 -> "working_set";30 -> "frequent";40 -> "rare";45 -> "restricted";else -> "unknown"
            }
        }.getOrDefault("unknown") else "unknown",
        "battery_restricted" to if(Build.VERSION.SDK_INT>=28) runCatching {(app.getSystemService(Context.ACTIVITY_SERVICE) as android.app.ActivityManager).isBackgroundRestricted}.getOrNull() else null,
    )
}
