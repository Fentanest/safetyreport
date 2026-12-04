package com.fentanest.community_attestation

import android.content.Context
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.TransferQuarantine
import android.content.ContextWrapper
import android.os.Looper
import io.flutter.plugin.common.*
import org.json.JSONObject
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** CLI runs the real Android channel/store in Robolectric; independent process, never a fake restart. */
object ControlRecoveryNativeHostMain {
    @JvmStatic fun main(args:Array<String>) {
        require(args.size==2);System.setProperty("recovery.host.root",File(args[0]).absolutePath);System.setProperty("recovery.host.artifact",File(args[1]).absolutePath)
        System.setOut(System.err) // framework/app logs are never JSON protocol lines
        val result=org.junit.runner.JUnitCore().run(ControlRecoveryNativeHostFixture::class.java)
        if(!result.wasSuccessful()){result.failures.forEach {System.err.println(it.trace)};kotlin.system.exitProcess(1)}
        kotlin.system.exitProcess(0)
    }
}
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryNativeHostFixture {
    @Test fun serve() {
        org.junit.Assume.assumeNotNull(System.getProperty("recovery.host.root"))
        val repo=generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"test/native/android_campaign_host/host-inputs.json").isFile}
        CampaignHostArtifact.requireCurrent(repo,File(requireNotNull(System.getProperty("recovery.host.artifact"))))
        val directory=File(requireNotNull(System.getProperty("recovery.host.root"))).also {it.mkdirs()}
        // D274 D2+ request 2: `SR_RECOVERY_DATA_ROOT` puts the whole app data root in the scenario folder (Android's
        // layout: <data>/no_backup, files, cache, databases, app_<name>), so OWNER's data-root paths and the files a
        // later process opens are the same files across host processes. The host root must then be <data>/no_backup.
        // Unset, only no_backup is the scenario folder (every existing scenario). Shared preferences stay Robolectric's
        // (in memory, one process).
        val dataRoot=System.getenv("SR_RECOVERY_DATA_ROOT")?.takeIf {it.isNotEmpty()}?.let {File(it).absoluteFile}
        if(dataRoot!=null)require(directory.absoluteFile==File(dataRoot,"no_backup")) {"host root must be SR_RECOVERY_DATA_ROOT/no_backup"}
        var aliasLayout = false
        val noBackup = File(directory, "no_backup")
        val alias = File(directory, "os-spelling-no-backup")
        val app=RuntimeEnvironment.getApplication()
        val context=object:ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getNoBackupFilesDir(): File = if (aliasLayout) alias else directory
            override fun getApplicationInfo() = android.content.pm.ApplicationInfo(super.getApplicationInfo()).apply {
                if (aliasLayout || dataRoot != null) dataDir = (dataRoot ?: directory).path
            }
            override fun getFilesDir(): File = dataRoot?.resolve("files")?.also { it.mkdirs() } ?: super.getFilesDir()
            override fun getCacheDir(): File = dataRoot?.resolve("cache")?.also { it.mkdirs() } ?: super.getCacheDir()
            override fun getDir(name: String, mode: Int): File =
                dataRoot?.resolve("app_$name")?.also { it.mkdirs() } ?: super.getDir(name, mode)
            override fun getDatabasePath(name: String): File =
                (dataRoot ?: directory.takeIf { aliasLayout })?.resolve("databases/$name")?.also { it.parentFile!!.mkdirs() }
                    ?: super.getDatabasePath(name)
        }
        installStorageHostIo();ShadowApplication.setProcessName(context.packageName)
        if (System.getenv("SR_RESTART_CHANGE_PROBE_SOURCE") == "1") {
            require(dataRoot != null)
            ControlRecoveryIo.processCutForTest = { step ->
                if (step == "probe_after_copy") {
                    File(directory, "campaign_control_v1.db").appendBytes(byteArrayOf(1))
                }
            }
        }
        if (System.getenv("SR_RECOVERY_RENAME_DENIED") == "1") {
            NativeStorage.publishSyscallsForTest = object : com.fentanest.app_file_storage.PublishSyscalls by HostPublishSyscalls {
                override fun rename(stage: String, target: String) {
                    throw com.fentanest.app_file_storage.PublishErrno(android.system.OsConstants.EACCES)
                }
            }
        }
        armProcessCut()
        // Explicit host-only JCA store backed by a real public-JWK fixture file.
        // It emulates certificate retrieval, never Android hardware or a source verdict.
        val runtime=AttestationRuntime.get(context)
        runtime.inspectionKeyStoreForTest={
            val store=java.security.KeyStore.getInstance("JKS").apply {load(null,null)}
            val file=File(directory,"recovery-host-public-jwk.json")
            if(file.exists()) {
                val jwk=ControlRecoveryJson.objectFrom(file.readBytes())
                require(controlV2Matches(controlV2Schemas.getJSONObject("existingPublicKeyJwk"),jwk))
                val parameters=java.security.AlgorithmParameters.getInstance("EC").apply {init(java.security.spec.ECGenParameterSpec("secp256r1"))}.getParameterSpec(java.security.spec.ECParameterSpec::class.java)
                fun coordinate(key:String)=java.math.BigInteger(1,java.util.Base64.getUrlDecoder().decode(jwk.text(key)))
                val key=java.security.KeyFactory.getInstance("EC").generatePublic(java.security.spec.ECPublicKeySpec(java.security.spec.ECPoint(coordinate("x"),coordinate("y")),parameters))
                val cert=object:java.security.cert.Certificate("HOST_PUBLIC_KEY_FIXTURE") {
                    override fun getEncoded()=key.encoded
                    override fun getPublicKey()=key
                    override fun verify(other:java.security.PublicKey){throw UnsupportedOperationException("fixture certificate")}
                    override fun verify(other:java.security.PublicKey,provider:String){throw UnsupportedOperationException("fixture certificate")}
                    override fun toString()="host-only existing public key"
                }
                store.setCertificateEntry("community_attestation_ec_v1",cert)
            }
            store
        }
        val wire=java.io.PrintStream(java.io.FileOutputStream(java.io.FileDescriptor.out),true,"UTF-8")
        val sessions=linkedMapOf<String,HostSession>()
        var progress:CompletionHostPort?=null
        fun published()=CampaignControl::class.java.getDeclaredField("instance").apply {isAccessible=true}.get(null) as? CampaignLedger
        fun create(kind:String,task:String?):HostSession {
            val session=when(kind){"engine"->NativeCompletionSession.engine();"worker"->NativeCompletionSession.worker(uuid(),task);else->invalid()}
            CampaignControl.completionContext.set(session)
            val messenger=Messenger {event,ack ->requireNotNull(progress).capture(event,ack)}
            val channel=try{CampaignControlChannel(context,messenger)}finally{CampaignControl.completionContext.remove()}
            return HostSession(session,channel,messenger,task).also {sessions[session.sessionId]=it}
        }
        val selected=java.util.concurrent.atomic.AtomicReference(create("engine",null))
        fun current()=selected.get()
        progress=CompletionHostPort({current().session},{wire.println(it.toString());wire.flush()},false)
        fun snapshot():JSONObject {
            val ledger=published()
            val rows=ledger?.let {l ->JSONObject().apply {CampaignLedger.tables.forEach {put(it,l.v2Count(it))}}}
            // Engine-orphan observation: actual control row facts only (no capability/consumer values).
            val control=ledger?.let {l ->l.v2Transaction {l.v2Read("control","1")}}
            val boot=control?.optJSONObject("bootstrap")
            val ledgerFacts=control?.let {c ->obj("ledgerEpoch" to c.optString("ledgerEpoch"),"processEpoch" to c.optString("processEpoch"),"health" to c.optString("health"),
                "bootstrapPresent" to (boot!=null),"bootstrapEngineId" to boot?.optString("engineId"))}
            return obj("initialized" to (ledger!=null),"rows" to rows,"rootCount" to (rows?.number("request_stream") ?: 0L),"currentSession" to current().session.describe(),"activeSessionCount" to sessions.size,"controlState" to current().session.nativeControlSnapshot(),
                "hostPid" to File("/proc/self").canonicalFile.name.toLong(),"elapsedRealtime" to android.os.SystemClock.elapsedRealtime(),"ledger" to ledgerFacts,
                "sessionDetached" to current().session.detached,"sessionClosing" to current().session.closing)
        }
        fun serial(body:()->JSONObject):JSONObject {
            val reply=java.util.concurrent.CompletableFuture<JSONObject>();current().session.submit {try{reply.complete(body())}catch(e:Throwable){reply.completeExceptionally(e)}}
            return try{reply.get(20,TimeUnit.SECONDS)}catch(e:java.util.concurrent.ExecutionException){throw (e.cause ?: e)}
        }
        try {
            progress.commands {shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(10))}.forEach {command ->
                var lifecycle=false
                val response=try {
                    require(!command.has("expect"));val op=if(command.optString("method").startsWith("worker."))command.text("method") else command.optString("op")
                    when(op) {
                        "d370_alias_layout" -> {
                            require(published() == null)
                            check(current().storage == null)
                            noBackup.mkdirs()
                            File(directory, "databases").mkdirs()
                            if (!java.nio.file.Files.isSymbolicLink(alias.toPath())) {
                                java.nio.file.Files.createSymbolicLink(alias.toPath(), noBackup.toPath())
                            }
                            aliasLayout = true
                            TransferDecisiveEvidence.install()
                            obj("noBackup" to noBackup.path, "databases" to File(directory, "databases").path)
                        }
                        "d370_first_bind_check" -> {
                            check(aliasLayout)
                            val ledger = published() ?: throw ControlError("Fault")
                            val epoch = ledger.v2Transaction { ledger.v2Read("control", "1")!!.text("ledgerEpoch") }
                            val field = CampaignControl::class.java.getDeclaredField("owner").apply { isAccessible = true }
                            val owner = field.get(null) as CampaignOwnerLock
                            val io = ControlRecoveryIo(context, context.noBackupFilesDir) { owner.storageProof().check() }
                            verifyD370FirstBind(context, io, epoch, command.text("dbUuid"), current().session.engineId) {
                                current().messenger
                            }
                            obj("verified" to true)
                        }
                        "d370_installation" -> {
                            check(aliasLayout)
                            JSONObject(NativeInstallation.channelReply(NativeInstallation.ensureForAdoption(context)))
                        }
                        "d370_auth_acquire" -> {
                            check(aliasLayout)
                            obj("value" to SessionOperationFence.acquire(context.noBackupFilesDir,
                                command.text("lease"), current().session.engineId))
                        }
                        "d370_auth_release" -> {
                            check(aliasLayout)
                            SessionOperationFence.release(context.noBackupFilesDir, command.text("lease"))
                            obj("value" to null)
                        }
                        "new_session"->{
                            val finished=sessions.values.filter {it.session.scopeClosed};for(old in finished){old.channel.detach();sessions.remove(old.session.sessionId)}
                            selected.set(create(command.text("kind"),command.optString("task").takeIf {it.isNotEmpty()}));snapshot()
                        }
                        "use_session"->{selected.set(sessions[command.text("sessionId")] ?: throw ControlError("Foreign"));snapshot()}
                        "snapshot","currentSession","current_session"->snapshot()
                        "stop_admission"->serial {current().session.stopAdmission();snapshot()}
                        // Looper idleFor advances SystemClock in paused mode; both test families read this reply.
                        "clock"->{shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(command.number("by")));snapshot().put("advanced",command.number("by"))}
                        // Production engine detach: the real CampaignControlChannel.detach(). Join twice: the seal task
                        // itself enqueues the drain/disposition tasks behind the first join.
                        "detach"->{
                            val target=current();target.channel.detach()
                            repeat(2) {
                                val joined=java.util.concurrent.CompletableFuture<Unit>()
                                try {target.session.submit {joined.complete(Unit)}}catch(_:java.util.concurrent.RejectedExecutionException){joined.complete(Unit)}
                                joined.get(20,TimeUnit.SECONDS)
                            }
                            snapshot()
                        }
                        // ENGINE-ORPHAN vertical: the real storage plugin of the current engine (same messenger).
                        "storage_attach"->{
                            val ctor=io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding::class.java.constructors.single {it.parameterCount==7}
                            val binding=ctor.newInstance(context,null,current().messenger,null,null,null,null) as io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding
                            val plugin=com.fentanest.app_file_storage.AppFileStoragePlugin();plugin.onAttachedToEngine(binding)
                            current().storage=plugin;current().storageBinding=binding;obj("attached" to true)
                        }
                        "storage_call"->(command.optString("sessionId").takeIf { it.isNotEmpty() }
                            ?.let { sessions.getValue(it) } ?: current()).messenger
                            .invokeStorage(command.text("method"),command.getJSONObject("args"))
                            .also {afterStorageCall?.invoke(command.text("method"))}
                        "storage_async_send" -> obj("id" to sessions.getValue(command.text("sessionId")).messenger
                            .sendStorageAsync(command.text("method"), command.getJSONObject("args")))
                        "storage_async_result", "storage_async_await" -> sessions.getValue(command.text("sessionId")).messenger
                            .storageAsyncResult(command.number("id").toInt(), op == "storage_async_await")
                        "transfer_admit_worker" -> {
                            val worker = current()
                            check(worker.task != null && worker.transferAdmission == null)
                            worker.transferAdmission = TransferQuarantine.tryAdmitWorker()
                            obj("admitted" to (worker.transferAdmission != null))
                        }
                        "transfer_worker_drained" -> {
                            val worker = current()
                            check(worker.session.detached && worker.storage == null)
                            checkNotNull(worker.transferAdmission).close()
                            worker.transferAdmission = null
                            obj("drained" to true)
                        }
                        "transfer_touch_community_during_copy" -> {
                            val seam = TransferQuarantine::class.java.getDeclaredField("afterIncarnationCopyForTest")
                                .apply { isAccessible = true }
                            val file = File(directory, "databases/community.db")
                            val change: () -> Unit = {
                                seam.set(null, null)
                                check(file.setLastModified(file.lastModified() - 2000))
                            }
                            seam.set(null, change)
                            obj("armed" to true)
                        }
                        // D274 D2+ request 1: the attestation plugin attached through the product entry
                        // (CommunityAttestationPlugin.onAttachedToEngine: TransferDecisiveEvidence.install() and the
                        // restart port), on its own messenger so the host's control channel keeps its session.
                        "attestation_attach"->{
                            val ctor=io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding::class.java.constructors.single {it.parameterCount==7}
                            val binding=ctor.newInstance(context,null,Messenger {_,ack ->ack(null)},null,null,null,null) as io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding
                            CommunityAttestationPlugin().onAttachedToEngine(binding)
                            obj("attached" to true,"decisiveReader" to (com.fentanest.app_file_storage.TransferDecisive.reader!=null),"restartPort" to (com.fentanest.app_file_storage.RestartControl.port!=null))
                        }
                        "async_send"->obj("id" to current().messenger.sendAsync(command.text("method"),command.getJSONObject("args")))
                        "async_result"->(command.optString("sessionId").takeIf {it.isNotEmpty()}?.let {sessions[it]} ?: current()).messenger.asyncResult(command.number("id").toInt())
                        "async_await"->(command.optString("sessionId").takeIf {it.isNotEmpty()}?.let {sessions[it]} ?: current()).messenger.asyncAwait(command.number("id").toInt())
                        "storage_detach"->{
                            current().storage!!.onDetachedFromEngine(current().storageBinding!!);current().storage=null;obj("detached" to true)
                        }
                        // A late drain of an OLD capability must never touch the current row (exact CAS).
                        "stale_drain"->{published()!!.detachedBootstrapDrained(command.text("engineId"),command.text("capability"));snapshot()}
                        "db_path"->obj("path" to File(context.getDatabasePath("standalone_reports.db").parentFile,command.text("name")).path)
                        "counts"->published()?.let {l ->JSONObject().apply {CampaignLedger.tables.forEach {put(it,l.v2Count(it))}}} ?: obj("initialized" to false,"rows" to null)
                        "worker.ready","worker_ready"->{lifecycle=true;serial {current().session.ready(current().task ?: throw ControlError("CompletionMismatch"))}}
                        "worker.finish","worker_finish"->{lifecycle=true;serial {current().session.workerFinish(command.getJSONObject("args"))}}
                        "native_request"->{
                            if(current().session.root==null)current().messenger.invoke("status",obj("protocol" to 2))
                            serial {
                            val a=current().session.root ?: throw ControlError("CompletionUnavailable");val args=command.getJSONObject("args");val method=args.text("businessMethod")
                            current().session.assertOrdinary("stageRequest",obj("ticket" to obj("lane" to controlV2Lane(method))))
                            val result=current().session.boundLedger!!.v2.nativeRequest(a,method,args.getJSONObject("payload"))
                            obj("disposition" to "AcceptedMine","accepted" to true,"grant" to false,"reply" to obj("businessMethod" to method,"result" to result))
                            }
                        }
                        "import_existing_public_key"->{
                            val value=command.getJSONObject("publicKeyJwk")
                            require(controlV2Matches(controlV2Schemas.getJSONObject("existingPublicKeyJwk"),value))
                            java.io.FileOutputStream(File(directory,"recovery-host-public-jwk.json")).use {it.write(canonical(value).toByteArray());it.fd.sync()}
                            obj("imported" to true)
                        }
                        "allocate_sequence"->{obj("current" to runtime.nextSequence(command.text("scopeHash")))}
                        "inject_tx_failure"->{if(command.text("businessMethod")!="releaseStop" || command.text("point")!="before_receipt")throw ControlError("Unsupported");(published() ?: throw ControlError("CompletionUnavailable")).v2.failNextReleaseStopForTest=true;obj("ok" to true)}
                        "restart","golden_reset","golden_action"->throw ControlError("Unsupported") // real restart means a new OS process
                        else->{val method=if(op in setOf("attach","status"))"status" else command.text("method");lifecycle=method in setOf("finishOwnedScope","recoverControl");current().messenger.invoke(method,if(op in setOf("attach","status"))obj("protocol" to 2) else command.getJSONObject("args"))}
                    }
                }catch(error:Exception) {
                    val cause=if(error is java.util.concurrent.ExecutionException)error.cause ?: error else error
                    when (cause) {
                        is HostReplyTimeout -> obj(
                            "harnessError" to "HOST_REPLY_TIMEOUT",
                            "stage" to "awaitChannelReply",
                            "channel" to cause.channel,
                            "method" to cause.method,
                            "waitMs" to cause.waitMs,
                        )
                        is FlutterException -> (cause.details as? Map<*,*>)?.let { JSONObject(it) }
                            ?: controlV2ErrorEnvelope(cause.code, lifecycle)
                        else -> controlV2ErrorEnvelope((cause as? ControlError)?.code ?: "Fault", lifecycle)
                    }
                }
                wire.println(response.toString());wire.flush()
            }
        }finally {
            progress.close()
            sessions.values.forEach {it.channel.detach();it.session.serial.shutdown();it.session.serial.awaitTermination(5,TimeUnit.SECONDS)}
            published()?.db?.close();runtime.inspectionKeyStoreForTest=null;clearStorageHostIo()
            ControlRecoveryIo.processCutForTest=null;CampaignLedger.creationStepForTest=null;afterStorageCall=null
            for(seam in listOf("beginStepForTest","moveStepForTest"))com.fentanest.app_file_storage.TransferQuarantine::class.java.getDeclaredField(seam).apply {isAccessible=true}.set(null,null)
            com.fentanest.app_file_storage.RestartControl.port=null
        }
    }
    /** D221 plan v2 §7.2: `SR_RECOVERY_CUT=<seam>[@n]` halts THIS host process (Runtime.halt, no
     * cleanup) the n-th time the product reaches that named durable step; the reached step and PID
     * go to `SR_RECOVERY_CUT_OUT` first. Only a name crosses this boundary, never a value/verdict. */
    private fun armProcessCut() {
        val spec=System.getenv("SR_RECOVERY_CUT")?.takeIf {it.isNotEmpty()} ?: return
        val out=File(requireNotNull(System.getenv("SR_RECOVERY_CUT_OUT")){"SR_RECOVERY_CUT_OUT"})
        val seam=spec.substringBefore('@');val wanted=spec.substringAfter('@',"1").toInt();require(seam.isNotEmpty() && wanted>=1)
        val seen=java.util.concurrent.atomic.AtomicInteger()
        fun reached(point:String) {
            if(point!=seam || seen.incrementAndGet()!=wanted)return
            java.io.FileOutputStream(out).use {it.write(obj("cutReached" to point,"occurrence" to wanted,"pid" to File("/proc/self").canonicalFile.name.toLong()).toString().toByteArray());it.fd.sync()}
            Runtime.getRuntime().halt(0)
        }
        ControlRecoveryIo.processCutForTest={reached(it)}
        CampaignLedger.creationStepForTest={reached(it)}
        // D274 D2+ request 3 (design v4.5 §2.4 rows): the sharing-restart steps. OWNER's begin steps
        // (`restart_begin_hashed|staged|manifestWritten|committed`), each unit moved (`restart_move_unit@n`), and right
        // after a restart channel call returns (`restart_after_<method>`: transferRestartClaim, transferRestartBegin,
        // transferQuarantineMove, transferQuarantineRecordKeys, transferQuarantineComplete) — before its reply.
        val quarantine=com.fentanest.app_file_storage.TransferQuarantine::class.java
        quarantine.getDeclaredField("beginStepForTest").apply {isAccessible=true}.set(null,{step:String ->reached("restart_begin_$step")})
        quarantine.getDeclaredField("moveStepForTest").apply {isAccessible=true}.set(null,{_:String ->reached("restart_move_unit")})
        afterStorageCall={method ->reached("restart_after_$method")}
        // The original family moves inside OWNER's quarantine through the host syscalls: the cut
        // lands right after a real rename of an original part into this operation's archive.
        val calls=com.fentanest.app_file_storage.NativeStorage.systemCallsForTest!!
        com.fentanest.app_file_storage.NativeStorage.systemCallsForTest=object:com.fentanest.app_file_storage.StorageSystemCalls by calls {
            override fun rename(from:File,to:File) {calls.rename(from,to);if(to.name.contains(".corrupt."))reached("archive_family_renamed")}
        }
    }
    /** Host-only: called after a storage channel call returned, before its reply line. */
    private var afterStorageCall:((String)->Unit)?=null
    private data class HostSession(val session:NativeCompletionSession,val channel:CampaignControlChannel,val messenger:Messenger,val task:String?) {
        // ENGINE-ORPHAN: the same engine's real app_file_storage plugin on the SAME messenger object.
        var storage:com.fentanest.app_file_storage.AppFileStoragePlugin?=null
        var storageBinding:io.flutter.embedding.engine.plugins.FlutterPlugin.FlutterPluginBinding?=null
        var transferAdmission: TransferQuarantine.WorkerAdmission? = null
    }
    private class HostReplyTimeout(val channel: String, val method: String, val waitMs: Long) : Exception()

    private class Messenger(private val capture:(JSONObject,(JSONObject?)->Unit)->Unit):BinaryMessenger {
        private val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>()
        override fun send(channel:String,message:ByteBuffer?){throw AssertionError("outbound")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {
            val call=StandardMethodCodec.INSTANCE.decodeMethodCall(message!!.duplicate().apply {flip()});check(call.method=="completionProgress")
            capture(JSONObject(call.arguments as Map<*,*>)){ack ->callback!!.reply(StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(codec(ack)).apply {flip()})}
        }
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        fun invoke(method:String,args:JSONObject):JSONObject=invokeOn("com.fentanest.mysafetyreport/campaign_control_v2",method,args)
        /** Storage replies are scalars/strings; wrap them so the JSON-lines host can print them. */
        fun invokeStorage(method:String,args:JSONObject):JSONObject {
            val arguments = if (method == "transferQuarantineRecordKeys" && args.opt("keys") is org.json.JSONArray) {
                val bytes = args.getJSONArray("keys")
                val typed = ByteArray(bytes.length()) { index ->
                    val value = bytes.get(index)
                    require(value is Int && value in 0..255) { "invalid byte in keys" }
                    value.toByte()
                }
                args.keys().asSequence().associateWith { if (it == "keys") typed else codec(args.get(it)) }
            } else {
                args
            }
            return try {invokeOn("com.fentanest.app_file_storage/files",method,arguments)}
            catch(e:FlutterException) {obj("storageError" to e.code, "details" to e.details)}
        }
        /** Deferred replies (awaitBootstrapAvailability): send now, collect later without blocking the host. */
        val asyncReplies=java.util.concurrent.ConcurrentHashMap<Int,ByteBuffer>()
        var nextAsync=0
        fun sendAsync(method:String,args:JSONObject):Int {
            return sendAsyncOn("com.fentanest.mysafetyreport/campaign_control_v2", method, args)
        }
        fun sendStorageAsync(method: String, args: JSONObject): Int =
            sendAsyncOn("com.fentanest.app_file_storage/files", method, args)

        private fun sendAsyncOn(channel: String, method: String, args: JSONObject): Int {
            val id=++nextAsync
            val encoded=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,codec(args)));encoded.flip()
            handlers.getValue(channel).onMessage(encoded){reply ->reply!!.flip();asyncReplies[id]=reply}
            return id
        }
        fun storageAsyncResult(id: Int, await: Boolean): JSONObject {
            val until = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(if (await) 20_000 else 100)
            while (asyncReplies[id] == null && System.nanoTime() < until) {
                shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(5)
            }
            val reply = asyncReplies[id] ?: return if (await) obj("timeout" to true) else obj("pending" to true)
            return try { obj("value" to StandardMethodCodec.INSTANCE.decodeEnvelope(reply.duplicate())) }
            catch (error: FlutterException) { obj("storageError" to error.code, "details" to error.details) }
        }
        fun asyncResult(id:Int):JSONObject {
            repeat(20) {shadowOf(Looper.getMainLooper()).idle();Thread.sleep(5)}
            val reply=asyncReplies[id] ?: return obj("pending" to true)
            return try {val value=StandardMethodCodec.INSTANCE.decodeEnvelope(reply.duplicate());JSONObject(value as Map<*,*>)}
            catch(e:FlutterException) {obj("code" to e.code)}
        }
        /** A reply the caller expects to be DELIVERED: wait until it arrives (the wake of an awaited availability is
         * delivered asynchronously after the committed removal). The 20 s bound only detects a hang and reports it as
         * {"timeout":true}; it never turns a missing reply into a value. [asyncResult] stays the snapshot read. */
        fun asyncAwait(id:Int):JSONObject {
            val until=System.nanoTime()+TimeUnit.SECONDS.toNanos(20)
            while(asyncReplies[id]==null && System.nanoTime()<until){shadowOf(Looper.getMainLooper()).idle();Thread.sleep(5)}
            if(asyncReplies[id]==null)return obj("timeout" to true)
            return asyncResult(id)
        }
        fun invokeOn(name:String,method:String,args:Any?):JSONObject {
            val encoded=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,codec(args)));encoded.flip();val responses=LinkedBlockingQueue<ByteBuffer>()
            handlers.getValue(name).onMessage(encoded){reply ->reply!!.flip();responses.add(reply)}
            val waitMs = 20_000L
            val until = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(waitMs)
            while (System.nanoTime() < until) {
                shadowOf(Looper.getMainLooper()).idle()
                val response = responses.poll(5, TimeUnit.MILLISECONDS) ?: continue
                val value: Any? = StandardMethodCodec.INSTANCE.decodeEnvelope(response)
                return when (value) {
                    null -> JSONObject().put("value", JSONObject.NULL)
                    is Map<*, *> -> JSONObject(value)
                    else -> JSONObject().put("value", JSONObject.wrap(value) ?: JSONObject.NULL)
                }
            }
            throw HostReplyTimeout(name, method, waitMs)
        }
    }
}
