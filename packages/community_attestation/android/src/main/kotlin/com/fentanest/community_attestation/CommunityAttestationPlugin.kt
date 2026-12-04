package com.fentanest.community_attestation

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.fentanest.app_file_storage.TransferQuarantine
import com.google.android.play.core.integrity.StandardIntegrityException
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** GeneratedPluginRegistrant attaches this to every engine, with no ActivityAware dependency. */
class CommunityAttestationPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var app: Context
    private val engineId=java.util.UUID.randomUUID().toString()
    private var channel: MethodChannel? = null
    private var campaignChannel: CampaignControlChannel? = null
    private var workerDrain: (() -> Unit)? = null
    private val main = Handler(Looper.getMainLooper())
    companion object {
        const val CHANNEL = "com.fentanest.mysafetyreport/attestation"
        private val io = Executors.newSingleThreadExecutor()
        private val logIo = Executors.newSingleThreadExecutor()
        private val lockIo = Executors.newSingleThreadExecutor()
        private val logMethods = setOf("workLogBegin","workLogFinish","workLogDates","workLogRead","workLogExport","workLogNextBatch","workLogAck","workLogProbe","workLogResolveProbe","workLogMetadata","workLogClaim","workLogRelease","workLogOwns","workLogRequestProbe","workLogReject")
        internal fun dispatchWorkLog(call:MethodCall,store:NativeWorkLogStore,version:String,engine:String):Any? {
            require(call.argument<Any>("local_api_version")==2)
            // Reject old run_id rather than accidentally treating a keyed UUID as E.
            require(!call.hasArgument("run_id")&&!call.hasArgument("wire_run_id"))
            return when(call.method) {
                "workLogBegin" -> {
                    require(!call.hasArgument("execution_id"))
                    store.begin(call.argument<String>("owner_user_id"),call.argument<String>("login_epoch") ?: "unbound",
                        call.argument<String>("correlation_run_id"),call.argument<String>("category") ?: "",
                        call.argument<String>("stage") ?: "",version,engine)
                }
                "workLogFinish" -> store.finish(call.argument<String>("execution_id") ?: "",
                    call.argument<String>("result_code") ?: "",org.json.JSONObject(call.argument<Map<String,Any?>>("counts") ?: emptyMap<String,Any?>())).let {true}
                else -> error("work_log_method_invalid")
            }
        }
        fun errorCode(error: Throwable): String {
            val cause = generateSequence(error) { it.cause }.last()
            return when (cause) {
                is StandardIntegrityException -> "integrity_${cause.errorCode}"
                is java.util.concurrent.TimeoutException -> "attestation_timeout"
                is IllegalArgumentException -> "attestation_input_invalid"
                else -> "attestation_unavailable"
            }
        }

        // Checked probe reads may recover a publication. Keep enqueue and every probe store
        // access outside the foreground recovery fence, including work queued by a detaching engine.
        private inline fun <T> probeStore(operation: () -> T): T {
            val admission = TransferQuarantine.tryAdmitWorker()
                ?: throw IllegalStateException("probe_store_fenced")
            return admission.use { operation() }
        }
    }
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        workerDrain = com.fentanest.app_file_storage.TransferQuarantine.trackConstructingWorkerDrain()
        campaignChannel = CampaignControlChannel(app, binding.binaryMessenger)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
        TransferDecisiveEvidence.install()
        // D274 R1: the sharing-restart verdict, lineage and cold claim OWNER asks (process lifetime, like the reader above).
        com.fentanest.app_file_storage.RestartControl.port = RestartControlPortImpl
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        // The decisive reader is process lifetime: detaching one engine must not clear it.
        val control = campaignChannel
        val drain = workerDrain
        control?.detach(); campaignChannel = null
        workerDrain = null
        channel?.setMethodCallHandler(null); channel = null
        logIo.execute {
            runCatching { NativeWorkLogStore.detached(engineId) }
            if (drain != null && control != null) control.afterDetachDrain(drain)
        }
    }
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if(call.method=="admitDiagnostics") {
            val session=campaignChannel?.completionSession
            if(session==null){result.error("Unavailable","Unavailable",codec(controlV2ErrorEnvelope("Unavailable",true)));return}
            val input=try {call.arguments?.let {org.json.JSONObject(it as? Map<*,*> ?: invalid())} ?: org.json.JSONObject.NULL}catch(_:Exception){result.error("Invalid","Invalid",codec(controlV2ErrorEnvelope("Invalid",true)));return}
            if(!controlV2Matches(controlV2Schemas.getJSONObject("workerReadyArgs"),input)){result.error("Invalid","Invalid",codec(controlV2ErrorEnvelope("Invalid",true)));return}
            session.submit {
                try {
                    session.requireDiagnosticBudgetReceiver()
                    val admitted=CommunityBackgroundWorker.admitDiagnostics(app)
                    main.post {result.success(mapOf("admitted" to admitted))}
                }catch(e:Exception){val code=(e as? ControlError)?.code ?: "Fault";main.post {result.error(code,code,codec(controlV2ErrorEnvelope(code,true)))}}
            }
            return
        }
        if (call.method !in setOf("inspectExistingInstallation", "ensureInstallationForAdoption", "readReconfirmationOriginPin", "sealOfficialAccountReconfirmation", "verifyOfficialAccountReconfirmation", "key", "sign", "token", "nextSequence", "deviceInfo", "scheduleSpike", "verify", "spikeStatus", "persistSpikeToken", "loadSpikeState", "saveSpikeState", "scheduleWork", "cancelWork", "cancelDiagnostics", "workStatus", "authLockAcquire", "authLockRelease", "authLockSessionAcquire", "authLockSessionRelease", "ownershipPublicationAcquire", "ownershipPublicationRelease") && call.method !in logMethods) {
            result.notImplemented(); return
        }
        val requesterWorkId = campaignChannel?.completionSession?.runId
        (if(call.method.startsWith("authLock") || call.method.startsWith("ownershipPublication"))lockIo else if(call.method in logMethods) logIo else io).execute {
            try {
                val runtime by lazy { AttestationRuntime.get(app) }
                val value: Any? = when (call.method) {
                    "readReconfirmationOriginPin" -> OfficialAccountReconfirmation.originalPin(app)
                    "sealOfficialAccountReconfirmation" -> OfficialAccountReconfirmation.seal(
                        requireNotNull(call.argument<String>("digest"))
                    )
                    "verifyOfficialAccountReconfirmation" -> OfficialAccountReconfirmation.verify(
                        requireNotNull(call.argument<String>("digest")),
                        requireNotNull(call.argument<String>("mac"))
                    )
                    "ownershipPublicationAcquire" -> OwnershipPublicationFence.acquire(app.noBackupFilesDir,call.argument<String>("lease_id") ?: "",engineId)
                    "ownershipPublicationRelease" -> { OwnershipPublicationFence.release(app.noBackupFilesDir,call.argument<String>("lease_id") ?: "");true }
                    "authLockSessionAcquire" -> SessionOperationFence.acquire(app.noBackupFilesDir,call.argument<String>("lease_id") ?: "",campaignChannel?.engineId ?: engineId)
                    "authLockSessionRelease" -> { SessionOperationFence.release(app.noBackupFilesDir,call.argument<String>("lease_id") ?: "");true }
                    "authLockAcquire" -> NativeOperationLocks.acquire(app,call.argument<String>("lease_id") ?: "")
                    "authLockRelease" -> {NativeOperationLocks.release(app,call.argument<String>("lease_id") ?: "");true}
                    "workLogBegin", "workLogFinish" -> dispatchWorkLog(call, NativeWorkLogStore.get(app), app.packageManager.getPackageInfo(app.packageName,0).versionName ?: error("version_unavailable"),engineId)
                    "workLogDates" -> NativeWorkLogStore.get(app).dates(call.argument<String>("owner_user_id") ?: "")
                    "workLogRead" -> NativeWorkLogStore.get(app).read(call.argument<String>("owner_user_id") ?: "",call.argument<String>("date") ?: "",call.argument<String>("category"),call.argument<Number>("offset")?.toInt() ?: 0)
                    "workLogExport" -> NativeWorkLogStore.get(app).export(call.argument<String>("owner_user_id") ?: "",call.argument<String>("date") ?: "",call.argument<String>("category"),java.io.File(app.cacheDir,"work_log_exports"))
                    "workLogNextBatch" -> NativeWorkLogStore.get(app).nextBatch(call.argument<String>("owner_user_id") ?: "")
                    "workLogAck" -> { NativeWorkLogStore.get(app).acknowledge(call.argument<String>("owner_user_id") ?: "",org.json.JSONObject(call.argument<String>("ack") ?: ""));true }
                    "workLogMetadata" -> NativeWorkLogStore.get(app).metadata(call.argument<String>("owner_user_id") ?: "")
                    "workLogClaim" -> NativeWorkLogStore.get(app).claimTransfer(call.argument<String>("owner_user_id") ?: "",call.argument<String>("lease_id") ?: "")
                    "workLogRelease" -> { NativeWorkLogStore.get(app).releaseTransfer(call.argument<String>("owner_user_id") ?: "",call.argument<String>("lease_id") ?: "");true }
                    "workLogOwns" -> NativeWorkLogStore.get(app).ownsTransfer(call.argument<String>("owner_user_id") ?: "",call.argument<String>("lease_id") ?: "")
                    "workLogRequestProbe" -> {NativeWorkLogStore.get(app).requestProbe(call.argument<String>("owner_user_id") ?: "");true}
                    "workLogReject" -> {NativeWorkLogStore.get(app).rejectPending(call.argument<String>("owner_user_id") ?: "",call.argument<String>("code") ?: "",call.argument<Number>("row_index")?.toInt());true}
                    "workLogProbe" -> NativeWorkLogStore.get(app).pendingProbe(call.argument<String>("owner_user_id") ?: "")
                    "workLogResolveProbe" -> NativeWorkLogStore.get(app).resolveProbe(call.argument<String>("owner_user_id") ?: "",call.argument<String>("stream_epoch") ?: "",call.argument<Number>("ack_seq")?.toLong(),call.argument<Boolean>("stream_exists") == true)
                    "workStatus" -> CommunityBackgroundWorker.status(app)
                    "scheduleWork" -> CommunityBackgroundWorker.schedule(app,
                        call.argument<String>("unique") ?: "", call.argument<String>("task") ?: "",
                        call.argument<Number>("frequency_ms")?.toLong(), call.argument<Number>("delay_ms")?.toLong() ?: 0,
                        call.argument<String>("policy") ?: "keep", call.argument<Boolean>("battery_not_low") ?: false,
                        requesterWorkId)
                    "cancelWork" -> {
                        val unique = call.argument<String>("unique") ?: ""
                        require(!unique.startsWith("ccw:")) { "campaign_control_required" }
                        if (unique == com.fentanest.app_file_storage.PersonalLoginWork.NAME) {
                            CommunityBackgroundWorker.cancelPersonal(app)
                        } else {
                            androidx.work.WorkManager.getInstance(app).cancelUniqueWork(unique).result.get()
                        }
                        null
                    }
                    "cancelDiagnostics" -> {
                        val args=call.arguments
                        require(args==null || args is Map<*,*> && args.isEmpty()) { "diagnostics_cancel_args_invalid" }
                        CommunityBackgroundWorker.cancelDiagnostics(app)
                    }
                    "inspectExistingInstallation" -> NativeInstallation.channelReply(NativeInstallation.inspectExisting(app))
                    "ensureInstallationForAdoption" -> NativeInstallation.channelReply(NativeInstallation.ensureForAdoption(app))
                    "key" -> runtime.key()
                    "sign" -> runtime.sign(call.argument<ByteArray>("bytes") ?: error("bytes_required"))
                    "token" -> runtime.token(
                        call.argument<Number>("cloud_project_number")?.toLong() ?: 0L,
                        call.argument<String>("request_hash") ?: "")
                    "nextSequence" -> runtime.nextSequence(call.argument<String>("scope_hash") ?: "")
                    "deviceInfo" -> runtime.deviceInfo()
                    "verify" -> runtime.verify(call.argument<ByteArray>("bytes") ?: byteArrayOf(), call.argument<ByteArray>("signature") ?: byteArrayOf())
                    "loadSpikeState", "saveSpikeState" -> probeStore {
                        check(app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
                        val name = call.argument<String>("name") ?: ""
                        require(name in setOf("config", "outbox", "result"))
                        if (call.method == "loadSpikeState") {
                            com.fentanest.app_file_storage.NativeStorage.readProbe(app,"$name.json")?.toString(Charsets.UTF_8)
                        } else {
                            val json = call.argument<String>("json") ?: error("json_required")
                            require(json.toByteArray().size <= 131072)
                            com.fentanest.app_file_storage.NativeStorage.writeProbe(app,"$name.json",json.toByteArray(Charsets.UTF_8))
                            true
                        }
                    }
                    "persistSpikeToken" -> probeStore {
                        check(app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
                        val token = call.argument<String>("token") ?: error("token_required")
                        val hash = call.argument<String>("request_hash") ?: error("hash_required")
                        require(token.length in 1..65536 && Regex("^(?:[0-9a-f]{64}|[A-Za-z0-9_-]{43})$").matches(hash))
                        com.fentanest.app_file_storage.NativeStorage.writeProbe(app,"token",token.toByteArray(Charsets.UTF_8))
                        com.fentanest.app_file_storage.NativeStorage.writeProbe(app,"hash",hash.toByteArray(Charsets.UTF_8))
                        true
                    }
                    "spikeStatus" -> {
                        val id = app.getSharedPreferences("attestation_spike", Context.MODE_PRIVATE).getString("work_id", null)
                        val info = id?.let { androidx.work.WorkManager.getInstance(app).getWorkInfoById(java.util.UUID.fromString(it)).get() }
                        listOfNotNull(info?.let { mapOf("id" to it.id.toString(), "state" to it.state.name, "result_code" to it.outputData.getString("result_code"), "phase" to it.outputData.getString("phase"), "diagnostics_acked" to it.outputData.getBoolean("diagnostics_acked", false), "retryable" to it.outputData.getBoolean("retryable", false)) })
                    }
                    "scheduleSpike" -> probeStore {
                        AttestationSpikeWorker.schedule(app, call.argument<Number>("cloud_project_number")?.toLong()).toString()
                    }
                    else -> null
                }
                main.post { result.success(value) }
            } catch (e: Exception) {
                // Never forward exception text, token, request bytes or key material.
                main.post { result.error(if(call.method in logMethods) "work_log_unavailable" else errorCode(e), if(call.method in logMethods) "작업 로그를 처리하지 못했습니다." else "앱 증명을 준비하지 못했습니다.", null) }
            }
        }
    }
}
