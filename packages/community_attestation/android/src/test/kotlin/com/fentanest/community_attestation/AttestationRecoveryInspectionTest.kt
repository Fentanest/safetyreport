package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeFileLocks
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import java.security.cert.CertificateFactory

/** Existing JCA certificate fixture + actual native checked counter files/locks; no Android HW claim. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class AttestationRecoveryInspectionTest {
    private lateinit var runtime:AttestationRuntime;private lateinit var root:File;private lateinit var store:KeyStore
    private val scope="a".repeat(64)
    @Before fun setup() {
        installStorageHostIo();runtime=AttestationRuntime.get(RuntimeEnvironment.getApplication())
        root=File(RuntimeEnvironment.getApplication().noBackupFilesDir,"community_attestation")
        NativeFileLocks.acquire(root,"runtime.lock").close() // existing manager synchronization infrastructure
        store=KeyStore.getInstance("JKS").apply {load(null,null)}
        runtime.inspectionKeyStoreForTest={store}
    }
    @After fun cleanup(){runtime.inspectionKeyStoreForTest=null;clearStorageHostIo()}
    private fun files()=root.walkTopDown().filter {it.isFile}.associate {it.relativeTo(root).path to (it.readBytes().toList() to it.lastModified())}
    private fun serializedStore()=ByteArrayOutputStream().also {store.store(it,"fixture".toCharArray())}.toByteArray()
    @Test fun absentIsNullNotZeroAndDoesNotGenerateKeyOrCounter() {
        val before=files();val aliases=store.aliases().toList()
        val found=runtime.inspectExistingSequence(scope)
        assertNull(found.current);assertNull(found.key);assertEquals(aliases,store.aliases().toList());assertEquals(before,files())
        assertFalse(File(root,"sequence-$scope").exists());assertFalse(File(root,"sequence-$scope.creation.json").exists())
    }
    @Test fun existingKeyAndHigherCounterAreReadWithoutChangingAnyAuthorityBytes() {
        val cert=javaClass.classLoader!!.getResourceAsStream("recovery-ec-cert.pem")!!.use {CertificateFactory.getInstance("X.509").generateCertificate(it)}
        store.setCertificateEntry("community_attestation_ec_v1",cert)
        repeat(41){runtime.nextSequence(scope)}
        val before=files();val storeBefore=serializedStore();val found=runtime.inspectExistingSequence(scope)
        assertEquals(41L,found.current);assertTrue(found.current!!>=37L)
        assertEquals(AttestationRuntime.sha256(cert.publicKey.encoded),found.key!!.spkiSha256)
        assertTrue(Regex("[0-9a-f]{64}").matches(found.key!!.canonicalJwkSha256));assertNotEquals(found.key!!.spkiSha256,found.key!!.canonicalJwkSha256)
        assertEquals(before,files());assertArrayEquals(storeBefore,serializedStore());assertEquals(42L,runtime.nextSequence(scope))
    }
    @Test fun ambiguousBackupsMissingPublishedValueAndInvalidCounterNeverBecomeAbsence() {
        val base=File(root,"sequence-$scope")
        for(suffix in listOf(".bak",".new",".creation.json.new",".creation.json.bak")) {
            val file=File(base.path+suffix);file.writeText("17");val before=files()
            assertThrows(ControlError::class.java){runtime.inspectExistingSequence(scope)}
            assertEquals(before,files());file.delete()
        }
        for(value in listOf("", "-1", "NaN", "9007199254740992", "123\n")) {
            base.writeText(value);val before=files();assertThrows(Exception::class.java){runtime.inspectExistingSequence(scope)};assertEquals(before,files());base.delete()
        }
        val marker=File(base.path+".creation.json")
        marker.writeText(obj("format_version" to 1,"writer" to "checked-return-v1","role" to "sequence","file" to base.name,"operation_id" to uuid(),"phase" to "publish_started").toString())
        val before=files();assertThrows(ControlError::class.java){runtime.inspectExistingSequence(scope)};assertEquals(before,files())
    }
    @Test fun wireIdentityUsesTheFrozenCanonicalJwkDomainAndNeverTheServerUuidOrSpki() {
        val repo=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2").isDirectory}
        val vectors=org.json.JSONObject(File(repo,"contracts/campaign-control-v2/frozen-key-vectors.json").readText())
        val jwk=vectors.getJSONObject("publicKeyJwk")
        val params=java.security.AlgorithmParameters.getInstance("EC").apply {init(java.security.spec.ECGenParameterSpec("secp256r1"))}.getParameterSpec(java.security.spec.ECParameterSpec::class.java)
        fun integer(name:String)=java.math.BigInteger(1,java.util.Base64.getUrlDecoder().decode(jwk.text(name)))
        val publicKey=java.security.KeyFactory.getInstance("EC").generatePublic(java.security.spec.ECPublicKeySpec(java.security.spec.ECPoint(integer("x"),integer("y")),params))
        store.setCertificateEntry("community_attestation_ec_v1",PublicFixtureCertificate(publicKey))
        val found=runtime.inspectExistingSequence(scope);val reply=found.reply(uuid(),scope)
        assertEquals(vectors.text("canonicalJwkSha256"),reply.text("existingKeyId"))
        assertEquals(vectors.text("spkiSha256"),found.key!!.spkiSha256)
        assertEquals(canonical(jwk),canonical(reply.getJSONObject("existingPublicKeyJwk")))
        assertNull(found.current);assertEquals("absent",reply.text("state"));assertEquals("present",reply.text("keyState"))
    }
    @Test fun a256BitFieldAloneCannotApproveWrongCurveParametersOrAnInvalidPoint() {
        val certificate=javaClass.classLoader!!.getResourceAsStream("recovery-ec-cert.pem")!!.use {CertificateFactory.getInstance("X.509").generateCertificate(it)}
        val key=certificate.publicKey as java.security.interfaces.ECPublicKey
        for(kind in listOf("wrong_order","invalid_point")) {
            val altered=object:java.security.interfaces.ECPublicKey {
                override fun getAlgorithm()="EC"
                override fun getFormat()="X.509"
                override fun getEncoded()=key.encoded
                override fun getW()=if(kind=="invalid_point")java.security.spec.ECPoint(java.math.BigInteger.ZERO,java.math.BigInteger.ZERO) else key.w
                override fun getParams()=if(kind=="wrong_order")java.security.spec.ECParameterSpec(key.params.curve,key.params.generator,key.params.order.add(java.math.BigInteger.ONE),key.params.cofactor) else key.params
            }
            store.setCertificateEntry("community_attestation_ec_v1",PublicFixtureCertificate(altered))
            val before=files();assertThrows(Exception::class.java){runtime.inspectExistingSequence(scope)};assertEquals(before,files())
        }
    }
    private class PublicFixtureCertificate(private val key:java.security.PublicKey):java.security.cert.Certificate("X.509") {
        override fun getEncoded()=key.encoded
        override fun verify(key:java.security.PublicKey) {throw AssertionError("not certificate-chain validation")}
        override fun verify(key:java.security.PublicKey,provider:String) {throw AssertionError("not certificate-chain validation")}
        override fun getPublicKey()=key
        override fun toString()="synthetic native public key fixture"
    }
    @Test fun keyReadFailureAndUnsafeScopeAreErrorsWithoutAllocation() {
        val before=files();runtime.inspectionKeyStoreForTest={throw java.security.KeyStoreException("actual source read unavailable")}
        assertThrows(java.security.KeyStoreException::class.java){runtime.inspectExistingSequence(scope)};assertEquals(before,files())
        assertThrows(IllegalArgumentException::class.java){runtime.inspectExistingSequence("../not-a-scope")};assertEquals(before,files())
    }
}
