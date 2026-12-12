package com.fentanest.mysafetyreport

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Log
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AppExitActivity() {
    override fun attachBaseContext(base: Context) { super.attachBaseContext(StorageContextHooks.wrap(base)) }
    private val PREFS_NAME = "FlutterSharedPreferences"
    private val PREF_APP_MODE = "flutter.appMode"
    private val PREF_STANDALONE_USERNAME = "flutter.standaloneUsername"
    private val PREF_STANDALONE_DEMO_MODE = "flutter.standaloneDemoMode"
    private val QUICK_ACTION_ID = "mode_primary_action"
    private val EVENT_QUICK_SYNC = "quick_sync"
    private val EVENT_QUICK_CRAWL = "quick_crawl"
    private var fileExportChannel: FileExportChannel? = null
    private var communityAuthChannel: CommunityAuthChannel? = null
    private var secureStorageChannel: SecureStorageChannel? = null
    private var permissionsChannel: PermissionsChannel? = null
    /** Flutter 엔진이 만들어지기 전에 받은 알림 탭 이동 요청. 채널이 생기면 그때 넘긴다. */
    private var initialPendingNav: Map<String, Any>? = null

    override fun onDestroy() {
        fileExportChannel?.dispose()
        fileExportChannel = null
        communityAuthChannel?.dispose()
        communityAuthChannel = null
        secureStorageChannel?.dispose()
        secureStorageChannel = null
        permissionsChannel?.dispose(shouldDestroyEngineWithHost())
        permissionsChannel = null
        super.onDestroy()
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        // Flutter 엔진 시작 전에 손상된 SharedPreferences 정리.
        // (Flutter 가 SharedPreferences.getInstance() 호출 시 getAllPrefs() 가
        // 내부적으로 실행되는데, 손상된 List 항목이 있으면 StreamCorruptedException
        // 으로 모든 prefs 읽기 실패 → 로그인 풀림.)
        cleanupCorruptedPrefs()
        // 커뮤니티 로그인 복귀 링크는 Flutter 가 intent 를 읽기 전에 꺼내고 intent 에서 지운다.
        // savedInstanceState 가 있으면(프로세스 복원) 시스템이 옛 intent 를 다시 준 것이므로 받지 않는다.
        CommunityAuthChannel.captureLink(intent, isRestore = savedInstanceState != null)
        // Android 15+ 기본 edge-to-edge 와 이전 버전 호환을 위해
        // 시스템 바 인셋만 직접 열고, AndroidX edge-to-edge 백포트의
        // deprecated system bar color 호출 경로는 피한다.
        WindowCompat.setDecorFitsSystemWindows(window, false)
        super.onCreate(savedInstanceState)
        LegacyClientCleanup.cleanupIfNeeded(this)
        configureSystemBarAppearance()
        createAppNotifChannel()
        updateAppShortcuts()
        // 앱이 종료 상태에서 알림 탭으로 실행된 경우 처리. 최근 앱 목록 복원·프로세스 재생성은 알림 탭을
        // 다시 실행하지 않는다 — 커뮤니티 링크와 같은 규칙.
        intent?.let {
            val fromHistory = (it.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
            if (savedInstanceState == null && !fromHistory) handleNavIntent(it) else dropNavExtras(it)
        }
    }

    private fun configureSystemBarAppearance() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
        }

        val isLightTheme =
            (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) !=
                Configuration.UI_MODE_NIGHT_YES
        WindowInsetsControllerCompat(window, window.decorView).apply {
            isAppearanceLightStatusBars = isLightTheme
            isAppearanceLightNavigationBars = isLightTheme
        }
    }

    /**
     * v1 (LIST_IDENTIFIER prefix + JSON) 형식으로 저장된 standalone_pending_reports 를
     * CSV String 형식으로 마이그레이션.
     *
     * v1 형식은 Flutter 의 LegacyPlugin 이 List 로 인식해 Java deserialize 시도 →
     * JSON 데이터를 Java stream 으로 못 읽어 StreamCorruptedException 발생 →
     * getAll() 전체 실패. 우리가 쓴 JSON 은 Kotlin 에서는 파싱 가능하므로
     * 신고번호를 보존하면서 CSV 로 변환.
     */
    private fun cleanupCorruptedPrefs() {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        val key = "flutter.standalone_pending_reports"
        val flutterListPrefix = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu"
        val raw = prefs.getString(key, null) ?: return
        if (!raw.startsWith(flutterListPrefix)) return  // 이미 CSV 또는 빈 값

        try {
            val arr = org.json.JSONArray(raw.substring(flutterListPrefix.length))
            val list = mutableListOf<String>()
            for (i in 0 until arr.length()) {
                val value = arr.get(i)
                check(value is String && value.isNotEmpty() && !value.contains(','))
                list.add(value)
            }
            NativeProcessingRecovery.quarantine(this, raw)
            check(prefs.edit().putString(key, list.joinToString(",")).commit())
        } catch (_: Exception) {
            // getAll cannot decode this entry. Remove it only after a durable
            // private copy and an explicit recovery flag, never replace by empty.
            try {
                NativeProcessingRecovery.quarantine(this, raw)
                NativeProcessingRecovery.mark(this)
                check(prefs.edit().remove(key).commit())
            } catch (_: Exception) {
                Log.w("ProcessingRecovery", "legacy queue retained; quarantine not confirmed")
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        val isCommunityLink = CommunityAuthChannel.captureLink(intent, isRestore = false)
        super.onNewIntent(intent)
        setIntent(intent)
        if (isCommunityLink) {
            communityAuthChannel?.notifyLinkIfReady()
        }
        handleNavIntent(intent)
    }

    private fun dropNavExtras(intent: Intent) {
        listOf(
            "db_export_uri", "db_export_downloads", "db_export_filename", "db_export_location",
            "nav_tab", "nav_subtab", "nav_event_type", "nav_payload_json",
        ).forEach { intent.removeExtra(it) }
    }

    private fun handleNavIntent(intent: Intent) {
        intent.getStringExtra("db_export_uri")?.let { raw ->
            val uri = android.net.Uri.parse(raw)
            val downloads = intent.getBooleanExtra("db_export_downloads", true)
            val filename = intent.getStringExtra("db_export_filename")
            val location = intent.getStringExtra("db_export_location")
            intent.removeExtra("db_export_uri")
            intent.removeExtra("db_export_downloads")
            intent.removeExtra("db_export_filename")
            intent.removeExtra("db_export_location")
            if (!DbExportLocation.open(this, uri, downloads, "location")) {
                DbExportLocation.showUnavailable(this, uri, downloads, filename, location)
            }
        }
        val navTab = intent.getIntExtra("nav_tab", -1)
        val navSubTab = intent.getIntExtra("nav_subtab", -1)
        val eventType = intent.getStringExtra("nav_event_type") ?: ""
        val payloadJson = intent.getStringExtra("nav_payload_json") ?: ""
        if (navTab >= 0) {
            intent.removeExtra("nav_tab")
            intent.removeExtra("nav_subtab")
            intent.removeExtra("nav_event_type")
            intent.removeExtra("nav_payload_json")
            val nav = mapOf(
                "tab" to navTab,
                "sub_tab" to navSubTab,
                "event_type" to eventType,
                "payload_json" to payloadJson
            )
            val channel = permissionsChannel
            if (channel != null) {
                channel.enqueuePendingNav(nav)
            } else {
                initialPendingNav = nav
            }
        }
    }

    private fun createAppNotifChannel() {
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(PermissionsChannel.NOTIF_CHANNEL_APP) == null) {
            val ch = NotificationChannel(
                PermissionsChannel.NOTIF_CHANNEL_APP, "앱 알림", NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "크롤링 완료 등 앱 이벤트 알림"
                enableVibration(true)
            }
            nm.createNotificationChannel(ch)
        }
    }

    private fun updateAppShortcuts() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N_MR1) return
        val shortcutManager = getSystemService(ShortcutManager::class.java) ?: return
        val shortcut = buildPrimaryShortcut()
        if (shortcut == null) {
            shortcutManager.removeAllDynamicShortcuts()
            return
        }
        shortcutManager.dynamicShortcuts = listOf(shortcut)
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.N_MR1)
    private fun buildPrimaryShortcut(): ShortcutInfo? {
        if (isConfiguredStandalone()) {
            return buildShortcut(
                id = QUICK_ACTION_ID,
                shortLabel = "동기화",
                longLabel = "데이터 동기화",
                eventType = EVENT_QUICK_SYNC,
            )
        }
        return null
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.N_MR1)
    private fun buildShortcut(
        id: String,
        shortLabel: String,
        longLabel: String,
        eventType: String,
    ): ShortcutInfo {
        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)?.apply {
            action = Intent.ACTION_VIEW
            putExtra("nav_tab", 6)
            putExtra("nav_event_type", eventType)
        } ?: Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_VIEW
            putExtra("nav_tab", 6)
            putExtra("nav_event_type", eventType)
        }
        return ShortcutInfo.Builder(this, id)
            .setShortLabel(shortLabel)
            .setLongLabel(longLabel)
            .setIcon(Icon.createWithResource(this, R.mipmap.ic_launcher))
            .setIntent(launchIntent)
            .build()
    }

    private fun isConfiguredStandalone(): Boolean {
        val appMode = flutterStringPref(PREF_APP_MODE)
        val username = flutterStringPref(PREF_STANDALONE_USERNAME)
        val isDemoMode = flutterBooleanPref(PREF_STANDALONE_DEMO_MODE)
        return appMode == "standalone" && username.isNotBlank() && !isDemoMode
    }

    private fun flutterStringPref(key: String): String {
        return getSharedPreferences(PREFS_NAME, MODE_PRIVATE).getString(key, "") ?: ""
    }

    private fun flutterBooleanPref(key: String): Boolean {
        return getSharedPreferences(PREFS_NAME, MODE_PRIVATE).getBoolean(key, false)
    }

    @Deprecated("Activity callback required by the existing MethodChannel")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (fileExportChannel?.onActivityResult(requestCode, resultCode, data) == true) return
        permissionsChannel?.onActivityResult(requestCode, resultCode, data)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        fileExportChannel = FileExportChannel(this, messenger)
        communityAuthChannel = CommunityAuthChannel(messenger)
        secureStorageChannel = SecureStorageChannel(this, messenger)
        val channel = PermissionsChannel(this, messenger, onRefreshQuickActions = ::updateAppShortcuts)
        permissionsChannel = channel
        initialPendingNav?.let { nav ->
            initialPendingNav = null
            channel.enqueuePendingNav(nav)
        }
    }

    override fun onResume() {
        super.onResume()
        updateAppShortcuts()
    }
}
