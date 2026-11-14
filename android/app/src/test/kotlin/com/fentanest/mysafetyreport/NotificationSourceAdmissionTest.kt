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
import org.robolectric.shadows.ShadowLog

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
        ShadowLog.clear()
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
    private fun postNotification(notification: Notification) {
        service.onNotificationPosted(StatusBarNotification("fixture.sms", "fixture.sms", 1, "synthetic", 12345, 0, 0, notification, android.os.Process.myUserHandle(), 0L))
    }
    private fun smsNotification(title: String = "1600-7395", text: CharSequence? = "안전신문고 $number") = Notification().apply {
        extras = Bundle().apply { putCharSequence(Notification.EXTRA_TITLE, title); putCharSequence(Notification.EXTRA_TEXT, text) }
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
        post("fixture.sms", title = "친구", text = "개인 대화 $number")
        post("other.app")
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
    }
    @Test fun disabledSmsAndPrivateSenderNeverTouchPoisonBody() {
        prefs.edit().putString(NotificationSources.KEY, "0:none").commit()
        postNotification(smsNotification(text = SmsNotificationTest.PoisonText()))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.disabled", 0))
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        postNotification(smsNotification("친구", SmsNotificationTest.PoisonText()))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.sender_other", 0))
        assertEquals(0L, prefs.getLong("flutter.smsRecognitionCount.storage_failed", 0))
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
        ShadowLog.getLogsForTag("SR_U2").forEach {
            assertFalse(it.msg.contains("fields")); assertFalse(it.msg.contains("sender\""))
        }
    }
    @Test fun noNumberAndRedactedBodyLeaveNoQueueOrScheduledFallback() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        postNotification(smsNotification(text = "신고 보완 요청"))
        postNotification(smsNotification(text = "민감한 알림 콘텐츠 숨김"))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.no_report_number", 0))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.redaction_marker", 0))
        assertEquals(0L, prefs.getLong("flutter.smsRecognitionCount.storage_failed", 0))
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
        assertFalse(prefs.contains(SmsRecognitionDiagnostics.LAST_AT))
    }
    @Test fun partialCompanyNameIsCountedWithoutShapeOrBody() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        postNotification(smsNotification("안전신문고 친구", SmsNotificationTest.PoisonText()))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.sender_partial_name", 0))
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
        assertFalse(ShadowLog.getLogsForTag("SR_U2").single().msg.contains("fields"))
    }
    @Test fun summaryChildAndRepeatedMessagesPersistOneReport() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        postNotification(smsNotification())
        postNotification(smsNotification().apply { flags = Notification.FLAG_GROUP_SUMMARY })
        repeat(10) { postNotification(smsNotification()) }
        assertEquals(1, count())
        assertTrue(prefs.getLong(SmsRecognitionDiagnostics.LAST_AT, 0) > 0)
        val lines = ShadowLog.getLogsForTag("SR_U2").map { it.msg }
        assertTrue(lines.any { it.contains("accepted_number") })
        lines.forEach { line ->
            for (privateValue in listOf(number, "1600-7395", "안전신문고")) assertFalse(line, line.contains(privateValue))
        }
    }
    @Test fun storageFailureIsVisibleWithoutNotificationValues() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        val db = ProcessingInboxStore.get(context).writableDatabase
        db.execSQL("CREATE TRIGGER fail_sms_insert BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT,'fixture'); END")
        postNotification(smsNotification())
        assertEquals(0, count())
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.storage_failed", 0))
        assertFalse(prefs.contains(SmsRecognitionDiagnostics.LAST_AT))
        val notices = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
        assertEquals(1, notices.activeNotifications.size)
        assertTrue(NativeProcessingRecovery.required(context))
    }

    @Test fun formattedPartialNameAndPersonalNameAreStillRejectedBeforeBodyRead() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        postNotification(smsNotification("\u2068안전신문고 고객센터\u2069", SmsNotificationTest.PoisonText()))
        postNotification(smsNotification("\u2068홍길동\u2069", SmsNotificationTest.PoisonText()))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.sender_partial_name", 0))
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.sender_other", 0))
        assertEquals(0L, prefs.getLong("flutter.smsRecognitionCount.accepted_normalized_sender", 0))
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
        ShadowLog.getLogsForTag("SR_U2").forEach { assertFalse(it.msg.contains("fields")); assertFalse(it.msg.contains("홍길동")) }
    }

    @Test fun unverifiedSenderParseFailureIsQuietAndCreatesNoRecoveryObligation() {
        prefs.edit().putString(NotificationSources.KEY, "1:sms").commit()
        val n = smsNotification(text = SmsNotificationTest.PoisonText())
        n.extras.putCharSequence(Notification.EXTRA_TITLE, SmsNotificationTest.PoisonText())
        postNotification(n)
        assertEquals(1L, prefs.getLong("flutter.smsRecognitionCount.parse_failed", 0))
        val notices = context.getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
        assertTrue(notices.activeNotifications.isEmpty())
        assertFalse(NativeProcessingRecovery.required(context))
        assertFalse(context.getDatabasePath("processing_inbox.db").exists())
    }

}
