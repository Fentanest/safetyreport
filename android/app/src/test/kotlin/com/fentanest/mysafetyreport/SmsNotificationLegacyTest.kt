package com.fentanest.mysafetyreport

import android.app.Application
import android.app.Notification
import android.os.Bundle
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24])
class SmsNotificationLegacyTest {
    private val report = "SPP-2026-0000001"
    @Test fun minimumApiReadsTitleAndExpandedBodyWithoutPersonApi() {
        val n = Notification().apply { extras = Bundle().apply {
            putCharSequence(Notification.EXTRA_TITLE, "+82 1600-7395")
            putCharSequence(Notification.EXTRA_BIG_TEXT, "처리결과 $report")
        } }
        assertEquals(setOf(report), SmsNotification.read(n).reports)
    }
    @Test fun minimumApiReadsLegacyMessagingSender() {
        val n = Notification().apply { extras = Bundle().apply {
            putCharSequence(Notification.EXTRA_TITLE, "안전신문고")
            putParcelableArray(Notification.EXTRA_MESSAGES, arrayOf(Bundle().apply {
                putCharSequence("sender", "1600-7395"); putCharSequence("text", "처리결과 $report")
            }))
        } }
        assertEquals(setOf(report), SmsNotification.read(n).reports)
    }
    @Test fun minimumApiPrivateConversationIsNotAccepted() {
        val n = Notification().apply { extras = Bundle().apply {
            putCharSequence(Notification.EXTRA_TITLE, "친구")
            putCharSequence(Notification.EXTRA_TEXT, "안전신문고 1600-7395 $report")
        } }
        assertFalse(SmsNotification.read(n).accepted)
    }
}
