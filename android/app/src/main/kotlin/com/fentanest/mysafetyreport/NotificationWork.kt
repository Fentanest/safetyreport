package com.fentanest.mysafetyreport

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.TimeUnit
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** What a write of the processing identity asks of [NotificationWork] (see [NotificationWork.identitySchedule]). */
enum class NotificationIdentitySchedule { NONE, KEEP, FRESH }

/** OS-owned lifetime: works without an Activity, retries after process death/network loss. */
class NotificationWork(context: Context, params: WorkerParameters) : ListenableWorker(context, params) {
    companion object {
        private const val CHANNEL = "notification_processing"
        private const val NOTICE_ID = 7302
        private val active = AtomicBoolean(false)
        // Set when a new binding replaced a running worker: the next worker waits for its teardown instead of retrying.
        private val superseded = AtomicBoolean(false)
        // The identity the running worker is committing itself (notificationWorkCommitIdentity), cleared when it ends.
        private val ownIdentity = AtomicReference<String?>(null)
        private const val UNIQUE = "notification-processing"
        private val scheduler = Executors.newSingleThreadExecutor()
        fun isActive(): Boolean = active.get()

        /** True when [raw] is the identity the running worker just wrote itself, not an outside change. */
        fun isOwnCommit(raw: String?): Boolean = raw != null && active.get() && raw == ownIdentity.get()

        /**
         * The processing identity is rewritten after every successful community check (its `last_success_at`
         * changes) — by the app, the community workers and this worker. Only a changed binding — a new queue
         * owner, or a new execution binding of the same queue (renewed login, grant, writer, policy, access
         * revision: [ClientGateGuard.configStamp], which leaves the last success time out) — may cut a waiting
         * retry short ([FRESH]). A refresh that only moved the last success time only makes sure some work
         * exists ([KEEP]): a failed worker keeps its backoff. Before (fold 2026-11-09), every refresh replaced the
         * waiting retry, so worker → community upload wake → community check → worker ran every few seconds all
         * night, each run with its own Flutter engine. [NONE] / [KEEP] / [FRESH] are
         * [NotificationIdentitySchedule] values.
         *
         * [FRESH] goes to [scheduleReplace], also while a worker runs: that run was bound to the old identity, so its
         * result is void, and appending the new run behind it left the new run BLOCKED for the old run's whole retry
         * wait (review notifbackoff-75526eb3). A binding the running worker commits itself ([ownCommit]) is not an
         * outside change: that worker already carries it, so nothing is scheduled.
         */
        fun identitySchedule(changedBinding: Boolean, active: Boolean, hasPending: Boolean, ownCommit: Boolean = false): NotificationIdentitySchedule = when {
            !hasPending -> NotificationIdentitySchedule.NONE
            changedBinding && !ownCommit -> NotificationIdentitySchedule.FRESH
            active -> NotificationIdentitySchedule.NONE
            else -> NotificationIdentitySchedule.KEEP
        }

        /**
         * 새 답변 알림 도착(2026-10-12 redroid 실측): KEEP 만 쓰면 앞선 실패의 지수 대기(최대 5시간) 중인 작업에
         * 새 알림이 묶여 그만큼 늦게 처리된다. 대기 중(ENQUEUED)이면 REPLACE 로 바로 다시 예약하고, 실행 중이면
         * APPEND_OR_REPLACE 로 끝난 직후 한 번 더 돌게 한다(실행 중 작업이 새 항목을 못 봤을 수 있으므로).
         */
        fun scheduleFresh(context: Context) {
            val app = context.applicationContext
            val manager = WorkManager.getInstance(app)
            val infos = manager.getWorkInfosForUniqueWork(UNIQUE)
            infos.addListener({
                val running = runCatching { infos.get().any { it.state == WorkInfo.State.RUNNING } }.getOrDefault(false)
                runCatching {
                    manager.enqueueUniqueWork(UNIQUE,
                        if (running) ExistingWorkPolicy.APPEND_OR_REPLACE else ExistingWorkPolicy.REPLACE, oneTime().build())
                    schedule(app)
                }.onFailure {
                    runCatching { NativeProcessingRecovery.mark(app) }
                    notice(app, "알림을 확인해 주세요", "답변 알림 확인을 예약하지 못했어요. 앱을 열어 확인해 주세요.")
                }
            }, scheduler)
        }

        /**
         * A new execution binding from outside the running worker (renewed login, new queue owner, grant, writer,
         * revision). REPLACE cancels a running obsolete worker — WorkManager stops it, [onStopped] destroys its engine
         * and releases its claims only after the isolate is gone, unfinished items stay unacknowledged — and enqueues
         * the new run on its own, never as a dependent of the old run's retry. The new run waits for that teardown
         * ([superseded]) instead of taking a retry wait.
         */
        fun scheduleReplace(context: Context) {
            val app = context.applicationContext
            if (active.get()) superseded.set(true)
            runCatching {
                WorkManager.getInstance(app).enqueueUniqueWork(UNIQUE, ExistingWorkPolicy.REPLACE, oneTime().build())
                schedule(app)
            }.onFailure {
                runCatching { NativeProcessingRecovery.mark(app) }
                notice(app, "알림을 확인해 주세요", "답변 알림 확인을 예약하지 못했어요. 앱을 열어 확인해 주세요.")
            }
        }

        /**
         * Client 인증 확인 갱신(WsService, 2026-10-17). [schedule] 의 KEEP 은 앞선 실패의 지수 대기(최대 5시간) 중인 작업에
         * 묶여 그동안 WebSocket 이 '인증 확인 후 서버에 다시 연결합니다' 에서 멈춘다. [scheduleFresh] 와 같은 규칙으로 바로 예약한다.
         * 호출 빈도는 WsService 가 제한한다.
         */
        fun scheduleGateRenewal(context: Context) {
            context.getSharedPreferences("NotificationWork", Context.MODE_PRIVATE)
                .edit().putBoolean("renew_gate", true).commit()
            scheduleFresh(context)
        }

        private fun oneTime(): OneTimeWorkRequest.Builder {
            val constraints = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()
            val request = OneTimeWorkRequest.Builder(NotificationWork::class.java)
                .setConstraints(constraints).setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
            // Pre-S expedited jobs need an FGS. Use regular jobs there instead.
            if (Build.VERSION.SDK_INT >= 31) request.setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
            return request
        }

        fun schedule(context: Context, renewGate: Boolean = false) {
            if (renewGate) context.getSharedPreferences("NotificationWork", Context.MODE_PRIVATE)
                .edit().putBoolean("renew_gate", true).commit()
            val constraints = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()
            val manager = WorkManager.getInstance(context)
            manager.enqueueUniqueWork(UNIQUE, ExistingWorkPolicy.KEEP, oneTime().build())
            // Also covers the KEEP/worker-finish race and a crash between inbox persistence and enqueue.
            manager.enqueueUniquePeriodicWork("notification-processing-recovery", ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequest.Builder(NotificationWork::class.java, 15, TimeUnit.MINUTES)
                    .setConstraints(constraints).build())
        }
        fun clearLegacyNotice(context: Context) {
            runCatching { (context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager)
                .cancel("notification-work", NOTICE_ID) }
        }

        fun notice(context: Context, title: String, body: String): Boolean =
            runCatching {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel(CHANNEL, "답변 알림 확인", NotificationManager.IMPORTANCE_DEFAULT))
                val intent = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
                    putExtra("nav_tab", 6)
                }
                val builder = NativeNotifications.builder(context, CHANNEL).setSmallIcon(R.drawable.ic_stat_logo)
                    .setContentTitle(title).setContentText(body).setAutoCancel(true).setOnlyAlertOnce(true)
                if (intent != null) builder.setContentIntent(PendingIntent.getActivity(context, NOTICE_ID, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
                nm.notify("notification-work", NOTICE_ID, builder.build())
            }.isSuccess
    }
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private var engine: FlutterEngine? = null
    private var completion: CallbackToFutureAdapter.Completer<Result>? = null
    private val finished = AtomicBoolean(false)
    private var admitted = false
    private var hadPending = false
    private val owners = mutableSetOf<String>()
    private val prefs get() = applicationContext.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
    private var stamp = ""
    private var baseStamp = ""
    private var completionReason = "retry"
    private val timeout = Runnable { completionReason = "timeout"; finish(false) }

    override fun startWork(): ListenableFuture<Result> = CallbackToFutureAdapter.getFuture { callback ->
        completion = callback
        val since = android.os.SystemClock.elapsedRealtime()
        main.post { admit(since) {
            try {
                clearLegacyNotice(applicationContext)
                baseStamp = ClientGateGuard.baseStamp(prefs)
                stamp = ClientGateGuard.configStamp(prefs)
                val prefix = if (prefs.getString("flutter.appMode", "server") == "standalone") PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
                val renew = prefix == PrefsInbox.ENQUEUE && ClientGateGuard.canRenew(prefs) &&
                    applicationContext.getSharedPreferences("NotificationWork", Context.MODE_PRIVATE).getBoolean("renew_gate", false)
                val inbox = ProcessingInboxStore.get(applicationContext)
                hadPending = inbox.hasPending(prefs, prefix) ||
                    (ClientGateGuard.ownerScope(prefs).isBlank() && inbox.hasAnyPending(prefix)) ||
                    (prefix == PrefsInbox.QUEUE && inbox.unverifiedLegacyCount(prefs) > 0)
                if (!renew && !hadPending) {
                    finish(true); return@admit
                }
                main.postDelayed(timeout, 8 * 60_000L)
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationCompleteAsync(applicationContext, null, main) {
                    if (finished.get()) return@ensureInitializationCompleteAsync
                    try {
                        val flutter = FlutterEngine(applicationContext)
                        engine = flutter
                        val channel = MethodChannel(flutter.dartExecutor.binaryMessenger, "com.fentanest.mysafetyreport/permissions")
                        channel.setMethodCallHandler { call, result ->
                            if (call.method == "notificationWorkFinish") {
                                val reason = call.argument<String>("reason")
                                completionReason = if (reason in setOf("bootstrap_failed", "blocked", "grace_expired", "drained", "retry", "needs_foreground", "official_login_required", "scope_changed")) reason!! else "retry"
                                result.success(null)
                                finish(call.argument<Boolean>("success") == true && stamp == ClientGateGuard.configStamp(prefs))
                                return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkCommitIdentity") {
                                val raw = call.argument<String>("identity") ?: ""
                                val identity = runCatching { org.json.JSONObject(raw) }.getOrNull()
                                val unclaimed = synchronized(owners) { owners.isEmpty() }
                                val generation = (prefs.all["flutter.native_config_generation"] as? Number)?.toLong() ?: 0L
                                if (finished.get() || baseStamp != ClientGateGuard.baseStamp(prefs) || !unclaimed ||
                                    identity?.optInt("version") != 1 || identity.optString("owner").isBlank() ||
                                    identity.optString("queue_owner").isBlank() ||
                                    !(identity.optString("queue_owner") == identity.optString("owner") || identity.optString("queue_owner").startsWith(identity.optString("owner") + ":")) ||
                                    identity.optString("access_revision", "0") != prefs.getString("flutter.community_access_revision_v1", "0") || identity.optLong("native_generation", -1L) != generation) {
                                    result.error("SCOPE_CHANGED", "계정 또는 신고 자료가 바뀌었어요.", null)
                                } else if (run { ownIdentity.set(raw); !prefs.edit().putString(ClientGateGuard.PROCESSING_IDENTITY, raw).commit() }) {
                                    ownIdentity.set(null)
                                    result.error("CACHE_WRITE_FAILED", "확인한 내용을 저장하지 못했어요.", null)
                                } else {
                                    stamp = ClientGateGuard.configStamp(prefs)
                                    result.success(stamp)
                                }
                                return@setMethodCallHandler
                            }
                            if (finished.get() || stamp != ClientGateGuard.configStamp(prefs)) {
                                result.error("SCOPE_CHANGED", "설정 또는 계정이 변경되었습니다.", null)
                                return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkCommitGateCache") {
                                val raw = call.argument<String>("cache") ?: ""
                                val cache = runCatching { org.json.JSONObject(raw) }.getOrNull()
                                if (cache?.optString("state") != "ok" || cache.optString("owner") != ClientGateGuard.authenticatedOwner(prefs)) {
                                    result.error("SCOPE_CHANGED", "인증 범위가 변경되었습니다.", null)
                                } else if (!prefs.edit().putString("flutter.community_gate_cache_v1", raw).commit()) {
                                    result.error("CACHE_WRITE_FAILED", "인증 확인을 저장하지 못했습니다.", null)
                                } else { result.success(null) }
                                return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkUnverifiedCount") {
                                result.success(ProcessingInboxStore.get(applicationContext).unverifiedLegacyCount(prefs))
                                return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkPendingCount") {
                                val prefix = if (prefs.getString("flutter.appMode", "server") == "standalone") PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
                                result.success(if (ClientGateGuard.ownerScope(prefs).isBlank()) null else ProcessingInboxStore.get(applicationContext).pendingCount(prefs, prefix))
                                return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkPending") {
                                val prefix = if (prefs.getString("flutter.appMode", "server") == "standalone") PrefsInbox.QUEUE else PrefsInbox.ENQUEUE
                                result.success(ProcessingInboxStore.get(applicationContext).hasPending(prefs, prefix)); return@setMethodCallHandler
                            }
                            if (call.method == "notificationWorkScope") {
                                result.success(stamp); return@setMethodCallHandler
                            }
                            if (call.method == "showNotification") {
                                try { showResult(call); result.success(null) }
                                catch (_: Exception) { result.error("NOTIFICATION_FAILED", "결과 알림을 표시하지 못했습니다.", null) }
                                return@setMethodCallHandler
                            }
                            io.execute {
                                try {
                                    check(!finished.get() && stamp == ClientGateGuard.configStamp(prefs))
                                    val inbox = ProcessingInboxStore.get(applicationContext)
                                    val value: Any? = when (call.method) {
                                        "processingInboxPut" -> {
                                            val prefix = "flutter." + (call.argument<String>("prefix") ?: "")
                                            inbox.put(prefix, call.argument<String>("value") ?: error("missing value"), scope = inbox.scope(prefs, prefix))
                                        }
                                        "processingInboxRead" -> {
                                            check(!NativeProcessingRecovery.required(applicationContext))
                                            val owner = call.argument<String>("owner") ?: error("missing owner")
                                            synchronized(owners) { owners.add(owner) }
                                            inbox.read(prefs, "flutter." + (call.argument<String>("prefix") ?: ""), call.argument<List<String>>("mirrors") ?: emptyList(), owner, call.argument<List<String>>("prefer") ?: emptyList())
                                        }
                                        "processingInboxAck" -> {
                                            val keys = (call.argument<List<String>>("keys") ?: emptyList()).map { "flutter.$it" }
                                            inbox.acknowledge(keys, call.argument<String>("owner") ?: error("missing owner"))
                                            val count = keys.count { it.startsWith(PrefsInbox.ENQUEUE) }
                                            if (count > 0) prefs.edit()
                                                .putInt("flutter.auto_enqueue_count", prefs.getInt("flutter.auto_enqueue_count", 0) + count)
                                                .putLong("flutter.auto_enqueue_last_at", System.currentTimeMillis()).commit()
                                            true
                                        }
                                        else -> null
                                    }
                                    main.post { if (value == null) result.notImplemented() else result.success(value) }
                                } catch (_: Exception) {
                                    main.post { result.error("PROCESSING_INBOX_FAILED", "처리 대기를 확인하지 못했습니다.", null) }
                                }
                            }
                        }
                        flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "notificationBackgroundMain"))
                    } catch (_: Exception) { completionReason = "bootstrap_failed"; finish(false) }
                }
            } catch (_: Exception) { completionReason = "bootstrap_failed"; finish(false) }
        } }
        "notification-processing"
    }

    /**
     * One worker at a time. A worker that finds another one active normally retries later. When that other worker
     * was replaced by a new binding ([scheduleReplace]) it is only tearing down (engine, claims), so this run waits
     * for it — up to a minute — instead of taking a retry wait it did not earn.
     */
    private fun admit(since: Long, start: () -> Unit) {
        if (finished.get()) return
        admitted = active.compareAndSet(false, true)
        if (admitted) { superseded.set(false); start(); return }
        if (superseded.get() && android.os.SystemClock.elapsedRealtime() - since < 60_000L) {
            main.postDelayed({ admit(since, start) }, 200L)
            return
        }
        finish(false)
    }

    private fun showResult(call: io.flutter.plugin.common.MethodCall) {
        if ((call.argument<String>("event_type") ?: "").startsWith("user_action_")) {
            NativeUserAction.publish(applicationContext, org.json.JSONObject(call.arguments as Map<*, *>))
            return
        }
        val context = applicationContext
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = "app_push_v2"
        if (Build.VERSION.SDK_INT >= 26) nm.createNotificationChannel(NotificationChannel(channel, "앱 알림", NotificationManager.IMPORTANCE_HIGH))
        val eventId = java.util.UUID.randomUUID().toString()
        val intent = context.packageManager.getLaunchIntentForPackage(context.packageName)?.apply {
            data = android.net.Uri.parse("mysafetyreport://notification/app/$eventId")
            call.argument<Int>("nav_tab")?.let { putExtra("nav_tab", it) }
            call.argument<Int>("nav_subtab")?.let { putExtra("nav_subtab", it) }
            call.argument<String>("event_type")?.let { putExtra("nav_event_type", it) }
            call.argument<String>("payload_json")?.let { putExtra("nav_payload_json", it) }
        }
        val body = call.argument<String>("body") ?: ""
        val builder = NativeNotifications.builder(context, channel)
            .setSmallIcon(R.drawable.ic_stat_logo).setContentTitle(call.argument<String>("title") ?: "동기화")
            .setContentText(body).setStyle(android.app.Notification.BigTextStyle().bigText(body)).setAutoCancel(true)
        if (intent != null) builder.setContentIntent(PendingIntent.getActivity(context, 0, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        val changeTag = NativeNotifications.changeTag(call.argument<String>("payload_json"))
        if (changeTag != null) nm.notify(changeTag, NativeNotifications.CHANGE_NOTIF_ID, builder.build())
        else nm.notify("notification-result-$eventId", 0, builder.build())
    }

    private fun finish(success: Boolean) {
        if (!finished.compareAndSet(false, true)) return
        val outcome = if (success && completionReason == "retry") { if (hadPending) "drained" else "no_pending" } else completionReason
        android.util.Log.i("SR_U2", org.json.JSONObject(mapOf("v" to 1, "event" to "notification_worker", "reason" to outcome,
            "success" to success, "pid" to android.os.Process.myPid())).toString())
        main.removeCallbacks(timeout)
        engine?.destroy()
        engine = null
        // Release claims only after the isolate is gone; OS stop never ACKs unfinished work.
        io.execute {
            runCatching {
                val inbox = ProcessingInboxStore.get(applicationContext)
                synchronized(owners) { owners.forEach { inbox.release(it) } }
            }
            main.post {
                // A retry is not a user action. Dart records explicit actions
                // through UserActionNotifier; unfinished claims are never ACKed.
                if (success) applicationContext.getSharedPreferences("NotificationWork", Context.MODE_PRIVATE)
                    .edit().remove("renew_gate").commit()
                if (admitted) { ownIdentity.set(null); active.set(false) }
                completion?.set(if (success) Result.success() else Result.retry())
                io.shutdown()
            }
        }
    }
    override fun onStopped() { main.post { completionReason = "stopped"; finish(false) } }
}
