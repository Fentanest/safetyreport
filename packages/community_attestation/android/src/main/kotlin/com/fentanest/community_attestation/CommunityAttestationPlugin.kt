package com.fentanest.community_attestation

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.google.android.play.core.integrity.StandardIntegrityException
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** GeneratedPluginRegistrant attaches this to every engine, with no ActivityAware dependency. */
class CommunityAttestationPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var app: Context
    private var channel: MethodChannel? = null
    private val main = Handler(Looper.getMainLooper())
    companion object {
        const val CHANNEL = "com.fentanest.mysafetyreport/attestation"
        private val io = Executors.newSingleThreadExecutor()
        fun errorCode(error: Throwable): String {
            val cause = generateSequence(error) { it.cause }.last()
            return when (cause) {
                is StandardIntegrityException -> "integrity_${cause.errorCode}"
                is java.util.concurrent.TimeoutException -> "attestation_timeout"
                is IllegalArgumentException -> "attestation_input_invalid"
                else -> "attestation_unavailable"
            }
        }
    }
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null); channel = null
    }
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in setOf("key", "sign", "token", "nextSequence", "deviceInfo", "scheduleSpike", "verify", "spikeStatus", "persistSpikeToken", "loadSpikeState", "saveSpikeState", "scheduleWork", "cancelWork")) {
            result.notImplemented(); return
        }
        io.execute {
            try {
                val runtime = AttestationRuntime.get(app)
                val value: Any? = when (call.method) {
                    "scheduleWork" -> CommunityBackgroundWorker.schedule(app,
                        call.argument<String>("unique") ?: "", call.argument<String>("task") ?: "",
                        call.argument<Number>("frequency_ms")?.toLong(), call.argument<Number>("delay_ms")?.toLong() ?: 0,
                        call.argument<String>("policy") ?: "keep", call.argument<Boolean>("battery_not_low") ?: false)
                    "cancelWork" -> { androidx.work.WorkManager.getInstance(app).cancelUniqueWork(call.argument<String>("unique") ?: "").result.get(); null }
                    "key" -> runtime.key()
                    "sign" -> runtime.sign(call.argument<ByteArray>("bytes") ?: error("bytes_required"))
                    "token" -> runtime.token(
                        call.argument<Number>("cloud_project_number")?.toLong() ?: 0L,
                        call.argument<String>("request_hash") ?: "")
                    "nextSequence" -> runtime.nextSequence(call.argument<String>("scope_hash") ?: "")
                    "deviceInfo" -> runtime.deviceInfo()
                    "verify" -> runtime.verify(call.argument<ByteArray>("bytes") ?: byteArrayOf(), call.argument<ByteArray>("signature") ?: byteArrayOf())
                    "loadSpikeState", "saveSpikeState" -> {
                        check(app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
                        val name = call.argument<String>("name") ?: ""
                        require(name in setOf("config", "outbox", "result"))
                        val file = android.util.AtomicFile(java.io.File(app.filesDir, "attestation_spike.$name.json"))
                        if (call.method == "loadSpikeState") {
                            if (file.baseFile.exists()) file.openRead().use { it.readBytes().toString(Charsets.UTF_8) } else null
                        } else {
                            val json = call.argument<String>("json") ?: error("json_required")
                            require(json.toByteArray().size <= 131072)
                            val output = file.startWrite()
                            try { output.write(json.toByteArray()); file.finishWrite(output) }
                            catch (e: Exception) { file.failWrite(output); throw e }
                            true
                        }
                    }
                    "persistSpikeToken" -> {
                        check(app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
                        val token = call.argument<String>("token") ?: error("token_required")
                        val hash = call.argument<String>("request_hash") ?: error("hash_required")
                        require(token.length in 1..65536 && Regex("^(?:[0-9a-f]{64}|[A-Za-z0-9_-]{43})$").matches(hash))
                        app.openFileOutput("attestation_spike.token", Context.MODE_PRIVATE).use { it.write(token.toByteArray()); it.fd.sync() }
                        app.openFileOutput("attestation_spike.hash", Context.MODE_PRIVATE).use { it.write(hash.toByteArray()); it.fd.sync() }
                        true
                    }
                    "spikeStatus" -> {
                        val id = app.getSharedPreferences("attestation_spike", Context.MODE_PRIVATE).getString("work_id", null)
                        val info = id?.let { androidx.work.WorkManager.getInstance(app).getWorkInfoById(java.util.UUID.fromString(it)).get() }
                        listOfNotNull(info?.let { mapOf("id" to it.id.toString(), "state" to it.state.name, "result_code" to it.outputData.getString("result_code"), "phase" to it.outputData.getString("phase"), "diagnostics_acked" to it.outputData.getBoolean("diagnostics_acked", false), "retryable" to it.outputData.getBoolean("retryable", false)) })
                    }
                    "scheduleSpike" -> AttestationSpikeWorker.schedule(app,
                        call.argument<Number>("cloud_project_number")?.toLong()).toString()
                    else -> null
                }
                main.post { result.success(value) }
            } catch (e: Exception) {
                // Never forward exception text, token, request bytes or key material.
                main.post { result.error(errorCode(e), "앱 증명을 준비하지 못했습니다.", null) }
            }
        }
    }
}
