package com.fentanest.community_attestation

import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class OfficialAccountReconfirmationTest {
    @Test fun authenticatesOnlyTheReconfirmationDomain() {
        val key = SecretKeySpec(ByteArray(32) { it.toByte() }, "HmacSHA256")
        val digest = "01".repeat(32)
        val expected = "044426afbce2069a473539b5746b717625eb4d3124d2f3e63fd2e702638673e4"
        val bytes = expected.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val sealed = OfficialAccountReconfirmation.authenticate(key, digest)
        assertArrayEquals(bytes, sealed)
        assertFalse(sealed.contentEquals(
            OfficialAccountReconfirmation.authenticate(key, "02" + digest.drop(2))
        ))
        val otherInstall = SecretKeySpec(ByteArray(32) { (it + 1).toByte() }, "HmacSHA256")
        assertFalse(sealed.contentEquals(
            OfficialAccountReconfirmation.authenticate(otherInstall, digest)
        ))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsVariableLengthInput() {
        val key = SecretKeySpec(ByteArray(32), "HmacSHA256")
        OfficialAccountReconfirmation.authenticate(key, "01".repeat(31))
    }
}
