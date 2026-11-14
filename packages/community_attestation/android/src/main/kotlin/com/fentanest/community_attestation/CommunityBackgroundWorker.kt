package com.fentanest.community_attestation

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Fixed entrypoint shared by status, upload, login-check and old task-name dispatch. */
class CommunityBackgroundWorker(context: Context, params: WorkerParameters) : ListenableWorker(context, params) {
    private val main = Handler(Looper.getMainLooper())
    private val finished = AtomicBoolean(false)
    private var engine: FlutterEngine? = null
    companion object {
        const val CONTROL = "com.fentanest.mysafetyreport/community_work"
        const val DIAGNOSTICS_TASK = "community-diagnostics-v1"
        private val diagnosticsIntervalMs = TimeUnit.MINUTES.toMillis(15)
        private val diagnosticsIo = Executors.newSingleThreadExecutor()
        private const val legacyDiagnosticsRetry = "community-diagnostics-retry-v1"
        const val STATUS_TASK = "community-status-check-v3"
        private const val PREFS = "community_native_work"
        internal fun diagnosticsRemaining(last: Long, now: Long): Long =
            if(last > 0 && now >= last) (diagnosticsIntervalMs - (now-last)).coerceAtLeast(0) else 0

        private fun retireLegacyDiagnosticsRetry(context: Context) {
            val prefs=context.getSharedPreferences(PREFS,Context.MODE_PRIVATE)
            synchronized(CommunityBackgroundWorker::class.java) {
                if(prefs.getBoolean("diagnostics_retry_chain_retired_v2",false))return
                // Old Dart `update` mapped to APPEND_OR_REPLACE. SUCCESS unblocks
                // the next persisted one-minute child, even without a Dart engine.
                WorkManager.getInstance(context).cancelUniqueWork(legacyDiagnosticsRetry).result.get()
                check(prefs.edit().putBoolean("diagnostics_retry_chain_retired_v2",true).commit())
            }
        }

        /** Runs on the diagnostics executor, never the main/WorkManager executor. */
        internal fun admitDiagnostics(context: Context, now: Long = System.currentTimeMillis()): Boolean {
            val prefs=context.getSharedPreferences(PREFS,Context.MODE_PRIVATE)
            val (last,remaining)=synchronized(CommunityBackgroundWorker::class.java) {
                val last=prefs.getLong("diagnostics_last_engine",0)
                val wait=diagnosticsRemaining(last,now)
                if(wait==0L) check(prefs.edit().putLong("diagnostics_last_engine",now).commit())
                last to wait
            }
            if(remaining==0L)return true
            // A deadline-specific name coalesces overlapping old one-offs and
            // periodic work, including when the caller is itself a retry Worker.
            val request=OneTimeWorkRequest.Builder(CommunityBackgroundWorker::class.java)
                .setInputData(Data.Builder().putString("task",DIAGNOSTICS_TASK).build())
                .addTag("community-task:$DIAGNOSTICS_TASK")
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setInitialDelay(remaining,TimeUnit.MILLISECONDS).build()
            WorkManager.getInstance(context).enqueueUniqueWork("community-diagnostics-next-v2:$last",ExistingWorkPolicy.KEEP,request).result.get()
            // Persist the replacement before cancelling the old chain. Diagnostic
            // payloads live in their own durable queue and are never deleted here.
            retireLegacyDiagnosticsRetry(context)
            return false
        }
        fun record(context: Context, task: String, run: String, outcome: String) {
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("last:$task", JSONObject()
                .put("task",task).put("run_id",run).put("outcome",outcome).put("at_ms",System.currentTimeMillis()).toString()).commit()
        }
        fun status(context:Context):Map<String,Any?> {
            val rows=context.applicationContext.getSharedPreferences(PREFS,Context.MODE_PRIVATE).all.filter {it.key.startsWith("last:")&&!it.key.contains("diagnostics")}.values.mapNotNull {runCatching {JSONObject(it as String)}.getOrNull()}
            val latest=rows.maxByOrNull {it.optLong("at_ms")}
            val next=runCatching {WorkManager.getInstance(context).getWorkInfosByTag(CommunityBackgroundWorker::class.java.name).get().filter {!it.state.isFinished&&it.nextScheduleTimeMillis<Long.MAX_VALUE}.minOfOrNull {it.nextScheduleTimeMillis}}.getOrNull()
            return mapOf("last_at_ms" to latest?.optLong("at_ms"),"last_outcome" to latest?.optString("outcome"),"next_at_ms" to next)
        }
        fun schedule(context: Context, unique: String, task: String, frequency: Long?, delay: Long, policy: String, batteryNotLow: Boolean): Map<String, Any> {
            require(task != "community-campaign-wake" && !unique.startsWith("ccw:")) { "campaign_control_required" }
            require(Regex("^[a-zA-Z0-9_.:-]{1,100}$").matches(unique) && Regex("^[a-zA-Z0-9_.:-]{1,100}$").matches(task))
            require(delay >= 0 && (frequency == null || frequency >= TimeUnit.MINUTES.toMillis(15)))
            val manager = WorkManager.getInstance(context)
            val prefs = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val constraints = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).setRequiresBatteryNotLow(batteryNotLow).build()
            // A log completion can request delivery often; KEEP coalesces them
            // and the same 15-minute floor as periodic delivery prevents engine churn.
            val remaining=diagnosticsRemaining(prefs.getLong("diagnostics_last_engine",0),System.currentTimeMillis())
            val effectiveDelay = if(task==DIAGNOSTICS_TASK) maxOf(delay,if(remaining>0)remaining else diagnosticsIntervalMs) else delay
            val input = Data.Builder().putString("task",task).build()
            try {
                if (frequency != null) {
                    val request = PeriodicWorkRequest.Builder(CommunityBackgroundWorker::class.java, frequency, TimeUnit.MILLISECONDS)
                        .setInputData(input).addTag("community-task:$task").setConstraints(constraints).setInitialDelay(effectiveDelay,TimeUnit.MILLISECONDS).build()
                    // First registration upgrades an old plugin Worker in place; later calls preserve cadence.
                    val definition="fixed-entry-v1|$task|$frequency|$delay|$batteryNotLow"
                    manager.enqueueUniquePeriodicWork(unique, if(prefs.getString("definition:$unique",null)!=definition) ExistingPeriodicWorkPolicy.UPDATE else ExistingPeriodicWorkPolicy.KEEP, request).result.get()
                    check(prefs.edit().putString("definition:$unique",definition).commit())
                } else {
                    val requested = if(task==DIAGNOSTICS_TASK) ExistingWorkPolicy.KEEP else when(policy) { "replace" -> ExistingWorkPolicy.REPLACE; "append" -> ExistingWorkPolicy.APPEND; "appendOrReplace", "update" -> ExistingWorkPolicy.APPEND_OR_REPLACE; else -> ExistingWorkPolicy.KEEP }
                    val request = OneTimeWorkRequest.Builder(CommunityBackgroundWorker::class.java).setInputData(input).addTag("community-task:$task").setConstraints(constraints)
                        .setInitialDelay(effectiveDelay,TimeUnit.MILLISECONDS).setBackoffCriteria(BackoffPolicy.EXPONENTIAL,30,TimeUnit.SECONDS).build()
                    manager.enqueueUniqueWork(unique, if(prefs.getInt("schema:$unique",0)<1 && requested==ExistingWorkPolicy.KEEP) ExistingWorkPolicy.REPLACE else requested, request).result.get()
                }
                val infos = manager.getWorkInfosForUniqueWork(unique).get()
                check(infos.isNotEmpty() && (frequency==null || infos.any { !it.state.isFinished })) { "schedule_not_confirmed" }
                check(prefs.edit().putInt("schema:$unique",1).commit())
                if(task==DIAGNOSTICS_TASK && unique!=legacyDiagnosticsRetry) retireLegacyDiagnosticsRetry(context)
                return mapOf("registered" to true, "states" to infos.map { it.state.name })
            } catch(e:Exception) { record(context,task,"registration","schedule_registration_failed"); throw e }
        }
    }
    override fun startWork(): ListenableFuture<Result> = CallbackToFutureAdapter.getFuture { completion ->
        val task = inputData.getString("task") ?: "unknown"
        if(task=="community-campaign-wake") {
            CampaignControl.io.execute {
                try {completion.set(if(CampaignControl.legacyWake(applicationContext))Result.success() else Result.retry())}
                catch(e:Exception) {
                    record(applicationContext,task,id.toString(),"control_"+((e as? ControlError)?.code ?: "Fault"))
                    completion.set(Result.retry())
                }
            }
            return@getFuture "legacy-campaign-rejected"
        }
        fun launchEngine() {
            fun finish(outcome: String) {
                if(!finished.compareAndSet(false,true))return
                record(applicationContext,task,id.toString(),outcome)
                main.post {
                    engine?.destroy();engine=null
                    completion.set(when(outcome) {
                        "bootstrap_failed", "bootstrap_required" -> Result.retry()
                        "unknown_task" -> Result.failure()
                        else -> Result.success(Data.Builder().putString("outcome",outcome).build())
                    })
                }
            }
            record(applicationContext,task,id.toString(),"started")
            main.post {
                try {
                    val loader=FlutterInjector.instance().flutterLoader()
                    loader.startInitialization(applicationContext);loader.ensureInitializationComplete(applicationContext,null)
                    if(isStopped){finish("interrupted");return@post}
                    val flutter=FlutterEngine(applicationContext);engine=flutter
                    MethodChannel(flutter.dartExecutor.binaryMessenger,CONTROL).setMethodCallHandler { call,reply ->
                        when(call.method) {
                            "ready" -> reply.success(mapOf("task" to task,"run_id" to id.toString()))
                            "finish" -> {
                                val outcome=call.argument<String>("outcome") ?: "bootstrap_failed"
                                if(outcome !in setOf("executed","deferred","not_eligible","bootstrap_required","unknown_task","bootstrap_failed")) { reply.error("invalid_result","invalid_result",null) }
                                else { reply.success(null);finish(outcome) }
                            }
                            else -> reply.notImplemented()
                        }
                    }
                    flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(),"communityBackgroundMain"))
                    main.postDelayed({finish("bootstrap_failed")}, 8*60*1000L)
                } catch(_:Exception) { finish("bootstrap_failed") }
            }
        }
        if(task==DIAGNOSTICS_TASK) diagnosticsIo.execute {
            try {
                if(admitDiagnostics(applicationContext)) launchEngine()
                else completion.set(Result.success())
            } catch(_:Exception) { completion.set(Result.retry()) }
        } else launchEngine()
        "community-fixed-entrypoint"
    }
    override fun onStopped() {
        finished.set(true)
        record(applicationContext,inputData.getString("task") ?: "unknown",id.toString(),"interrupted")
        main.post {engine?.destroy();engine=null}
        super.onStopped()
    }
}

/** Receives only the system package-replaced broadcast, never arbitrary task input. */
class CommunityPackageUpdatedReceiver : BroadcastReceiver() {
    companion object { private val io=Executors.newSingleThreadExecutor() }
    override fun onReceive(context: Context, intent: Intent) {
        if(intent.action != Intent.ACTION_MY_PACKAGE_REPLACED || context.packageName.endsWith(".v3spike"))return
        val pending=goAsync()
        io.execute {
            try {
                CommunityBackgroundWorker.schedule(context,CommunityBackgroundWorker.STATUS_TASK,CommunityBackgroundWorker.STATUS_TASK,TimeUnit.MINUTES.toMillis(15),0,"keep",false)
                CommunityBackgroundWorker.schedule(context,"community-status-bootstrap-v3",CommunityBackgroundWorker.STATUS_TASK,null,0,"replace",false)
            } catch(_:Exception) { CommunityBackgroundWorker.record(context,"bootstrap","package_update","bootstrap_failed") }
            finally {pending.finish()}
        }
    }
}
