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
    private val requestCode = 9161

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        app = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "com.fentanest.app_file_storage/files")
        channel.setMethodCallHandler { call, result ->
            if (call.method == "getAndroidSdkInt") { result.success(Build.VERSION.SDK_INT); return@setMethodCallHandler }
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
                    val value: Any? = when (call.method) {
                        "cleanupLegacyRaw" -> { PublicFiles.cleanupLegacyRaw(app, call.argument<String>("folder")!!); null }
                        "ensurePrivateDirectory" -> { PrivateFiles.ensureDirectory(app, call.argument<String>("path")!!); null }
                        "createPrivateTemp" -> PrivateFiles.temp(app, call.argument<String>("path")!!, call.argument<String>("prefix")!!).path
                        "removePrivate" -> { PrivateFiles.remove(app, call.argument<String>("path")!!, call.argument<Boolean>("recursive") == true); null }
                        "writePrivate" -> { PrivateFiles.write(app, call.argument<String>("path")!!, call.argument<ByteArray>("bytes")!!, call.argument<Boolean>("recoverRawTmp") == true); null }
                        "copyPrivate" -> { PrivateFiles.copy(app, File(call.argument<String>("source")!!), call.argument<String>("path")!!); null }
                        "publish" -> PublicFiles.publish(app, (if (call.argument<Boolean>("databaseOnly") == true) PublicFiles.databaseSource(app, call.argument<String>("path") ?: "") else PublicFiles.source(app, call.argument<String>("path") ?: "")),
                            call.argument<String>("filename") ?: "", call.argument<String>("directory") ?: "")
                        else -> { main.post { result.notImplemented() }; return@execute }
                    }
                    main.post { result.success(value) }
                } catch (error: Exception) {
                    main.post { result.error(if (error is PublicFiles.LocationRequired) "EXPORT_LOCATION_REQUIRED" else "FILE_STORAGE", "파일을 저장하지 못했어요.", null) }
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
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) { channel.setMethodCallHandler(null); worker.shutdown() }
}
