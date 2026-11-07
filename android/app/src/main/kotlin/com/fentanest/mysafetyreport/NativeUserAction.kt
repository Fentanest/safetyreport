package com.fentanest.mysafetyreport

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import org.json.JSONObject
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** One durable publication claim for all Flutter engines in this app process. */
object NativeUserAction {
    private val reasons = setOf("writer_superseded", "official_login_required", "optimize_blocked_background",
        "stale_holds", "update_required", "community_check_required", "community_login_required",
        "community_consent_required", "community_account_blocked")

    @Synchronized fun publish(context: Context, alert: JSONObject, now: Long = System.currentTimeMillis()): Boolean {
        val event = alert.optString("event_type")
        val reason = event.removePrefix("user_action_")
        if (reason !in reasons || event != "user_action_$reason") return false
        val app = context.applicationContext
        val flutter = app.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val scope = ClientGateGuard.ownerScope(flutter)
        if (alert.has("scope") && alert.optString("scope") != scope) return false
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val id = 7400 + (event.hashCode() and 0xff)
        if (reason == "official_login_required") nm.cancel("auth", 7301)
        if (alert.optBoolean("clear")) { nm.cancel("user_action", id); return true }
        val body = alert.optString("body")
        if (body.isBlank() || !nm.areNotificationsEnabled()) return false
        val day = SimpleDateFormat("yyyy-MM-dd", Locale.ROOT).apply {
            timeZone = TimeZone.getTimeZone("Asia/Seoul")
        }.format(Date(now))
        val claim = java.security.MessageDigest.getInstance("SHA-256")
            .digest("$scope\u0000$reason\u0000$day".toByteArray()).joinToString("") { "%02x".format(it) }
        val receipts = app.getSharedPreferences("UserActionPublication", Context.MODE_PRIVATE)
        if (receipts.contains(claim)) return true
        // Persist BEFORE notify: a second engine or a restart cannot repost it.
        val edit = receipts.edit()
        receipts.all.forEach { (key, value) ->
            if (value is Number && value.toLong() < now - 32L * 86_400_000L) edit.remove(key)
        }
        if (!edit.putLong(claim, now).commit()) return false
        return try {
            val channel = "app_push_v2"
            if (android.os.Build.VERSION.SDK_INT >= 26 && nm.getNotificationChannel(channel) == null) {
                nm.createNotificationChannel(NotificationChannel(channel, "앱 알림", NotificationManager.IMPORTANCE_HIGH))
            }
            val intent = (app.packageManager.getLaunchIntentForPackage(app.packageName) ?: Intent()).apply {
                data = android.net.Uri.parse("mysafetyreport://notification/app/${java.util.UUID.randomUUID()}")
                putExtra("nav_tab", alert.optInt("nav_tab", 0))
                putExtra("nav_event_type", event)
            }
            val pending = PendingIntent.getActivity(app, id, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val notification = NativeNotifications.builder(app, channel)
                .setSmallIcon(R.drawable.ic_stat_logo)
                .setContentTitle(alert.optString("title", "나만의 안전신문고"))
                .setContentText(body).setStyle(Notification.BigTextStyle().bigText(body))
                .setAutoCancel(true).setContentIntent(pending).build()
            nm.notify("user_action", id, notification)
            true
        } catch (_: Exception) {
            receipts.edit().remove(claim).commit()
            false
        }
    }
}
