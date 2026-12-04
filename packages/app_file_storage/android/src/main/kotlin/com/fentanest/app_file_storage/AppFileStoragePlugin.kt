package com.fentanest.app_file_storage

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import java.util.concurrent.Executors

class AppFileStoragePlugin : FlutterPlugin, ActivityAware, PluginRegistry.ActivityResultListener {
    private lateinit var app: android.content.Context
    private lateinit var channel: MethodChannel
    private var activity: Activity? = null
    private var activityBinding: ActivityPluginBinding? = null
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var pending: Pair<MethodChannel.Result, File>? = null
    private val ownedActivities = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    private val ownedStaging = java.util.concurrent.ConcurrentHashMap.newKeySet<String>()
    @Volatile private var detached = false
    /** This engine's identity for its DB leases; released when the engine is destroyed. */
    private val databaseOwner = java.util.UUID.randomUUID().toString()
    private val requestCode = 9161
    companion object { private val databaseChannels=java.util.concurrent.CopyOnWriteArraySet<MethodChannel>() }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        detached = false
        app = binding.applicationContext
        // Complete the process's orphan sweep before any channel can reply.
        StartupPartCleanup.process.ensure(app)
        channel = MethodChannel(binding.binaryMessenger, "com.fentanest.app_file_storage/files")
        databaseChannels.add(channel)
        // ENGINE-ORPHAN B1: the engine's own BinaryMessenger object proves which control attachment this owner is.
        DatabaseBridge.attach(databaseOwner, binding.binaryMessenger, TransferQuarantine.trackConstructingWorkerDrain())
        OwnerTransferEvidence.install()
        channel.setMethodCallHandler { call, result ->
            if (call.method == "getAndroidSdkInt") { result.success(Build.VERSION.SDK_INT); return@setMethodCallHandler }
            if (call.method == "transferAwaitCommunityFence") {
                try {
                    TransferQuarantine.awaitCommunityFence(binding.binaryMessenger, call.arguments) { state ->
                        main.post { result.success(if (detached) "detached" else state) }
                    }
                } catch (error: ChannelArgumentsInvalid) {
                    result.error("CHANNEL_ARGUMENTS", null, error.key)
                }
                return@setMethodCallHandler
            }
            if (call.method == "beginPrivateActivity" || call.method == "endPrivateActivity") {
                try {
                    if (call.method == "beginPrivateActivity") {
                        val token = PrivateFiles.beginActivity(app, call.argument<String>("path")!!)
                        ownedActivities.add(token)
                        if (detached) { PrivateFiles.endActivity(token); ownedActivities.remove(token) }
                        result.success(token)
                    } else {
                        val token = call.argument<String>("token")!!
                        if (ownedActivities.remove(token)) PrivateFiles.endActivity(token)
                        result.success(null)
                    }
                } catch (_: Exception) { result.error("FILE_STORAGE", "저장할 위치를 확인하지 못했어요.", null) }
                return@setMethodCallHandler
            }
            if (call.method == "publish" && call.argument<Boolean>("pickLocation") == true) {
                try {
                    val current = activity
                    check(call.argument<Boolean>("interactive") == true && current != null && !current.isFinishing)
                    check(pending == null) { "저장 위치를 선택 중이에요." }
                    val source = if (call.argument<Boolean>("databaseOnly") == true) PublicFiles.databaseSource(app, call.argument<String>("path") ?: "") else PublicFiles.source(app, call.argument<String>("path") ?: "")
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(source.extension) ?: "application/octet-stream"
                        putExtra(Intent.EXTRA_TITLE, source.name)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                    }
                    pending = result to source
                    current.startActivityForResult(intent, requestCode)
                } catch (_: Exception) {
                    pending = null
                    result.error("PICKER", "저장 위치를 열지 못했어요.", null)
                }
                return@setMethodCallHandler
            }
            worker.execute {
                try {
                    val value: Any? = if (call.method in setOf("dbCheckExclusiveOpen","dbIdentity","dbResolve","dbConnect","dbDrain","dbExchange","dbWrite","dbCheck","dbRelease","dbValidateFile","dbTag","dbOwner","dbDetachedOwners","dbReferencedHosts","dbReclaimClaim","dbReclaimDone","dbReclaimResult","dbReclaimFinish","dbExchangeAdopt","dbBorrow","dbPublishNoReplace","dbNoBackupRoot","dbEnsureDatabaseParent")) {
                        val value = DatabaseBridge.call(app,call.method,requireArgumentMap(call.method,call.arguments),databaseOwner)
                        if(call.method=="dbDrain") main.post { databaseChannels.filter { it !== channel }.forEach { it.invokeMethod("databaseDrain",mapOf("path" to call.argument<String>("path"))) } }
                        value
                    } else if (call.method.startsWith("transfer")) {
                        // optlink-4.9.1 F6 T2/T3: transferred-in evidence and the shared family quarantine.
                        TransferQuarantine.call(app, call.method, call.arguments, binding.binaryMessenger) { !detached }
                    } else when (call.method) {
                        "recordPersonalLoginScheduleFailure" -> {
                            require(call.arguments == null)
                            PersonalLoginWork.record(app, "registration", "schedule_registration_failed")
                            true
                        }
                        "cleanupLegacyRaw" -> { PublicFiles.cleanupLegacyRaw(app, call.argument<String>("folder")!!); null }
                        "ensurePrivateDirectory" -> { PrivateFiles.ensureDirectory(app, call.argument<String>("path")!!); null }
                        "holdExclusiveLock" -> PrivateFiles.holdExclusive(app, call.argument<String>("path")!!, binding.binaryMessenger)
                        "verifyExclusiveLock" -> { PrivateFiles.verifyHold(call.argument<String>("id")!!); null }
                        "releaseExclusiveLock" -> { PrivateFiles.releaseHold(call.argument<String>("id")!!); null }
                        "createPrivateTemp" -> {
                            val directory = PrivateFiles.temp(app, call.argument<String>("path")!!, call.argument<String>("prefix")!!)
                            ownedStaging.add(directory.path)
                            if (detached) { PrivateFiles.releaseStaging(listOf(directory.path)); ownedStaging.remove(directory.path) }
                            directory.path
                        }
                        "movePrivate" -> { PrivateFiles.move(app, File(call.argument<String>("source")!!), call.argument<String>("path")!!); null }
                        "removePrivateIfInactive" -> PrivateFiles.removeIfInactive(app, call.argument<String>("path")!!, call.argument<Boolean>("recursive") == true)
                        "removeManaged" -> { ManagedFiles.remove(app, call.argument<String>("path")!!, call.argument<String>("folder")!!); null }
                        "removePrivate" -> {
                            try { PrivateFiles.remove(app, call.argument<String>("path")!!, call.argument<Boolean>("recursive") == true) }
                            finally { ownedStaging.removeIf { !PrivateFiles.isStagingActive(it) } }
                            null
                        }
                        "commitOwnerCredentials" -> {
                            OwnerCredentialDurability.commit(
                                app,
                                call.argument<String>("namespace"),
                                call.argument<Boolean>("includeOwnerPreferences") == true,
                            )
                            null
                        }
                        "writePrivate" -> { PrivateFiles.write(app, call.argument<String>("path")!!, call.argument<ByteArray>("bytes")!!, call.argument<Boolean>("recoverRawTmp") == true); null }
                        "copyPrivate" -> { PrivateFiles.copy(app, File(call.argument<String>("source")!!), call.argument<String>("path")!!); null }
                        "publish" -> PublicFiles.publish(app, (if (call.argument<Boolean>("databaseOnly") == true) PublicFiles.databaseSource(app, call.argument<String>("path") ?: "") else PublicFiles.source(app, call.argument<String>("path") ?: "")),
                            call.argument<String>("filename") ?: "", call.argument<String>("directory") ?: "", call.argument<Boolean>("replaceOwnedAutomatic") == true)
                        else -> { main.post { result.notImplemented() }; return@execute }
                    }
                    main.post { result.success(value) }
                } catch (error: RecoverySourceFailure) {
                    main.post { result.error("RECOVERY_SOURCE", null, error.kind.name) }
                } catch (error: Exception) {
                    // Busy carries who holds the leases (kinds/ages only, no paths or ids) so the next stuck
                    // report names the holder: self / other live engine / detached engine.
                    // A publication refusal is a typed value (every byte preserved), not a generic failure.
                    if (error is PublishRefused) { main.post { result.error("PUBLISH_REFUSED", "파일을 저장하지 못했어요.", error.code) }; return@execute }
                    // D274 I0-4 (v4.2a 6e): a refused cold owner claim is a typed value; its reason is the details.
                    if (error is RestartClaimRefused) { main.post { result.error("RESTART_CLAIM_REFUSED", null, error.reason) }; return@execute }
                    // Exclusive-hold outcomes are typed values (the guard refuses with them), not generic failures.
                    if (error is PrivateFiles.HoldBusy) { main.post { result.error("HOLD_BUSY", "파일을 사용 중이에요.", null) }; return@execute }
                    if (error is PrivateFiles.HoldChanged) { main.post { result.error("HOLD_CHANGED", "파일이 바뀌었어요.", null) }; return@execute }
                    // The original failure kind is never dropped: every other error names its method and exception
                    // class (no message — it may hold paths), and the same goes to logcat for the device diagnosis.
                    val cause: Map<String, Any?> = mapOf("method" to call.method, "error" to error.javaClass.name) +
                        (if (error is ChannelArgumentsInvalid) mapOf("argument" to error.key) else emptyMap())
                    android.util.Log.w("AppFileStorage", "method=${call.method} error=${error.javaClass.name}")
                    val details: Any? = if (error is DatabaseCoordinator.Busy) runCatching { DatabaseBridge.holders(databaseOwner) + mapOf("range" to error.range, "method" to call.method) }.getOrNull() else cause
                    main.post { result.error(if (error is DatabaseCoordinator.Busy) "DATABASE_BUSY" else if (error is ChannelArgumentsInvalid) "CHANNEL_ARGUMENTS" else if (error is OwnedAutomaticFiles.Unavailable) "AUTO_EXPORT_REQUIRES_REMOVAL" else if (error is PublicFiles.LocationRequired) "EXPORT_LOCATION_REQUIRED" else "FILE_STORAGE", "파일을 저장하지 못했어요.", details) }
                }
            }
        }
    }

    override fun onActivityResult(request: Int, code: Int, data: Intent?): Boolean {
        if (request != requestCode) return false
        val operation = pending ?: return true
        pending = null
        val uri = data?.data
        if (code != Activity.RESULT_OK || uri == null) { operation.first.success(null); return true }
        worker.execute {
            try {
                PickedFiles.publish(app, operation.second, uri)
                try {
                    val flags = (data?.flags ?: 0) and (Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                    if (flags != 0) app.contentResolver.takePersistableUriPermission(uri, flags)
                } catch (_: Exception) { /* Some providers grant only temporary access. */ }
                var name = operation.second.name
                app.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) name = it.getString(0) ?: name
                }
                val result = mapOf("uri" to uri.toString(), "filename" to name, "location" to "선택한 폴더", "downloads" to false)
                main.post { operation.first.success(result) }
            } catch (error: Exception) {
                val cleaned = error !is PickedFiles.CleanupRequired
                main.post { operation.first.error(if (cleaned) "FILE_STORAGE" else "CLEANUP_REQUIRED",
                    if (cleaned) "파일을 저장하지 못했어요." else "파일을 저장하지 못했어요. 선택한 폴더에 미완료 파일이 남았는지 확인해 주세요.", null) }
            }
        }
        return true
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity; activityBinding = binding; binding.addActivityResultListener(this)
    }
    override fun onDetachedFromActivityForConfigChanges() { activityBinding?.removeActivityResultListener(this); activityBinding = null; activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        pending?.first?.success(null); pending = null
    }
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        detached = true
        TransferQuarantine.detachForeground(binding.binaryMessenger)
        databaseChannels.remove(channel)
        channel.setMethodCallHandler(null)
        ownedActivities.forEach { PrivateFiles.endActivity(it) }
        ownedActivities.clear()
        PrivateFiles.releaseStaging(ownedStaging.toList())
        ownedStaging.clear()
        // Not a close ACK: leases stay held (see DatabaseBridge). Record what this engine leaves
        // behind, after any DB call it already queued, so the next Busy names the holder.
        DatabaseBridge.detachAfterQueue(worker, databaseOwner) { orphaned ->
            if (orphaned != 0) android.util.Log.i("SR_U2", "{\"v\":1,\"event\":\"dbLease\",\"stage\":\"engine_detached\",\"orphaned\":$orphaned}")
            TransferQuarantine.detachForeground(binding.binaryMessenger, fileQueueDrained = orphaned >= 0)
        }
        worker.shutdown()
    }
}
