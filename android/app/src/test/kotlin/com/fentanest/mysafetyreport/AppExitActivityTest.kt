package com.fentanest.mysafetyreport

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33], manifest = Config.NONE)
class AppExitActivityTest {
    @Test
    fun explicitExitFinishesTheActivity() {
        // Attach the Activity without creating a Flutter engine in the JVM.
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        val messenger = ExitMessenger()
        activity.registerAppExitChannel(messenger)
        assertFalse(activity.isFinishing)

        messenger.finish()

        assertTrue(activity.isFinishing)
    }

    private class ExitMessenger : BinaryMessenger {
        private var handler: BinaryMessenger.BinaryMessageHandler? = null

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
        ) {
            if (channel == "com.fentanest.mysafetyreport/app_exit") this.handler = handler
        }

        override fun send(channel: String, message: ByteBuffer?) =
            error("Expected an incoming app-exit message")

        override fun send(
            channel: String,
            message: ByteBuffer?,
            callback: BinaryMessenger.BinaryReply?,
        ) = error("Expected an incoming app-exit message")

        fun finish() {
            val codec = StandardMethodCodec.INSTANCE
            val request = codec.encodeMethodCall(MethodCall("finish", null)).apply { flip() }
            var replied = false
            checkNotNull(handler).onMessage(request) { response ->
                assertNull(codec.decodeEnvelope(checkNotNull(response).apply { flip() }))
                replied = true
            }
            assertTrue(replied)
        }
    }
}
