package com.fentanest.mysafetyreport

import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.app.Notification
import android.util.Log
import android.provider.Telephony

/** Persist eligible reports before account/network checks; disabled sources never enter the queue. */
class NotificationService : NotificationListenerService() {
    override fun onListenerConnected() {
        super.onListenerConnected()
        NotificationWork.clearLegacyNotice(this)
        NotificationWork.schedule(this)
    }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        var isSms = false
        var smsSenderVerified = false
        var failure = "parse_failed"
        try {
            val smsPackage = Telephony.Sms.getDefaultSmsPackage(this)
            isSms = !smsPackage.isNullOrBlank() && sbn.packageName == smsPackage
            val sources = NotificationSources.read(prefs)
            // Reject disabled sources before reading any notification text.
            if (!sources.acceptsPackage(sbn.packageName, smsPackage)) {
                if (isSms) SmsRecognitionDiagnostics.record(prefs, "disabled")
                return
            }
            val sms = if (isSms) SmsNotification.read(sbn.notification) { smsSenderVerified = true } else null
            if (sms != null && !sms.accepted) {
                SmsRecognitionDiagnostics.record(prefs, if (sms.sender == SmsNotification.Sender.PARTIAL_NAME) "sender_partial_name" else "sender_other")
                return
            }
            val extras = sbn.notification.extras
            val parts = if (isSms) emptyList() else listOf(
                extras.getCharSequence(Notification.EXTRA_TITLE)?.toString(),
                extras.getCharSequence(Notification.EXTRA_TEXT)?.toString(),
                extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString(),
                extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)?.joinToString(" "),
            )
            val reports = sms?.reports ?: sources.reports(sbn.packageName, parts)
            if (reports.isEmpty()) {
                if (sms != null) SmsRecognitionDiagnostics.record(prefs, if (sms.redactionMarker) "redaction_marker" else "no_report_number", sms)
                return
            }
            val standalone = prefs.getString("flutter.appMode", "server") == "standalone"
            if (standalone && prefs.getBoolean("flutter.standaloneDemoMode", false)) {
                if (isSms) SmsRecognitionDiagnostics.record(prefs, "demo", sms)
                return
            }
            val prefix = if (standalone) PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
            failure = "storage_failed"
            val inbox = ProcessingInboxStore.get(this)
            for (number in reports) inbox.putNotification(prefs, prefix, number, packageName = sbn.packageName)
            if (isSms) SmsRecognitionDiagnostics.record(prefs, if (sms?.senderFormattingRemoved == true) "accepted_normalized_sender" else "accepted_number", sms)
            // 앞선 실패의 재시도 대기에 묶이지 않게 새 알림은 바로 다시 예약한다.
            failure = "schedule_failed"
            NotificationWork.scheduleFresh(this)
        } catch (_: Exception) {
            if (isSms) runCatching { SmsRecognitionDiagnostics.record(prefs, failure) }
            // v2.7.5 also warned for unverified/private parse failures. Such a
            // notification creates no processing obligation: diagnose it quietly.
            if (isSms && !smsSenderVerified) return
            runCatching { NativeProcessingRecovery.mark(this) }
            NotificationWork.notice(this, "알림을 확인해 주세요", "답변 알림을 저장하거나 확인을 예약하지 못했어요. 앱을 열어 확인해 주세요.")
            Log.w("SafetyReportNS", "notification processing could not be scheduled")
        }
    }
}
