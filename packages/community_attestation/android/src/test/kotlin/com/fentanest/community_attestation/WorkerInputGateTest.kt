package com.fentanest.community_attestation

import android.os.Looper
import io.flutter.embedding.engine.dart.PlatformMessageHandler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class WorkerInputGateTest {
    @Test fun sealingWaitsForEveryAcceptedPlatformReply() {
        val inputs = WorkerInputGate()
        val delivered = mutableListOf<Int>()
        inputs.setPlatformMessageHandler(object : PlatformMessageHandler {
            override fun handleMessageFromDart(channel: String, message: ByteBuffer?, replyId: Int, messageData: Long) {
                delivered.add(replyId)
            }

            override fun handlePlatformMessageResponse(replyId: Int, reply: ByteBuffer?) = Unit
        })
        inputs.begin()
        inputs.handlePlatformMessage("prefs", null, 41, 0L)
        inputs.handlePlatformMessage("secure-storage", null, 42, 0L)
        assertEquals(listOf(41, 42), delivered)

        var drained = 0
        assertTrue(inputs.seal(onlyUnused = false) { drained++ })
        val main = shadowOf(Looper.getMainLooper())
        main.idle()
        assertEquals("sealing does not drain accepted requests", 0, drained)
        inputs.invokePlatformMessageEmptyResponseCallback(99)
        inputs.invokePlatformMessageEmptyResponseCallback(42)
        main.idle()
        assertEquals("the unrelated and out-of-order replies leave the first request in flight", 0, drained)

        inputs.invokePlatformMessageResponseCallback(41, ByteBuffer.allocateDirect(1), 0)
        main.idle()
        assertEquals(1, drained)
        inputs.invokePlatformMessageEmptyResponseCallback(41)
        main.idle()
        assertEquals("drain only completes once", 1, drained)
    }
}
