package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class CommunityAuthChannelTest {
    private lateinit var messenger: RecordingMessenger
    private lateinit var channel: CommunityAuthChannel
    private lateinit var result: RecordingResult

    private val callback = "com.fentanest.mysafetyreport://auth/callback?code=abc&state=xyz"

    @Before fun setUp() {
        RuntimeEnvironment.getApplication()
        CommunityAuthChannel.takePendingLink()
        messenger = RecordingMessenger()
        channel = CommunityAuthChannel(messenger)
        result = RecordingResult()
    }

    @Test fun aValidCallbackIsCapturedAndTakenExactlyOnce() {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(callback))
        assertTrue(CommunityAuthChannel.captureLink(intent, isRestore = false))
        assertNull("the link is removed from the intent", intent.data)
        assertEquals(callback, CommunityAuthChannel.takePendingLink())
        assertNull("the second take is empty", CommunityAuthChannel.takePendingLink())
    }

    @Test fun linksOutsideTheCallbackContractAreLeftUntouched() {
        for (url in listOf(
            "https://auth/callback?code=1",
            "com.fentanest.mysafetyreport://other/callback?code=1",
            "com.fentanest.mysafetyreport://auth/other?code=1",
            "com.fentanest.mysafetyreport://user@auth/callback?code=1",
            "com.fentanest.mysafetyreport://auth:8080/callback?code=1",
        )) {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
            assertFalse(url, CommunityAuthChannel.captureLink(intent, isRestore = false))
            assertNotNull("$url keeps its data", intent.data)
        }
        val otherAction = Intent(Intent.ACTION_SEND, Uri.parse(callback))
        assertFalse(CommunityAuthChannel.captureLink(otherAction, isRestore = false))
        assertNotNull(otherAction.data)
        assertNull(CommunityAuthChannel.takePendingLink())
    }

    @Test fun restoredAndHistoryLinksAreDroppedFromTheIntentAndNotKept() {
        val restored = Intent(Intent.ACTION_VIEW, Uri.parse(callback))
        assertFalse(CommunityAuthChannel.captureLink(restored, isRestore = true))
        assertNull("the restored intent is still scrubbed", restored.data)
        assertNull(CommunityAuthChannel.takePendingLink())

        val history = Intent(Intent.ACTION_VIEW, Uri.parse(callback))
            .addFlags(Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)
        assertFalse(CommunityAuthChannel.captureLink(history, isRestore = false))
        assertNull(history.data)
        assertNull(CommunityAuthChannel.takePendingLink())
    }

    @Test fun theSignalIsSentOnlyAfterDartTakesTheLink() {
        channel.notifyLinkIfReady()
        assertTrue("Dart is not listening yet", messenger.sent.isEmpty())

        channel.onMethodCall(MethodCall("takePendingLink", null), result)
        assertTrue(result.succeeded)
        assertNull(result.successValue)

        channel.notifyLinkIfReady()
        assertEquals(1, messenger.sent.size)
        assertEquals(CommunityAuthChannel.CHANNEL, messenger.sent[0].first)
        assertEquals("onCommunityAuthLink", messenger.sent[0].second.method)
        assertNull(messenger.sent[0].second.arguments)
    }

    @Test fun aDisposedChannelStopsSignalling() {
        channel.onMethodCall(MethodCall("takePendingLink", null), result)
        channel.dispose()
        channel.notifyLinkIfReady()
        assertTrue(messenger.sent.isEmpty())
    }

    @Test fun unknownMethodsAreNotImplemented() {
        channel.onMethodCall(MethodCall("somethingElse", null), result)
        assertTrue(result.notImplemented)
        assertFalse(result.succeeded)
    }

    private class RecordingMessenger : BinaryMessenger {
        val sent = mutableListOf<Pair<String, MethodCall>>()

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}

        override fun send(channel: String, message: ByteBuffer?) {
            record(channel, message)
        }

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            record(channel, message)
            callback?.reply(null)
        }

        private fun record(channel: String, message: ByteBuffer?) {
            if (message == null) return
            val readable = message.duplicate().apply { flip() }
            sent.add(channel to StandardMethodCodec.INSTANCE.decodeMethodCall(readable))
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
