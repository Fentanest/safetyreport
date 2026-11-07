package com.fentanest.mysafetyreport

import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.app.Notification
import android.util.Log

/** Persist before admission checks: a stale gate or unavailable network is retryable. */
class NotificationService : NotificationListenerService() {
    override fun onListenerConnected() {
        super.onListenerConnected()
        NotificationWork.clearLegacyNotice(this)
        NotificationWork.schedule(this)
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        if (!NotificationReports.accepts(sbn.packageName)) return
        val extras = sbn.notification.extras
        val parts = listOf(
            extras.getCharSequence(Notification.EXTRA_TITLE)?.toString(),
            extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
            extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString(),
            extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.joinToString(" "),
        )
        val reports = NotificationReports.extract(parts)
        if (reports.isEmpty()) return
        try {
            val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            val standalone = prefs.getString("flutter.appMode", "server") == "standalone"
            if (standalone && prefs.getBoolean("flutter.standaloneDemoMode", false)) return
            val prefix = if (standalone) PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
            val inbox = ProcessingInboxStore.get(this)
            for (number in reports) inbox.putNotification(prefs, prefix, number, packageName = sbn.packageName)
            // 앞선 실패의 재시도 대기에 묶이지 않게 새 알림은 바로 다시 예약한다.
            NotificationWork.scheduleFresh(this)
        } catch (_: Exception) {
            runCatching { NativeProcessingRecovery.mark(this) }
            NotificationWork.notice(this, "알림을 확인해 주세요", "답변 알림을 저장하거나 확인을 예약하지 못했어요. 앱을 열어 확인해 주세요.")
            Log.w("SafetyReportNS", "notification processing could not be scheduled")
        }
    }
}
