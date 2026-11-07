package com.fentanest.mysafetyreport

import android.app.Application
import android.app.NotificationManager
import android.content.Context
import org.json.JSONObject
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class NativeUserActionTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val notifications get() = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    private val now = 1_793_491_200_000L
    private fun alert(reason: String = "community_check_required", scope: String = "a:db-login") = JSONObject(mapOf(
        "event_type" to "user_action_$reason", "body" to "앱을 열어 확인해 주세요.", "scope" to scope, "nav_tab" to 0))
    @Before fun setup() {
        app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE).edit().clear()
            .putString(ClientGateGuard.PROCESSING_IDENTITY, JSONObject(mapOf("version" to 1,
                "owner" to "a", "queue_owner" to "a:db-login", "native_generation" to 0)).toString()).commit()
        app.getSharedPreferences("UserActionPublication", Context.MODE_PRIVATE).edit().clear().commit()
        notifications.cancelAll()
    }

    @Test fun parallelEnginesAndRestartCannotRepostSameScopeReasonDay() {
        val executor = Executors.newFixedThreadPool(2)
        val futures = (1..2).map { executor.submit<Boolean> { NativeUserAction.publish(app, alert(), now) } }
        assertTrue(futures.all { it.get(5, TimeUnit.SECONDS) })
        executor.shutdown()
        assertEquals(1, notifications.activeNotifications.size)
        notifications.cancelAll() // Dismissal/process restart does not erase the persisted claim.
        assertTrue(NativeUserAction.publish(app, alert(), now + 1000))
        assertTrue(notifications.activeNotifications.isEmpty())
        assertTrue(NativeUserAction.publish(app, alert(), now + 86_400_000L))
        assertEquals(1, notifications.activeNotifications.size)
    }

    @Test fun aDifferentScopeNeverReceivesAnOldQueuedAction() {
        assertFalse(NativeUserAction.publish(app, alert(scope = "old-account"), now))
        assertTrue(notifications.activeNotifications.isEmpty())
    }

    @Test fun successClearsOnlyTheActionNoticeAndKeepsTheDailyClaim() {
        assertTrue(NativeUserAction.publish(app, alert(), now))
        val clear = alert().put("clear", true)
        assertTrue(NativeUserAction.publish(app, clear, now))
        assertTrue(notifications.activeNotifications.isEmpty())
        assertTrue(NativeUserAction.publish(app, alert(), now))
        assertTrue(notifications.activeNotifications.isEmpty())
    }

    @Test fun missingPermissionDoesNotConsumePublicationOrCreateNoise() {
        shadowOf(notifications).setNotificationsEnabled(false)
        assertFalse(NativeUserAction.publish(app, alert(), now))
        assertTrue(notifications.activeNotifications.isEmpty())
        assertTrue(app.getSharedPreferences("UserActionPublication", Context.MODE_PRIVATE).all.isEmpty())
        shadowOf(notifications).setNotificationsEnabled(true)
        assertTrue(NativeUserAction.publish(app, alert(), now))
        assertEquals(1, notifications.activeNotifications.size)
    }
}
