package com.fentanest.mysafetyreport

import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class LegacyClientCleanupTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private val prefs get() = app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private val nm get() = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    @Before fun setup() {
        prefs.edit().clear().commit()
        nm.cancelAll()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.createNotificationChannel(NotificationChannel("app_push_v2", "앱 알림", NotificationManager.IMPORTANCE_HIGH))
        }
        show(null, LegacyClientCleanup.LEGACY_WS_FOREGROUND_NOTIF_ID)
        show(null, LegacyClientCleanup.LEGACY_WS_BULK_CHANGE_NOTIF_ID)
        show(LegacyClientCleanup.LEGACY_WS_PUSH_TAG, 0)
        show(null, 4001)
        show("app", 3001)
        show("sr-report:SPP-1", 1)
    }

    private fun show(tag: String?, id: Int) {
        val notification = NativeNotifications.builder(app, "app_push_v2")
            .setSmallIcon(R.drawable.ic_stat_logo)
            .build()
        if (tag == null) nm.notify(id, notification) else nm.notify(tag, id, notification)
    }

    private fun active(): Set<String> = nm.activeNotifications.map { sbn ->
        if (sbn.tag == null) "id:${sbn.id}" else "tag:${sbn.tag}"
    }.toSet()

    private val all = setOf("id:1001", "id:7000001", "tag:ws-push", "id:4001", "tag:app", "tag:sr-report:SPP-1")
    private val standaloneOnly = setOf("id:4001", "tag:app", "tag:sr-report:SPP-1")

    @Test fun aFreshInstallWithoutEitherKeyIsLeftAlone() {
        assertFalse(LegacyClientCleanup.shouldCleanup(prefs))
        assertFalse(LegacyClientCleanup.cleanupIfNeeded(app))
        assertEquals("no notification may be cancelled without evidence of the old client", all, active())
    }

    @Test fun standaloneModeIsLeftAlone() {
        listOf(null, "", "   ").forEach { baseUrl ->
            prefs.edit().clear().putString("flutter.appMode", "standalone").apply {
                if (baseUrl != null) putString("flutter.baseUrl", baseUrl)
            }.commit()
            assertFalse("baseUrl=$baseUrl", LegacyClientCleanup.shouldCleanup(prefs))
            assertFalse("baseUrl=$baseUrl", LegacyClientCleanup.cleanupIfNeeded(app))
            assertEquals("baseUrl=$baseUrl", all, active())
        }
    }

    @Test fun serverModeCancelsOnlyOldClientNotificationsAndAddsNoPrefsKey() {
        prefs.edit().putString("flutter.appMode", "server").commit()
        val keysBefore = prefs.all.keys.toSet()
        assertTrue(LegacyClientCleanup.shouldCleanup(prefs))
        assertTrue(LegacyClientCleanup.cleanupIfNeeded(app))
        assertEquals(standaloneOnly, active())
        assertEquals("cleanup must not write any preference", keysBefore, prefs.all.keys.toSet())
    }

    @Test fun aLeftoverBaseUrlMarksAnOldClientEvenWithoutServerMode() {
        listOf(null, "standalone").forEach { appMode ->
            prefs.edit().clear().putString("flutter.baseUrl", "https://old.example").apply {
                if (appMode != null) putString("flutter.appMode", appMode)
            }.commit()
            assertTrue("appMode=$appMode", LegacyClientCleanup.shouldCleanup(prefs))
            assertTrue("appMode=$appMode", LegacyClientCleanup.cleanupIfNeeded(app))
            assertEquals("appMode=$appMode", standaloneOnly, active())
            nm.cancelAll()
            show(null, LegacyClientCleanup.LEGACY_WS_FOREGROUND_NOTIF_ID)
            show(null, LegacyClientCleanup.LEGACY_WS_BULK_CHANGE_NOTIF_ID)
            show(LegacyClientCleanup.LEGACY_WS_PUSH_TAG, 0)
            show(null, 4001)
            show("app", 3001)
            show("sr-report:SPP-1", 1)
        }
    }

    @Test fun mainActivityCleansUpOnceOnCreateAndNeverOnResume() {
        val directory = listOf(
            "src/main/kotlin/com/fentanest/mysafetyreport",
            "app/src/main/kotlin/com/fentanest/mysafetyreport",
            "android/app/src/main/kotlin/com/fentanest/mysafetyreport",
        ).map(::File).first { File(it, "MainActivity.kt").isFile }
        val source = File(directory, "MainActivity.kt").readText()
        assertEquals(
            "the cleanup runs exactly once, from onCreate",
            1,
            Regex("LegacyClientCleanup\\.cleanupIfNeeded\\(this\\)").findAll(source).count(),
        )
        val onCreate = source.substringAfter("override fun onCreate(")
            .substringBefore("private fun configureSystemBarAppearance(")
        assertTrue(onCreate.contains("LegacyClientCleanup.cleanupIfNeeded(this)"))
        val onResume = source.substringAfter("override fun onResume()")
        assertFalse(onResume.contains("LegacyClientCleanup"))
    }
}
