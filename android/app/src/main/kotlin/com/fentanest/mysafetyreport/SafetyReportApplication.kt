package com.fentanest.mysafetyreport

import android.app.Application
import android.content.Context
import android.content.SharedPreferences

/** One native publication point for user actions requested by any Flutter engine. */
open class SafetyReportApplication : Application() {

    companion object {
        private const val PREFS_NAME = "FlutterSharedPreferences"
        /** Dart `UserActionNotifier.prefsAlert`(사용자 조치 알림, WorkManager 엔진에서 쓴다)와 같은 키. */
        const val PREF_USER_ACTION_ALERT = "flutter.user_action_alert"
    }

    // Keep the publication listener strongly referenced across Flutter engines.
    private var processingScope: String? = null
    // The execution binding (login identity, connection/grant/writer/policy, access revision) without the
    // last success time: a renewed login keeps the queue owner but changes this (review notifbackoff P2).
    private var processingStamp: String? = null

    // 사용자 조치 알림(CLIENT-RULES 8절). WorkManager 백그라운드 엔진에는 MainActivity 의 showNotification 채널이 없어서
    // Dart 가 이 키에 `{"title","body","nav_tab","event_type","at"}` 를 쓰면 여기서 앱 알림과 같은 모양으로 띄운다.
    private val userActionListener =
        SharedPreferences.OnSharedPreferenceChangeListener { prefs, key ->
            if (key == ClientGateGuard.PROCESSING_IDENTITY) {
                runCatching {
                    val next = ClientGateGuard.ownerScope(prefs)
                    val nextStamp = ClientGateGuard.configStamp(prefs)
                    val changedBinding = next != processingScope || nextStamp != processingStamp
                    processingScope = next
                    processingStamp = nextStamp
                    val prefix = if (prefs.getString("flutter.appMode", "server") == "standalone") PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
                    // A running worker's own successful renewal must not append another worker after every
                    // ordinary API failure, and a refresh that only moved the last success time must not cut a
                    // failed worker's backoff short (fold 2026-11-09: worker ↔ community check every few seconds
                    // all night). A new queue owner or a new execution binding (renewed login, grant, writer,
                    // revision) still runs at once, on its own: a running worker bound to the old identity is
                    // replaced, not waited for (review notifbackoff-75526eb3). The running worker committing a new
                    // identity itself is not an outside change.
                    val pending = ProcessingInboxStore.get(this).hasAnyPending(prefix)
                    val own = NotificationWork.isOwnCommit(prefs.getString(ClientGateGuard.PROCESSING_IDENTITY, null))
                    when (NotificationWork.identitySchedule(changedBinding, NotificationWork.isActive(), pending, own)) {
                        NotificationIdentitySchedule.FRESH -> NotificationWork.scheduleReplace(this)
                        NotificationIdentitySchedule.KEEP -> NotificationWork.schedule(this)
                        NotificationIdentitySchedule.NONE -> Unit
                    }
                }
            }
            if (key != PREF_USER_ACTION_ALERT) return@OnSharedPreferenceChangeListener
            val raw = prefs.getString(key, null) ?: return@OnSharedPreferenceChangeListener
            runCatching { showUserActionNotification(org.json.JSONObject(raw)) }
        }

    override fun onCreate() {
        super.onCreate()
        NotificationWork.clearLegacyNotice(this)
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE).let {
            processingScope = ClientGateGuard.ownerScope(it)
            processingStamp = ClientGateGuard.configStamp(it)
        }
        runCatching { NotificationWork.schedule(this) }
        @Suppress("DEPRECATION")
        val info = packageManager.getPackageInfo(packageName, 0)
        val code = if (android.os.Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
        ServerContract.productVersion = "${info.versionName}+$code"
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .registerOnSharedPreferenceChangeListener(userActionListener)
    }

    private fun showUserActionNotification(alert: org.json.JSONObject) {
        NativeUserAction.publish(this, alert)
    }

}
