package com.fentanest.mysafetyreport

import android.app.NotificationManager
import android.content.Context
import android.content.SharedPreferences
import android.os.Build

/** 옛 Client 모드가 남긴 알림을 앱을 열 때 한 번 지운다(Standalone 으로 바뀐 설치). */
object LegacyClientCleanup {
    private const val PREFS_NAME = "FlutterSharedPreferences"
    private const val PREF_APP_MODE = "flutter.appMode"
    private const val PREF_BASE_URL = "flutter.baseUrl"
    internal const val LEGACY_WS_FOREGROUND_NOTIF_ID = 1001
    internal const val LEGACY_WS_BULK_CHANGE_NOTIF_ID = 7_000_001
    internal const val LEGACY_WS_PUSH_TAG = "ws-push"
    internal const val LEGACY_WS_SERVICE_CHANNEL = "ws_service"
    internal const val LEGACY_WS_PUSH_CHANNEL = "ws_push_v2"

    /** 서버 모드로 저장돼 있거나 서버 주소가 남아 있으면 옛 Client 설치다. 키가 없으면 새 설치로 본다. */
    fun shouldCleanup(prefs: SharedPreferences): Boolean =
        prefs.getString(PREF_APP_MODE, null) == "server" ||
            !prefs.getString(PREF_BASE_URL, null).isNullOrBlank()

    fun cleanupIfNeeded(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        if (!shouldCleanup(prefs)) return false
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancel(LEGACY_WS_FOREGROUND_NOTIF_ID)
        nm.cancel(LEGACY_WS_PUSH_TAG, LEGACY_WS_BULK_CHANGE_NOTIF_ID)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            nm.activeNotifications
                .filter { it.tag == LEGACY_WS_PUSH_TAG }
                .forEach { nm.cancel(it.tag, it.id) }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            nm.deleteNotificationChannel(LEGACY_WS_SERVICE_CHANNEL)
            nm.deleteNotificationChannel(LEGACY_WS_PUSH_CHANNEL)
        }
        return true
    }
}
