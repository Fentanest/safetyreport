package com.fentanest.community_attestation

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Handler
import android.os.Looper
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.work.*
import com.google.common.util.concurrent.ListenableFuture
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/** Current-build named AOT entrypoint. Never reads a persisted Dart callback handle. */
class AttestationSpikeWorker(context: Context, params: WorkerParameters) : ListenableWorker(context, params) {
    private val main = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private val finished = AtomicBoolean(false)
    companion object {
        const val CONTROL = "com.fentanest.mysafetyreport/attestation_spike"
        fun schedule(context: Context, project: Long?): UUID {
            check(context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE != 0)
            val request = OneTimeWorkRequest.Builder(AttestationSpikeWorker::class.java)
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .setInputData(Data.Builder().putLong("cloud_project_number", project ?: 0).build()).build()
            val manager = WorkManager.getInstance(context)
            manager.enqueueUniqueWork("community-attestation-spike", ExistingWorkPolicy.KEEP, request).result.get()
            val active = manager.getWorkInfosForUniqueWork("community-attestation-spike").get()
                .firstOrNull { !it.state.isFinished }?.id ?: request.id
            check(context.getSharedPreferences("attestation_spike", Context.MODE_PRIVATE).edit()
                .putString("work_id", active.toString()).commit())
            return active
        }
    }
    override fun startWork(): ListenableFuture<Result> = CallbackToFutureAdapter.getFuture { completion ->
        fun finish(result: Result) {
            if (!finished.compareAndSet(false, true)) return
            main.post { engine?.destroy(); engine = null; completion.set(result) }
        }
        main.post {
            try {
                val loader = FlutterInjector.instance().flutterLoader()
                loader.startInitialization(applicationContext)
                loader.ensureInitializationComplete(applicationContext, null)
                if (isStopped) { finish(Result.failure()); return@post }
                val flutter = FlutterEngine(applicationContext)
                engine = flutter
                MethodChannel(flutter.dartExecutor.binaryMessenger, CONTROL).setMethodCallHandler { call, reply ->
                    when (call.method) {
                        "ready" -> reply.success(mapOf("cloud_project_number" to inputData.getLong("cloud_project_number", 0), "attempt_id" to id.toString()))
                        "finish" -> {
                            val code = call.argument<String>("result_code") ?: "unknown"
                            val phase = call.argument<String>("phase") ?: "unknown"
                            if (!Regex("^[a-z0-9_-]{1,80}$").matches(code) || !Regex("^[a-z_]{1,30}$").matches(phase)) {
                                reply.error("invalid_result", "invalid_result", null)
                            } else {
                                val data = Data.Builder().putString("result_code", code).putString("phase", phase).putBoolean("diagnostics_acked", call.argument<Boolean>("diagnostics_acked") == true).putBoolean("retryable", call.argument<Boolean>("retryable") == true).build()
                                reply.success(null)
                                finish(if (call.argument<Boolean>("ok") == true) Result.success(data) else Result.failure(data))
                            }
                        }
                        else -> reply.notImplemented()
                    }
                }
                flutter.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "attestationBackgroundMain"))
                main.postDelayed({ finish(Result.failure(Data.Builder().putString("result_code", "background_session_unavailable").build())) }, 150_000)
            } catch (_: Exception) {
                finish(Result.failure(Data.Builder().putString("result_code", "bootstrap_failed").build()))
            }
        }
        "attestation-fixed-entrypoint"
    }
    override fun onStopped() {
        finished.set(true)
        main.post { engine?.destroy(); engine = null }
        super.onStopped()
    }
}
