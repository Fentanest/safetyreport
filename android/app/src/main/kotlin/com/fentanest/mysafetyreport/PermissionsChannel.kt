package com.fentanest.mysafetyreport

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * 앱 제어 채널 — 기기 정보·알림·처리 보관함·동기화 Foreground Service·내보내기·알림 탭 이동.
 * 액티비티 생명주기와 얽힌 콜백(ActivityResult·SharedPreferences 리스너·서비스 정지 통지)을 이 클래스가 들고 있다.
 */
class PermissionsChannel(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val onRefreshQuickActions: () -> Unit,
) {
    private val channel = MethodChannel(messenger, CHANNEL)
    private val notifIdGen = AtomicInteger(3000)
    private val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private var exportResult: MethodChannel.Result? = null
    private var exportSource: java.io.File? = null
    private val accessChanged = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == "flutter.community_access_revision_v1" || key == ClientGateGuard.PROCESSING_IDENTITY) {
            Handler(Looper.getMainLooper()).post {
                channel.invokeMethod("communityAccessChanged", null)
            }
        }
    }
    /**
     * 아직 Dart 가 받지 못한 알림 탭 이동 요청. Dart 처리기가 없으면(notImplemented) 지우지 않고,
     * Dart 가 `dartReady` 를 보내면 다시 보낸다. Dart 는 메인 화면이 붙을 때까지 요청을 보관한다.
     */
    private var pendingNav: Map<String, Any>? = null
    private var pendingNavInFlight = false
    private var syncStoppedListener: ((String, String) -> Unit)? = null

    init {
        prefs.registerOnSharedPreferenceChangeListener(accessChanged)
        syncStoppedListener = { owner, reason ->
            channel.invokeMethod("syncFgsStopped", mapOf("owner" to owner, "reason" to reason))
        }
        SyncForegroundService.stoppedListener = syncStoppedListener
        channel.setMethodCallHandler(::onMethodCall)
    }

    /** 보류한 이동 요청을 채우고 바로 보낸다. 500ms 뒤 한 번 더 시도해도 이미 보냈으면 아무 일 없다. */
    fun enqueuePendingNav(nav: Map<String, Any>) {
        pendingNav = nav
        // 바로 보낸다 — 500ms 뒤에만 보내면 앱 복귀 처리(변경 결과 시트·SnackBar)가 먼저 떠
        // 누른 알림의 상세를 가린다. Dart 처리기가 아직 없으면 notImplemented 로 돌아와 요청을 지우지 않고,
        // dartReady 때 다시 보낸다.
        deliverPendingNav()
        Handler(Looper.getMainLooper()).postDelayed({
            deliverPendingNav()
        }, 500)
    }

    internal fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {

            "getAndroidSdkInt" -> result.success(Build.VERSION.SDK_INT)

            "publishDbExport" -> {
                try {
                    val source = DbExportLocation.source(activity, call.argument<String>("path") ?: "")
                    val filename = call.argument<String>("filename") ?: source.name
                    if (call.argument<Boolean>("pickLocation") != true) {
                        Thread {
                            try {
                                val data = DbExportLocation.publish(activity, source, filename,
                                    call.argument<String>("directory") ?: "")
                                activity.runOnUiThread { result.success(data) }
                            } catch (e: Exception) { activity.runOnUiThread {
                                result.error(if (e is com.fentanest.app_file_storage.PublicFiles.LocationRequired) "EXPORT_LOCATION_REQUIRED" else "DB_EXPORT", "파일을 저장하지 못했어요.", null)
                            } }
                        }.start()
                    } else {
                        check(exportResult == null) { "저장 위치를 선택 중입니다." }
                        exportResult = result; exportSource = source
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/octet-stream"
                            putExtra(Intent.EXTRA_TITLE, filename)
                        }
                        activity.startActivityForResult(intent, EXPORT_REQUEST)
                    }
                } catch (e: Exception) {
                    exportResult = null; exportSource = null
                    result.error("DB_EXPORT", e.message, null)
                }
            }
            "openDbExport" -> result.success(DbExportLocation.open(activity,
                android.net.Uri.parse(call.argument<String>("uri") ?: ""),
                call.argument<Boolean>("downloads") == true,
                call.argument<String>("action") ?: "location"))
            "notifyDbExport" -> {
                try {
                    @Suppress("UNCHECKED_CAST")
                    DbExportLocation.notifyCompleted(activity, call.arguments as Map<String, Any>)
                    result.success(null)
                } catch (e: Exception) { result.error("DB_NOTIFY", e.message, null) }
            }

            "getDeviceName" -> {
                val configured = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N_MR1) {
                    Settings.Global.getString(activity.contentResolver, Settings.Global.DEVICE_NAME)
                } else null
                result.success(configured?.takeIf { it.isNotBlank() } ?: Build.MODEL)
            }

            // 버그 제보 양식용: 제조사 모델명과 OS 버전만. 사용자가 붙인 기기 이름(getDeviceName)은 공개 게시판에 넣지 않는다.
            "getDeviceModel" -> {
                result.success(mapOf("model" to Build.MODEL, "release" to Build.VERSION.RELEASE))
            }

            // ── 알림 리스너 권한 ────────────────────────────────────
            "isNotificationListenerEnabled" -> {
                val flat = Settings.Secure.getString(
                    activity.contentResolver,
                    "enabled_notification_listeners"
                )
                result.success(flat != null && flat.contains(activity.packageName))
            }
            "openNotificationListenerSettings" -> {
                activity.startActivity(
                    Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                result.success(null)
            }

            "processingInboxPut", "processingInboxRead", "processingInboxAck" -> {
                Thread {
                    try {
                        val inbox = ProcessingInboxStore.get(activity)
                        val value: Any? = when (call.method) {
                            "processingInboxPut" -> {
                                val prefix = "flutter." + (call.argument<String>("prefix") ?: "")
                                inbox.put(prefix, call.argument<String>("value") ?: throw IllegalArgumentException("missing value"), scope = inbox.scope(prefs, prefix))
                            }
                            "processingInboxRead" -> {
                                check(!NativeProcessingRecovery.required(activity)) { "processing recovery required" }
                                inbox.read(prefs, "flutter." + (call.argument<String>("prefix") ?: ""), call.argument<List<String>>("mirrors") ?: emptyList(), call.argument<String>("owner") ?: throw IllegalArgumentException("missing owner"), call.argument<List<String>>("prefer") ?: emptyList())
                            }
                            else -> { inbox.acknowledge((call.argument<List<String>>("keys") ?: emptyList()).map { "flutter.$it" }, call.argument<String>("owner") ?: throw IllegalArgumentException("missing owner")); true }
                        }
                        activity.runOnUiThread { result.success(value) }
                    } catch (_: Exception) {
                        activity.runOnUiThread { result.error("PROCESSING_INBOX_FAILED", "처리 대기 자료를 확인하지 못했습니다.", null) }
                    }
                }.start()
            }

            "showNotification" -> {
                if ((call.argument<String>("event_type") ?: "").startsWith("user_action_")) {
                    NativeUserAction.publish(activity, org.json.JSONObject(call.arguments as Map<*, *>))
                    result.success(null)
                    return
                }
                val title = call.argument<String>("title") ?: "알림"
                val body  = call.argument<String>("body")  ?: ""
                val navTab = call.argument<Int>("nav_tab")
                val navSubTab = call.argument<Int>("nav_subtab")
                val eventType = call.argument<String>("event_type")
                val payloadJson = call.argument<String>("payload_json")
                showLocalNotification(title, body, navTab, navSubTab, eventType, payloadJson)
                result.success(null)
            }

            // 앱에서 읽은 신고·중복군의 시스템 알림을 지운다(all=true 면 결과·변경 알림 전부).
            "cancelChangeNotifications" -> {
                val reports = call.argument<List<String>>("report_numbers") ?: emptyList()
                val groups = call.argument<List<String>>("group_ids") ?: emptyList()
                val all = call.argument<Boolean>("all") ?: false
                result.success(NativeNotifications.cancelRead(activity, reports, groups, all))
            }

            "refreshQuickActions" -> {
                onRefreshQuickActions()
                result.success(true)
            }

            // Dart 루트 처리기가 걸렸다 — 보류한 알림 탭 이동 요청을 보낸다.
            "dartReady" -> {
                result.success(true)
                deliverPendingNav()
            }

            // ── 동기화 Foreground Service 제어 ─────────────────────
            // Flutter 가 ref counting 관리. 첫 start / 마지막 stop 만 호출됨.
            "startSyncFgs" -> {
                try {
                    val message = call.argument<String>("message") ?: "동기화 진행 중..."
                    val owner = call.argument<String>("owner") ?: throw IllegalArgumentException("missing owner")
                    val handler = Handler(Looper.getMainLooper())
                    val replied = AtomicBoolean(false)
                    val timeout = Runnable { if (replied.compareAndSet(false, true)) result.error("SYNC_FGS_START_FAILED", "서비스 시작 확인 시간 초과", null) }
                    val receipt = object : android.os.ResultReceiver(handler) {
                        override fun onReceiveResult(code: Int, data: android.os.Bundle?) {
                            if (!replied.compareAndSet(false, true)) return
                            handler.removeCallbacks(timeout)
                            if (code == 1) result.success(true) else result.error("SYNC_FGS_START_FAILED", "서비스 시작 실패", null)
                        }
                    }
                    val intent = Intent(activity, SyncForegroundService::class.java).apply {
                        action = SyncForegroundService.ACTION_START
                        putExtra(SyncForegroundService.EXTRA_MESSAGE, message)
                        putExtra(SyncForegroundService.EXTRA_OWNER, owner)
                        putExtra(SyncForegroundService.EXTRA_RECEIPT, receipt)
                    }
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        activity.startForegroundService(intent)
                    } else {
                        activity.startService(intent)
                    }
                    handler.postDelayed(timeout, 5_000L)
                } catch (e: Exception) {
                    result.error("SYNC_FGS_START_FAILED", e.message, null)
                }
            }
            // 진행 중인 FGS 알림의 문구·진행률만 바꾼다(신고 내역 다시 불러오기 진행 표시). 서비스를 새로 시작하지 않는다.
            "updateSyncFgs" -> {
                try {
                    val owner = call.argument<String>("owner")
                    val updated = owner != null && SyncForegroundService.update(
                        activity,
                        owner,
                        call.argument<String>("title"),
                        call.argument<String>("message") ?: "",
                        call.argument<Int>("current"),
                        call.argument<Int>("total"),
                    )
                    result.success(updated)
                } catch (e: Exception) {
                    result.error("SYNC_FGS_UPDATE_FAILED", e.javaClass.simpleName, null)
                }
            }
            "stopSyncFgs" -> {
                try {
                    val owner = call.argument<String>("owner")
                    if (owner == SyncForegroundService.activeOwner) activity.stopService(Intent(activity, SyncForegroundService::class.java))
                    result.success(true)
                } catch (e: Exception) {
                    result.error("SYNC_FGS_STOP_FAILED", e.javaClass.simpleName, null)
                }
            }

            else -> result.notImplemented()
        }
    }

    /** 내보내기 결과. 처리했으면 true. */
    @Suppress("DEPRECATION")
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != EXPORT_REQUEST) return false
        val result = exportResult ?: return false
        val source = exportSource
        exportResult = null; exportSource = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null || source == null) { result.success(null); return true }
        Thread {
            try {
                com.fentanest.app_file_storage.PickedFiles.publish(activity, source, uri, createdByUs = false)
                try {
                    val read = data.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION != 0
                    val write = data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION != 0
                    if (read && write) activity.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                    else if (read) activity.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    else if (write) activity.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                } catch (_: Exception) { }
                var filename = source.name
                activity.contentResolver.query(uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) filename = it.getString(0)
                }
                val saved = mapOf("uri" to uri.toString(), "filename" to filename, "location" to "선택한 문서 위치: $uri", "downloads" to false)
                activity.runOnUiThread { result.success(saved) }
            } catch (e: Exception) {
                activity.runOnUiThread { result.error("DB_EXPORT", e.message, null) }
            }
        }.start()
        return true
    }

    fun dispose(shouldDestroyEngineWithHost: Boolean) {
        prefs.unregisterOnSharedPreferenceChangeListener(accessChanged)
        if (SyncForegroundService.stoppedListener === syncStoppedListener) {
            if (shouldDestroyEngineWithHost) {
                SyncForegroundService.activeOwner?.let { owner -> syncStoppedListener?.invoke(owner, "engine_destroyed") }
                activity.stopService(Intent(activity, SyncForegroundService::class.java))
            }
            SyncForegroundService.stoppedListener = null
        }
        syncStoppedListener = null
        channel.setMethodCallHandler(null)
        pendingNav = null
        exportResult = null
        exportSource = null
    }

    /** 보류한 이동 요청을 Dart 로 보낸다. Dart 가 받았을 때(success/error)만 지운다. 메인 스레드에서 부른다. */
    private fun deliverPendingNav() {
        val nav = pendingNav ?: return
        if (pendingNavInFlight) return
        pendingNavInFlight = true
        channel.invokeMethod("navigateToTab", nav, object : MethodChannel.Result {
            override fun success(result: Any?) = onNavDelivered(nav)
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = onNavDelivered(nav)
            override fun notImplemented() {
                // Dart 처리기가 아직 없다 — dartReady 를 기다린다.
                pendingNavInFlight = false
            }
        })
    }

    private fun onNavDelivered(nav: Map<String, Any>) {
        pendingNavInFlight = false
        if (pendingNav === nav) {
            pendingNav = null
        } else {
            // 보내는 사이 새 요청이 들어왔다.
            deliverPendingNav()
        }
    }

    private fun showLocalNotification(
        title: String,
        body: String,
        navTab: Int? = null,
        navSubTab: Int? = null,
        eventType: String? = null,
        payloadJson: String? = null,
    ) {
        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val openIntent = activity.packageManager.getLaunchIntentForPackage(activity.packageName)?.apply {
            data = android.net.Uri.parse("mysafetyreport://notification/app/${java.util.UUID.randomUUID()}")
            if (navTab != null) putExtra("nav_tab", navTab)
            if (navSubTab != null) putExtra("nav_subtab", navSubTab)
            if (!eventType.isNullOrEmpty()) putExtra("nav_event_type", eventType)
            if (!payloadJson.isNullOrEmpty()) putExtra("nav_payload_json", payloadJson)
        }
        val pi = PendingIntent.getActivity(
            activity, notifIdGen.get(), openIntent ?: Intent(),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notif = NativeNotifications.builder(activity, NOTIF_CHANNEL_APP)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setSmallIcon(R.drawable.ic_stat_logo)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()
        val changeTag = NativeNotifications.changeTag(payloadJson)
        val requestCode = notifIdGen.getAndIncrement()
        if (changeTag != null) nm.notify(changeTag, NativeNotifications.CHANGE_NOTIF_ID, notif)
        else nm.notify("app", requestCode, notif)
    }

    companion object {
        const val CHANNEL = "com.fentanest.mysafetyreport/permissions"
        const val NOTIF_CHANNEL_APP = "app_push_v2"
        private const val PREFS_NAME = "FlutterSharedPreferences"
        private const val EXPORT_REQUEST = 9136
    }
}
