package com.fentanest.community_attestation

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import androidx.work.impl.WorkManagerImpl
import com.fentanest.app_file_storage.PersonalLoginWork
import com.fentanest.app_file_storage.RecoveryReadStorage
import com.fentanest.app_file_storage.TransferQuarantine
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.Callable
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Fixed entrypoint shared by status, upload, login-check and old task-name dispatch. */
class CommunityBackgroundWorker(context: Context, params: WorkerParameters) : ListenableWorker(context, params) {
    private val main = Handler(Looper.getMainLooper())
    private val workResultSent=AtomicBoolean(false)
    private val engineDestroyed=AtomicBoolean(false)
    private var engine:OwnedWorkerEngine?=null
    private var completionSession:NativeCompletionSession?=null
    private var requestRetirement: (() -> Unit)? = null
    @Volatile private var transferAdmission: TransferQuarantine.WorkerAdmission? = null
    companion object {
        internal var recordObserverForTest:(()->Unit)?=null
        internal var engineFactoryForTest:((Context)->OwnedWorkerEngine)?=null
        internal var admissionExecutorForTest: Executor? = null
        private val admissionIo = Executors.newSingleThreadExecutor()
        internal var nativeTailQueuedForTest: (() -> Unit)? = null
        internal var nativeTailForTest: ((() -> Unit) -> Unit)? = null
        const val CONTROL = "com.fentanest.mysafetyreport/community_work"
        const val DIAGNOSTICS_TASK = "community-diagnostics-v1"
        const val DIAGNOSTICS_TAG = "community-task:$DIAGNOSTICS_TASK"
        private val diagnosticsIntervalMs = TimeUnit.MINUTES.toMillis(15)
        private const val legacyDiagnosticsRetry = "community-diagnostics-retry-v1"
        const val STATUS_TASK = "community-status-check-v3"
        private const val PREFS = "community_native_work"
        private const val UPLOAD_WAKE = "community-upload-wake-v3"
        private val recoveryScheduling = Any()
        private val personalScheduling = Any()
        private val personalInput = Data.Builder().putString("task", PersonalLoginWork.TASK).build()
        private val personalConstraints = Constraints.Builder()
            .setRequiredNetworkType(NetworkType.CONNECTED).setRequiresBatteryNotLow(true).build()

        private fun scheduleRecovery(
            manager: WorkManager, unique: String, request: OneTimeWorkRequest, requesterWorkId: String?
        ) = synchronized(recoveryScheduling) {
            val work = manager.getWorkInfosForUniqueWork(unique).get()
                .filterNot { it.state.isFinished }
            // The upload wake is already running in this engine. Explicit
            // cloud recovery retries still need their persisted successor.
            if (unique == UPLOAD_WAKE && work.any {
                    it.state == WorkInfo.State.RUNNING && it.id.toString() == requesterWorkId
                }) return@synchronized
            val running = work.any { it.state == WorkInfo.State.RUNNING }
            // Keep the existing successor. Moving its deadline on every
            // foreground retry could postpone network-constrained work forever.
            if (work.size == 1 && !running || running && work.size > 1) {
                return@synchronized
            }
            val policy = if (running) ExistingWorkPolicy.APPEND_OR_REPLACE else ExistingWorkPolicy.REPLACE
            manager.enqueueUniqueWork(unique, policy, request).result.get()
            Unit
        }
        /** Cancel this exact task tag, including deadline-specific unique work.
         * Completion acknowledges the WorkManager request, not an original body's actual end. */
        internal fun cancelDiagnostics(context: Context): Map<String,Boolean> {
            WorkManager.getInstance(context).cancelAllWorkByTag(DIAGNOSTICS_TAG).result.get()
            return mapOf("cancelRequested" to true)
        }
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

        /** Called on the original worker serial only after Dart confirms active sharing. */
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
                .addTag(DIAGNOSTICS_TAG)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setInitialDelay(remaining,TimeUnit.MILLISECONDS).build()
            WorkManager.getInstance(context).enqueueUniqueWork("community-diagnostics-next-v2:$last",ExistingWorkPolicy.KEEP,request).result.get()
            // Persist the replacement before cancelling the old chain. Diagnostic
            // payloads live in their own durable queue and are never deleted here.
            retireLegacyDiagnosticsRetry(context)
            return false
        }
        fun record(context: Context, task: String, run: String, outcome: String) {
            recordObserverForTest?.invoke()
            if (task == PersonalLoginWork.TASK) {
                PersonalLoginWork.record(context, run, outcome)
                return
            }
            context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putString("last:$task", JSONObject()
                .put("task",task).put("run_id",run).put("outcome",outcome).put("at_ms",System.currentTimeMillis()).toString()).commit()
        }
        fun status(context:Context):Map<String,Any?> {
            val prefs = PersonalLoginWork.legacyPrefs(RecoveryReadStorage(context))
            val rows = prefs.filterKeys {
                it.startsWith("last:") && !it.contains("diagnostics") && it != PersonalLoginWork.LAST_KEY
            }.values.mapNotNull { runCatching { JSONObject(it as String) }.getOrNull() }
            val legacyLast = (prefs[PersonalLoginWork.LAST_KEY] as? String)?.let {
                runCatching { PersonalLoginWork.parseLast(it) }.getOrNull()
            }
            val personalLast = PersonalLoginWork.read(context).last
            val latest = (rows + listOfNotNull(personalLast?.json(), legacyLast?.json()))
                .maxByOrNull { it.optLong("at_ms") }
            val next=runCatching {WorkManager.getInstance(context).getWorkInfosByTag(CommunityBackgroundWorker::class.java.name).get().filter {!it.state.isFinished&&it.nextScheduleTimeMillis<Long.MAX_VALUE}.minOfOrNull {it.nextScheduleTimeMillis}}.getOrNull()
            return mapOf("last_at_ms" to latest?.optLong("at_ms"),"last_outcome" to latest?.optString("outcome"),"next_at_ms" to next)
        }
        private fun activePersonalDefinitionMatches(manager: WorkManager): Boolean {
            val db = (manager as WorkManagerImpl).workDatabase
            val worker = CommunityBackgroundWorker::class.java.name
            return db.runInTransaction(Callable {
                val active = db.workSpecDao().getWorkSpecIdAndStatesForName(PersonalLoginWork.NAME)
                    .filterNot { it.state.isFinished }
                val id = active.singleOrNull()?.id ?: return@Callable false
                val spec = checkNotNull(db.workSpecDao().getWorkSpec(id))
                db.workNameDao().getNamesForWorkSpecId(id) == listOf(PersonalLoginWork.NAME) &&
                    db.workTagDao().getTagsForWorkSpecId(id).toSet() ==
                        setOf(worker, "community-task:${PersonalLoginWork.TASK}") &&
                    spec.workerClassName == worker && spec.input == personalInput &&
                    spec.intervalDuration == PersonalLoginWork.FREQUENCY &&
                    spec.flexDuration == PersonalLoginWork.FREQUENCY &&
                    spec.initialDelay == PersonalLoginWork.DELAY &&
                    spec.constraints == personalConstraints
            })
        }

        private fun schedulePersonal(context: Context): Map<String, Any> = synchronized(personalScheduling) {
            try {
                val manager = WorkManager.getInstance(context)
                val policy = if (activePersonalDefinitionMatches(manager)) {
                    ExistingPeriodicWorkPolicy.KEEP
                } else {
                    ExistingPeriodicWorkPolicy.UPDATE
                }
                val request = PeriodicWorkRequest.Builder(
                    CommunityBackgroundWorker::class.java, PersonalLoginWork.FREQUENCY, TimeUnit.MILLISECONDS,
                ).setInputData(personalInput).addTag("community-task:${PersonalLoginWork.TASK}")
                    .setConstraints(personalConstraints)
                    .setInitialDelay(PersonalLoginWork.DELAY, TimeUnit.MILLISECONDS).build()
                manager.enqueueUniquePeriodicWork(PersonalLoginWork.NAME, policy, request).result.get()
                val infos = manager.getWorkInfosForUniqueWork(PersonalLoginWork.NAME).get()
                check(activePersonalDefinitionMatches(manager)) { "schedule_not_confirmed" }
                PersonalLoginWork.confirmRegistration(context)
                mapOf("registered" to true, "states" to infos.map { it.state.name })
            } catch (error: Exception) {
                try {
                    record(context, PersonalLoginWork.TASK, "registration", "schedule_registration_failed")
                } catch (storageError: Exception) {
                    error.addSuppressed(storageError)
                }
                throw error
            }
        }

        fun cancelPersonal(context: Context) = synchronized(personalScheduling) {
            WorkManager.getInstance(context).cancelUniqueWork(PersonalLoginWork.NAME).result.get()
            Unit
        }

        fun schedule(context: Context, unique: String, task: String, frequency: Long?, delay: Long, policy: String, batteryNotLow: Boolean, requesterWorkId: String? = null): Map<String, Any> {
            require(!RetiredCampaignWork.isRetiredRegistration(unique,task)) { "feature_retired" }
            require(Regex("^[a-zA-Z0-9_.:-]{1,100}$").matches(unique) && Regex("^[a-zA-Z0-9_.:-]{1,100}$").matches(task))
            require(delay >= 0 && (frequency == null || frequency >= TimeUnit.MINUTES.toMillis(15)))
            if (PersonalLoginWork.isRegistration(unique, task, frequency, delay, batteryNotLow)) {
                return schedulePersonal(context)
            }
            require(unique != PersonalLoginWork.NAME && task != PersonalLoginWork.TASK) { "personal_login_work_definition" }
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
                    val recovery = (unique == "community-cloud-recovery-v1" && task == "community-cloud-recovery") ||
                        (unique == UPLOAD_WAKE && task == "community-upload-periodic")
                    if (recovery) {
                        scheduleRecovery(manager, unique, request, requesterWorkId)
                    } else {
                        manager.enqueueUniqueWork(unique, if(prefs.getInt("schema:$unique",0)<1 && requested==ExistingWorkPolicy.KEEP) ExistingWorkPolicy.REPLACE else requested, request).result.get()
                    }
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
        // Must precede registration, record(), ledger access and engine construction.
        if(RetiredCampaignWork.isRetiredTask(task)) {
            completion.set(Result.success())
            return@getFuture "retired-campaign"
        }
        val session=NativeCompletionSession.worker(id.toString(),task);completionSession=session
        var ready = false
        var entered = false
        var stopping = false
        var engineLost = false
        fun report(outcome:String) {
            if(!workResultSent.compareAndSet(false,true))return
            val recordedOutcome = try {
                recordWorkerOutcome(task, outcome)
                outcome
            } catch (error: Exception) {
                android.util.Log.e("CommunityBackgroundWorker", "work result persistence failed", error)
                "bootstrap_failed"
            }
            completion.set(when(recordedOutcome) {
                "bootstrap_failed","bootstrap_required"->Result.retry()
                "unknown_task"->Result.failure()
                else->Result.success(Data.Builder().putString("outcome",recordedOutcome).build())
            })
        }
        fun destroyConfirmed(alreadyLost: Boolean = false) {
            if(!engineDestroyed.compareAndSet(false,true))return
            engine?.let {
                MethodChannel(it.messenger,CONTROL).setMethodCallHandler(null)
                if (!alreadyLost) it.destroy()
            }
            engine=null
            CampaignControl.runningWorkers.remove(session.engineId)
            val admission = transferAdmission
            transferAdmission = null
            admission?.closeAfterNativeTail { done ->
                nativeTailQueuedForTest?.invoke()
                session.afterInputDrain(CampaignControl.io) {
                    val gate = nativeTailForTest
                    if (gate == null) done() else gate(done)
                }
            }
        }
        fun retire(onlyUnused: Boolean) {
            val original = engine
            if (original == null) {
                destroyConfirmed()
                session.releaseSerialIfTerminal()
            } else {
                original.sealInputs(onlyUnused) { destroyConfirmed(alreadyLost = engineLost) }
            }
        }
        fun stopOriginal() {
            if (stopping) return
            stopping = true
            if (!session.detached && !session.serial.isShutdown) session.submit { session.stopAdmission() }
            report("bootstrap_failed")
            if (!session.rootWasEverAttached) retire(onlyUnused = true)
        }
        requestRetirement = ::stopOriginal
        fun launchEngine(admission: TransferQuarantine.WorkerAdmission?) {
            val posted = main.post {
                try {
                    if (isStopped || stopping) {
                        admission?.close()
                        report("bootstrap_failed")
                        session.releaseSerialIfTerminal()
                        return@post
                    }
                    if (admission == null) {
                        report("bootstrap_required")
                        session.releaseSerialIfTerminal()
                        return@post
                    }
                    transferAdmission = admission
                    recordWorkerOutcome(task, "started")
                    CampaignControl.completionContext.set(session)
                    val created=try {
                        checkNotNull(transferAdmission).constructEngine {
                            (engineFactoryForTest ?: ::FlutterOwnedWorkerEngine)(applicationContext)
                        }
                    } finally { CampaignControl.completionContext.remove() }
                    engine=created
                    created.onEngineLoss {
                        if (!engineDestroyed.get()) {
                            engineLost = true
                            // Flutter reports real engine teardown, independent of the work result.
                            // Keep the admission until accepted requests and detached plugin/SQLite
                            // resources all drain. Nothing manufactures a worker finish receipt here.
                            created.sealInputs(onlyUnused = false) {
                                report("bootstrap_failed")
                                destroyConfirmed(alreadyLost = true)
                            }
                        }
                    }
                    CampaignControl.runningWorkers[session.engineId]=this
                    MethodChannel(created.messenger,CONTROL).setMethodCallHandler {call,reply ->
                        if (call.method == "entryFailed") {
                            reply.success(null)
                            stopOriginal()
                            return@setMethodCallHandler
                        }
                        if (call.method == "begin") {
                            val expected = mapOf("sessionId" to session.sessionId)
                            if (stopping || !ready || entered || call.arguments != expected) {
                                reply.error("CompletionUnavailable", null, null)
                            } else {
                                created.beginInputs()
                                entered = true
                                reply.success(true)
                            }
                            return@setMethodCallHandler
                        }
                        if(call.method !in setOf("ready","finish","admitDiagnostics")) {reply.notImplemented();return@setMethodCallHandler}
                        session.submit {
                            try {
                                val value=when(call.method) {
                                    "ready"->{
                                        val input=call.arguments?.let {org.json.JSONObject(it as? Map<*,*> ?: invalid())} ?: org.json.JSONObject.NULL
                                        if(!controlV2Matches(controlV2Schemas.getJSONObject("workerReadyArgs"),input))invalid()
                                        session.ready(task)
                                    }
                                    "admitDiagnostics"->{
                                        session.requireDiagnosticBudgetReceiver()
                                        val input=call.arguments?.let {org.json.JSONObject(it as? Map<*,*> ?: invalid())} ?: org.json.JSONObject.NULL
                                        if(!controlV2Matches(controlV2Schemas.getJSONObject("workerReadyArgs"),input))invalid()
                                        // The original Dart dispatcher calls only after isSharingActive.
                                        // Native does not receive, duplicate or cache a sharing verdict.
                                        obj("admitted" to admitDiagnostics(applicationContext))
                                    }
                                    else->{
                                        val args=call.arguments as? Map<*,*> ?: throw ControlError("CompletionRequired")
                                        session.workerFinish(org.json.JSONObject(args))
                                    }
                                }
                                main.post {
                                    if (call.method == "ready") ready = true
                                    reply.success(codec(value))
                                    if(call.method=="finish") {
                                        val args=call.arguments as Map<*,*>
                                        // Native commit is not source receipt. Keep this original
                                        // engine/result alive until its fixed result is actually ACKed.
                                        session.whenCompletionResultReceived {main.post {
                                            report(args["outcome"] as String)
                                            retire(onlyUnused = false)
                                        }}
                                    }
                                }
                            }catch(e:Exception) {
                                val code=(e as? ControlError)?.code ?: "Fault"
                                main.post {
                                    reply.error(code,code,codec(controlV2ErrorEnvelope(code,true)))
                                    if (call.method == "ready" && !entered) stopOriginal()
                                }
                            }
                        }
                    }
                    created.start()
                    main.postDelayed({
                        if(!session.scopeClosed) {
                            stopOriginal()
                        }
                    },8*60*1000L)
                }catch(_:Exception) {
                    stopOriginal()
                }
            }
            if (!posted) {
                admission?.close()
                completion.set(Result.retry())
                session.releaseSerialIfTerminal()
            }
        }
        // Even diagnostics reaches Dart policy first. No pre-policy replacement work is produced here.
        (admissionExecutorForTest ?: admissionIo).execute {
            val admission = if (task == PersonalLoginWork.TASK) TransferQuarantine.tryAdmitWorker()
            else TransferQuarantine.tryAdmitSharedWorker(applicationContext)
            launchEngine(admission)
        }
        "community-fixed-entrypoint"
    }

    internal fun trackSharedOperation(session: NativeCompletionSession): (() -> Unit)? {
        if (completionSession !== session || inputData.getString("task") == PersonalLoginWork.TASK) return null
        return transferAdmission?.tryTrackOperation()
    }

    internal fun ownsPersonalSession(session: NativeCompletionSession): Boolean =
        completionSession === session && inputData.getString("task") == PersonalLoginWork.TASK &&
            transferAdmission != null
    private fun recordWorkerOutcome(task: String, outcome: String) {
        if (task == PersonalLoginWork.TASK) {
            record(applicationContext, task, id.toString(), outcome)
        } else {
            // Shared worker results remain inside the worker's transfer admission.
            transferAdmission?.whileActive { record(applicationContext, task, id.toString(), outcome) }
        }
    }

    override fun onStopped() {
        val task=inputData.getString("task") ?: "unknown"
        if(RetiredCampaignWork.isRetiredTask(task)) {super.onStopped();return}
        workResultSent.set(true)
        val session=completionSession
        if(session?.scopeClosed==true) {super.onStopped();return}
        try {
            recordWorkerOutcome(task, "interrupted")
        } catch (error: Exception) {
            android.util.Log.e("CommunityBackgroundWorker", "work interruption persistence failed", error)
        }
        if (Looper.myLooper() == Looper.getMainLooper()) requestRetirement?.invoke()
        else main.post { requestRetirement?.invoke() }
        // Neither WM stop nor engine destruction is a completion source.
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
                val admission = TransferQuarantine.tryAdmitSharedWorker(context)
                if (admission == null) {
                    android.util.Log.w("RetiredCampaignWork", "retired work cancellation skipped: shared_work_fenced")
                } else {
                    admission.use { RetiredCampaignWork.cancelExisting(context) }
                }
                // Existing normal jobs remain registered. New shared jobs are registered only
                // by the sharing entry after its local choice/server checks, never by package update.
            } catch(_:Exception) { android.util.Log.e("RetiredCampaignWork","retired work cancellation not confirmed") }
            finally {pending.finish()}
        }
    }
}
