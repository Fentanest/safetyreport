package com.fentanest.mysafetyreport

import android.app.Application
import android.app.Notification
import android.content.Context
import android.os.Bundle
import android.service.notification.StatusBarNotification
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowTelephony.ShadowSms

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28, 30])
class NotificationSourceAdmissionTest {
    private val context get() = RuntimeEnvironment.getApplication()
    private val prefs get() = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private lateinit var service: NotificationService
    private val number = "SPP-2609-0335587"

    @Before fun setup() {
        resetStore()
        context.deleteDatabase("processing_inbox.db")
        prefs.edit().clear().putString("flutter.appMode", "standalone")
            .putString("flutter.standaloneUsername", "fixture").commit()
        ShadowSms.setDefaultSmsPackage("fixture.sms")
        service = Robolectric.buildService(NotificationService::class.java).create().get()
    }
    @After fun cleanup() { resetStore() }
    private fun resetStore() {
        val field = ProcessingInboxStore::class.java.getDeclaredField("instance")
        field.isAccessible = true
        (field.get(null) as? ProcessingInboxStore)?.close()
        field.set(null, null)
    }
    private fun post(pkg: String, title: String = "1600-7395", text: String = "안전신문고 신고($number) 보완 요청입니다.") {
        val notification = Notification().apply { extras = Bundle().apply {
            putCharSequence(Notification.EXTRA_TITLE, title)
            putCharSequence(Notification.EXTRA_TEXT, text)
        } }
        service.onNotificationPosted(StatusBarNotification(pkg, pkg, 1, "synthetic", 12345, 0, 0, notification, android.os.Process.myUserHandle(), 0L))
    }
    private fun count() = ProcessingInboxStore.get(context).readableDatabase
        .rawQuery("SELECT COUNT(*) FROM events", null).use { it.moveToFirst(); it.getInt(0) }

    @Test fun disabledSourcesNeverReachTheQueue() {
        prefs.edit().putString(NotificationSources.KEY, "0:none").commit()
        for (pkg in listOf("kr.go.safepeople", "com.kakao.talk", "fixture.sms")) post(pkg)
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
    }

    @Test fun smsQueueContainsOnlyReportNumberAndFollowsDefaultAppChanges() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        post("fixture.sms")
        assertEquals(1, count())
        val db = ProcessingInboxStore.get(context).readableDatabase
        db.rawQuery("SELECT value FROM events", null).use {
            assertTrue(it.moveToFirst()); assertEquals(number, it.getString(0))
        }
        ShadowSms.setDefaultSmsPackage("new.sms")
        post("fixture.sms", text = "안전신문고 신고(SPP-2611-1005989) 처리결과입니다.")
        assertEquals(1, count())
        post("new.sms", text = "안전신문고 신고(SPP-2611-1005989) 처리결과입니다.")
        assertEquals(2, count())
    }

    @Test fun settingsChangeAppliesToNextNotificationWithoutRestart() {
        post("com.kakao.talk")
        assertEquals(1, count())
        prefs.edit().putString(NotificationSources.KEY, "0:sms").commit()
        post("com.kakao.talk", text = "안전신문고 SPP-2611-1005989")
        post("kr.go.safepeople", text = "안전신문고 SPP-2611-1005989")
        assertEquals(1, count())
        post("fixture.sms", text = "안전신문고 SPP-2611-1005989")
        assertEquals(2, count())
    }

    @Test fun privateAndUnidentifiedMessagesAreDiscardedBeforePersistence() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        post("fixture.sms", title = "친구")
        post("fixture.sms", text = "안전신문고 일반 안내")
        post("fixture.sms", text = "개인 대화 $number")
        post("other.app")
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
    }
}
