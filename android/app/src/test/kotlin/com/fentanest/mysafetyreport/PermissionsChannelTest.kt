package com.fentanest.mysafetyreport

import android.app.Activity
import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.nio.ByteBuffer
import java.time.Duration
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class PermissionsChannelTest {
    private lateinit var activity: Activity
    private lateinit var messenger: RecordingMessenger
    private lateinit var channel: PermissionsChannel
    private lateinit var result: RecordingResult
    private var refreshCalls = 0

    private val notificationManager
        get() = activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    @Before fun setUp() {
        RuntimeEnvironment.getApplication()
        shadowOf(Looper.getMainLooper()).idle()
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        activity.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            .edit().clear().commit()
        SyncForegroundService.stoppedListener = null
        notificationManager.cancelAll()
        notificationManager.createNotificationChannel(
            NotificationChannel(PermissionsChannel.NOTIF_CHANNEL_APP, "앱 알림", NotificationManager.IMPORTANCE_HIGH)
        )
        messenger = RecordingMessenger()
        refreshCalls = 0
        channel = PermissionsChannel(activity, messenger) { refreshCalls++ }
        result = RecordingResult()
    }

    @After fun tearDown() {
        channel.dispose(false)
        SyncForegroundService.stoppedListener = null
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun invoke(method: String, arguments: Any? = null) {
        result = RecordingResult()
        channel.onMethodCall(MethodCall(method, arguments), result)
    }

    private fun navigateCalls() = messenger.sent.count { it.method == "navigateToTab" }

    @Test fun deviceInformationComesFromThePlatform() {
        invoke("getAndroidSdkInt")
        assertEquals(Build.VERSION.SDK_INT, result.successValue)

        invoke("getDeviceModel")
        assertEquals(mapOf("model" to Build.MODEL, "release" to Build.VERSION.RELEASE), result.successValue)

        invoke("getDeviceName")
        assertEquals(Build.MODEL, result.successValue)
    }

    @Test fun notificationListenerStateFollowsTheSecureSetting() {
        invoke("isNotificationListenerEnabled")
        assertEquals(false, result.successValue)

        Settings.Secure.putString(
            activity.contentResolver,
            "enabled_notification_listeners",
            "${activity.packageName}/.NotificationService",
        )
        invoke("isNotificationListenerEnabled")
        assertEquals(true, result.successValue)
    }

    @Test fun refreshQuickActionsUsesTheActivityCallback() {
        invoke("refreshQuickActions")
        assertTrue(result.succeeded)
        assertEquals(true, result.successValue)
        assertEquals(1, refreshCalls)
    }

    @Test fun cancelChangeNotificationsCancelsAndAnswers() {
        invoke("cancelChangeNotifications", mapOf(
            "report_numbers" to listOf("SPP-1"),
            "group_ids" to emptyList<String>(),
            "all" to false,
        ))
        assertTrue(result.succeeded)
        assertEquals(0, (result.successValue as Number).toInt())
    }

    @Test fun aGeneralNotificationIsPostedOnTheAppChannel() {
        invoke("showNotification", mapOf(
            "title" to "크롤링 완료",
            "body" to "새 신고 3건을 확인했어요.",
            "nav_tab" to 6,
            "nav_event_type" to "quick_sync",
        ))
        assertTrue(result.succeeded)
        assertNull(result.successValue)
        assertNotNull(shadowOf(notificationManager).getNotification("app", 3000))
    }

    @Test fun aUserActionNotificationGoesToTheDurablePublisher() {
        val event = "user_action_community_login_required"
        invoke("showNotification", mapOf("event_type" to event, "body" to "다시 로그인해 주세요."))
        assertTrue(result.succeeded)
        assertNull(result.successValue)
        val id = 7400 + (event.hashCode() and 0xff)
        assertNotNull(shadowOf(notificationManager).getNotification("user_action", id))
    }

    @Test fun pendingNavigationIsDeliveredOnceDartAcceptsIt() {
        val nav = mapOf<String, Any>(
            "tab" to 6,
            "sub_tab" to -1,
            "event_type" to "",
            "payload_json" to "",
        )
        channel.enqueuePendingNav(nav)
        assertEquals(1, navigateCalls())
        assertEquals(nav, messenger.sent[0].arguments)

        // Dart had no handler yet (notImplemented): the request stays and is sent again on dartReady.
        invoke("dartReady")
        assertTrue(result.succeeded)
        assertEquals(true, result.successValue)
        assertEquals(2, navigateCalls())

        messenger.respondWithNotImplemented = false
        invoke("dartReady")
        assertEquals(3, navigateCalls())

        invoke("dartReady")
        assertEquals("a delivered navigation is not sent again", 3, navigateCalls())
    }

    @Test fun pendingNavigationIsRetriedAfterTheShortDelay() {
        channel.enqueuePendingNav(mapOf<String, Any>("tab" to 3, "sub_tab" to -1, "event_type" to "", "payload_json" to ""))
        assertEquals(1, navigateCalls())
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofMillis(500))
        assertEquals(2, navigateCalls())
    }

    @Test fun syncServiceCallsAnswerOwnerMismatches() {
        val owner = "test-owner-${java.util.UUID.randomUUID()}"
        invoke("updateSyncFgs", mapOf("owner" to owner, "message" to "진행 중"))
        assertTrue(result.succeeded)
        assertEquals(false, result.successValue)

        invoke("stopSyncFgs", mapOf("owner" to owner))
        assertTrue(result.succeeded)
        assertEquals(true, result.successValue)
    }

    @Test fun startingTheSyncServiceWithoutAnOwnerFails() {
        invoke("startSyncFgs", mapOf("message" to "진행 중"))
        assertEquals("SYNC_FGS_START_FAILED", result.errorCode)
        assertFalse(result.succeeded)
    }

    @Test fun unknownMethodsAreNotImplemented() {
        invoke("somethingElse")
        assertTrue(result.notImplemented)
        assertFalse(result.succeeded)
    }

    private class RecordingMessenger : BinaryMessenger {
        val sent = mutableListOf<MethodCall>()
        var respondWithNotImplemented = true
        private val codec = StandardMethodCodec.INSTANCE

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {}

        override fun send(channel: String, message: ByteBuffer?) {
            record(message)
        }

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            record(message)
            val reply = if (respondWithNotImplemented) null
            else codec.encodeSuccessEnvelope(true).apply { flip() }
            callback?.reply(reply)
        }

        private fun record(message: ByteBuffer?) {
            if (message == null) return
            val readable = message.duplicate().apply { flip() }
            sent.add(codec.decodeMethodCall(readable))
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
