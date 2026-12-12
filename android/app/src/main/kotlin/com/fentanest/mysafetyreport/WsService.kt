package com.fentanest.mysafetyreport

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * WsService — 백그라운드에서 서버의 WebSocket 이벤트를 수신하는 Foreground Service
 *
 * - FGS로 백그라운드 수신 우선순위를 높인다. 프로세스 생존을 보장하지는 않는다.
 * - OkHttp WebSocket 클라이언트로 ws://<baseUrl>/ws/events?api_key=<key> 연결 유지
 * - 네트워크 오류/서버 재시작 시 지수 백오프로 자동 재연결
 * - 수신 이벤트:
 *   - crawl_started  → "크롤링 시작됨" 알림
 *   - crawl_finished → "크롤링 완료, N건 변경" 알림
 *   - crawl_changes  → 20건 이하면 개별 상세 알림, 21건 이상이면 총건수 알림 한 건
 *   - ping           → pong 응답 (연결 유지)
 */
class WsService : Service() {

    companion object {
        const val TAG = "WsService"

        const val NOTIF_CHANNEL_WS   = "ws_service"       // 서비스 지속 알림 채널
        const val NOTIF_CHANNEL_PUSH = "ws_push_v2"       // 이벤트 알림 채널 (heads-up)
        const val FOREGROUND_NOTIF_ID = 1001              // 지속 알림 ID (고정)
        const val BULK_CHANGE_NOTIF_ID = 7_000_001         // 완료/변경 요약이 같은 알림을 갱신
        const val ACTION_START = "ACTION_WS_START"
        const val ACTION_STOP  = "ACTION_WS_STOP"

        // 재연결 지연: 3초 → 6초 → 12초 → … 최대 60초
        private val BACKOFF_MS = longArrayOf(3_000, 6_000, 12_000, 24_000, 60_000)

        // 인증 확인 갱신 요청 간격(실패가 이어질 때 화면 없는 엔진을 계속 띄우지 않게). 만료된 채 갱신이 안 되면
        // 2분 → 4분 → … 30분으로 늘리고, 캐시가 다시 열리면 되돌린다.
        private const val RENEW_REQUEST_MIN_INTERVAL_MS = 120_000L
        private const val RENEW_REQUEST_MAX_INTERVAL_MS = 30 * 60_000L
        // 만료된 인증 확인이 갱신되기를 기다리며 로컬 캐시만 다시 보는 간격(네트워크 없음).
        private const val GATE_WAIT_POLL_MS = 5_000L
        // 연결 중 인증 확인 나이를 보는 간격.
        private const val RENEW_CHECK_INTERVAL_S = 30L
    }

    private val running   = AtomicBoolean(false)
    private val pushIdGen = AtomicInteger(2000)

    private var okClient: OkHttpClient? = null
    private var activeWs: WebSocket? = null
    private var reconnectThread: Thread? = null
    @Volatile private var lastRenewRequestAt = 0L
    @Volatile private var renewRequestInterval = RENEW_REQUEST_MIN_INTERVAL_MS

    // ─────────────────────────────────────────────────────────────────────────
    // Service 생명주기
    // ─────────────────────────────────────────────────────────────────────────

    override fun onCreate() {
        super.onCreate()
        createNotificationChannels()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                shutdownService("WsService stop requested")
                return START_NOT_STICKY
            }
            else -> {
                if (!running.get()) {
                    ServerVersionCompatibility.reset()
                    startForegroundCompat("서버에 연결 중...")
                    running.set(true)
                    startWsLoop()
                }
            }
        }
        return START_STICKY   // OS가 재기동을 시도할 수 있음. 사용자 강제 종료는 보장하지 않음.
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        shutdownService("WsService timed out: startId=$startId, fgsType=$fgsType")
    }

    override fun onDestroy() {
        running.set(false)
        closeActiveConnections()
        cancelForegroundNotif()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // ─────────────────────────────────────────────────────────────────────────
    // WebSocket 연결 루프 (지수 백오프 재연결)
    // ─────────────────────────────────────────────────────────────────────────

    private fun startWsLoop() {
        reconnectThread = Thread {
            var attempt = 0
            while (running.get()) {
                val prefs   = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
                val baseUrl = prefs.getString("flutter.baseUrl", "")?.trimEnd('/') ?: ""
                val apiKey  = prefs.getString("flutter.apiKey",  "") ?: ""
                val stamp = ClientGateGuard.configStamp(prefs)

                if (!ClientGateGuard.isOpen(prefs)) {
                    // 만료는 철회가 아니다. WorkManager가 화면 없이 재검증하고,
                    // 성공 전까지 메시지를 처리하지 않은 채 재연결을 기다린다.
                    // 연결 중에는 만료 전에 미리 갱신하므로([maybeRenewGate]) 여기는 갱신이 실패·지연됐을 때만 온다.
                    if (!ClientGateGuard.canRenew(prefs)) {
                        shutdownService("Client gate requires user action")
                        break
                    }
                    requestGateRenewal(expired = true)
                    attempt = 0
                    updateForegroundNotif("로그인 확인 중입니다. 확인되면 서버에 다시 연결합니다")
                    try { Thread.sleep(GATE_WAIT_POLL_MS) } catch (_: InterruptedException) { break }
                    continue
                }

                if (baseUrl.isEmpty() || apiKey.isEmpty()) {
                    Log.w(TAG, "baseUrl/apiKey 미설정. 10초 후 재시도.")
                    try { Thread.sleep(10_000) } catch (_: InterruptedException) { break }
                    continue
                }

                val probe = ServerVersionCompatibility.probe(baseUrl, apiKey)
                if (!probe.accepted) {
                    updateForegroundNotif(probe.message)
                    Log.w(TAG, "서버 버전 확인 실패 또는 v3 미만. WebSocket 연결 차단")
                    if (probe.failure != ServerVersionCompatibility.Failure.NETWORK) {
                        shutdownService(probe.message)
                        break
                    }
                    try { Thread.sleep(60_000) } catch (_: InterruptedException) { break }
                    continue
                }

                // http → ws, https → wss 변환
                val cursorKey = cursorKey(stamp)
                val wsUrl = Uri.parse(ServerContract.wsEventsUrl(baseUrl, apiKey)).buildUpon().apply {
                    if (prefs.contains(cursorKey)) appendQueryParameter("after", prefs.getLong(cursorKey, 0).toString())
                }.build().toString()

                Log.i(TAG, "WS 연결 시도 #$attempt")
                updateForegroundNotif(if (attempt == 0) "서버 연결 중..." else "서버 연결 재시도 중... (${attempt}회째)")
                maybeRenewGate(prefs)

                if (stamp != ClientGateGuard.configStamp(prefs) || !ClientGateGuard.isOpen(prefs)) continue
                val connected = connectAndBlock(wsUrl, stamp)

                if (!running.get()) break

                // 재연결 대기
                val delay = BACKOFF_MS[attempt.coerceAtMost(BACKOFF_MS.size - 1)]
                Log.i(TAG, "WS 연결 종료. ${delay}ms 후 재연결.")
                updateForegroundNotif("서버 연결 대기 중...")
                attempt = if (connected) 0 else (attempt + 1).coerceAtMost(BACKOFF_MS.size - 1)
                try { Thread.sleep(delay) } catch (_: InterruptedException) { break }
            }
        }.also { it.isDaemon = true; it.start() }
    }

    /**
     * 단일 WebSocket 연결 시도. 연결이 끊어질 때까지 블로킹.
     * @return 정상 연결 후 종료되었으면 true, 연결 실패면 false
     */
    private fun connectAndBlock(url: String, stamp: String): Boolean {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        fun current() = running.get() && ClientGateGuard.isOpen(prefs) && stamp == ClientGateGuard.configStamp(prefs)
        val latch = java.util.concurrent.CountDownLatch(1)
        var connected = false

        val client = OkHttpClient.Builder()
            .pingInterval(25, TimeUnit.SECONDS)    // 서버가 죽었을 때 감지
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.SECONDS)      // 무한 대기 (스트리밍)
            .build()
        okClient = client

        val request = Request.Builder().url(url).build()
        val ws = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                if (!current()) { webSocket.cancel(); latch.countDown(); return }
                connected = true
                activeWs = webSocket
                Log.i(TAG, "WS 연결 성공")
                updateForegroundNotif("서버 연결됨 ✓")
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (!current()) { webSocket.cancel(); latch.countDown(); return }
                handleEvent(text, webSocket, stamp)
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                Log.i(TAG, "WS 종료 중: $code")
                if (current() && code == 4403) {
                    val lockedAt = System.currentTimeMillis()
                    // Keep the previous owner: a later notification worker needs it to re-check the PC.
                    val previousOwner = runCatching {
                        org.json.JSONObject(prefs.getString("flutter.community_gate_cache_v1", "{}") ?: "{}")
                            .optString("owner", "")
                    }.getOrDefault("")
                    val lockedCache = org.json.JSONObject()
                        .put("state", "server_consent_required").put("verified_at", lockedAt)
                    if (previousOwner.isNotEmpty() && previousOwner != "null") lockedCache.put("owner", previousOwner)
                    prefs.edit().putLong("flutter.community_server_consent_lock", lockedAt)
                        .putString("flutter.community_gate_cache_v1", lockedCache.toString()).commit()
                    runCatching { NotificationWork.scheduleGateRenewal(this@WsService) }
                    shutdownService("서버 동의 필요")
                }
                if (current() && code == 4406) {
                    shutdownService(ServerVersionCompatibility.upgradeMessage(reason))
                }
                webSocket.close(1000, null)
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                Log.i(TAG, "WS 닫힘: $code")
                latch.countDown()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                if (current() && response?.code == 409) {
                    val code = runCatching { org.json.JSONObject(response.body?.string() ?: "{}").optString("code") }.getOrDefault("")
                    shutdownService(ServerVersionCompatibility.upgradeMessage(code))
                } else if (current() && (response?.code == 401 || response?.code == 403)) {
                    shutdownService("서버 API 키를 확인하세요.")
                }
                Log.w(TAG, "WS transport failure: ${t.javaClass.simpleName} http=${response?.code ?: "-"}")
                latch.countDown()
            }
        })
        activeWs = ws

        // 연결을 유지하는 동안 인증 확인이 만료되기 전에 미리 갱신한다(만료되면 다음 메시지에서 끊는다 — onMessage).
        try {
            while (!latch.await(RENEW_CHECK_INTERVAL_S, TimeUnit.SECONDS)) maybeRenewGate(prefs)
        } catch (_: InterruptedException) { Thread.currentThread().interrupt() }
        client.dispatcher.executorService.shutdown()
        return connected
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 이벤트 처리
    // ─────────────────────────────────────────────────────────────────────────

    private fun cursorKey(stamp: String): String = "flutter.ws_terminal_cursor_" +
        java.security.MessageDigest.getInstance("SHA-256").digest(stamp.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun handleEvent(text: String, ws: WebSocket, stamp: String) {
        try {
            val json = JSONObject(text)
            val type = json.optString("type", "")
            val data = json.optJSONObject("data") ?: JSONObject()
            val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            val cursorKey = cursorKey(stamp)
            val eventId = json.optLong("event_id", 0)
            if (type == ServerContract.EVENT_CRAWL_FINISHED && eventId > 0 && eventId <= prefs.getLong(cursorKey, 0)) return

            Log.d(TAG, "WS 이벤트: $type")

            when (type) {
                ServerContract.EVENT_PING -> ws.send("pong")
                ServerContract.EVENT_CONNECTED -> {
                    Log.i(TAG, "서버 연결 확인: ${data.optString("message")}")
                    if (data.has("latest_event_id") && (!prefs.contains(cursorKey) || data.optBoolean("cursor_reset"))) {
                        // reset은 서버 데이터 루트 교체다. 이어지는 replay를 받도록 0부터 시작.
                        val initial = if (data.optBoolean("cursor_reset")) 0 else data.optLong("latest_event_id")
                        check(prefs.edit().putLong(cursorKey, initial).commit())
                    }
                    if (data.optBoolean("replay_gap")) {
                        showPushNotif("크롤링 현황 확인 필요", "연결 중단 동안 오래된 종료 알림이 만료되었습니다. 크롤링 현황과 신고 결과를 확인하세요.", ServerContract.EVENT_CRAWL_FINISHED)
                    }
                }
                ServerContract.EVENT_CRAWL_STARTED -> showCrawlStartedNotif(data)
                ServerContract.EVENT_CRAWL_FINISHED -> {
                    // History and replay cursor commit together. A crash cannot leave
                    // a saved event behind an older cursor and duplicate it on replay.
                    if (!saveToHistory(type, data, eventId, cursorKey)) {
                        ws.close(1013, "Local storage unavailable"); return
                    }
                    showCrawlFinishedNotif(data)
                }
                ServerContract.EVENT_CRAWL_CHANGES -> showCrawlChangesNotif(data)
                else             -> Log.d(TAG, "알 수 없는 이벤트: $type")
            }

            // 알림 히스토리 저장 (crawl_started, crawl_finished만)
            if (type == ServerContract.EVENT_CRAWL_STARTED) {
                if (!saveToHistory(type, data)) { ws.close(1013, "Local storage unavailable"); return }
            }
        } catch (e: Exception) {
            Log.e(TAG, "이벤트 파싱 오류: ${e.javaClass.simpleName}")
            ws.close(1013, "Event processing unavailable")
        }
    }

    private fun showCrawlStartedNotif(data: JSONObject) {
        // 외부 앱 알림에서 자동 트리거된 경우 푸시 알림 생략 (히스토리 저장은 handleEvent에서 유지)
        if (isAutoEnqueueActive()) return

        val mode = data.optString("crawl_mode", "full")
        val type = data.optString("crawl_type", "api")
        val source = data.optString("source", "")
        val sourceLabel = if (source.startsWith("mobile")) "📱 모바일" else "🖥️ 웹"
        showPushNotif(
            title = "🔄 크롤링 시작",
            body  = "$sourceLabel 에서 크롤링이 시작되었습니다.\n모드: $mode / 방식: $type",
            type  = ServerContract.EVENT_CRAWL_STARTED
        )
    }

    private fun showCrawlFinishedNotif(data: JSONObject) {
        // 외부 앱 알림에서 자동 트리거된 경우 카운터 차감 후 푸시 알림 생략
        if (isAutoEnqueueActive()) {
            decrementAutoEnqueueCount()
            return
        }

        val count = data.optInt("changed_count", 0)
        val outcome = data.optString("outcome", "")
        val body = CrawlOutcome.body(outcome, count)
        showPushNotif(
            title = CrawlOutcome.title(outcome),
            body  = body,
            type  = ServerContract.EVENT_CRAWL_FINISHED,
            notificationId = if (count > 20) BULK_CHANGE_NOTIF_ID else null
        )
    }

    // auto_enqueue_count > 0 이고 마지막 enqueue가 10분 이내면 자동 트리거로 간주
    private fun isAutoEnqueueActive(): Boolean {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        val count = prefs.getInt("flutter.auto_enqueue_count", 0)
        val lastAt = prefs.getLong("flutter.auto_enqueue_last_at", 0L)
        val withinWindow = System.currentTimeMillis() - lastAt < 10 * 60 * 1000L
        if (count > 0 && !withinWindow) {
            // 10분 초과 — 서버 미응답 등으로 카운터가 남은 경우 만료 처리
            prefs.edit().putInt("flutter.auto_enqueue_count", 0).apply()
            return false
        }
        return count > 0 && withinWindow
    }

    private fun decrementAutoEnqueueCount() {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        val count = prefs.getInt("flutter.auto_enqueue_count", 0)
        prefs.edit().putInt("flutter.auto_enqueue_count", maxOf(0, count - 1)).apply()
    }

    private fun showCrawlChangesNotif(data: JSONObject) {
        val changes = data.optJSONArray("changes") ?: return

        // Flutter가 앱 포어그라운드 복귀 시 카드 뷰로 표시할 수 있도록 저장
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        try { PrefsInbox.put(this, prefs, PrefsInbox.PENDING, changes.toString()) }
        catch (e: Exception) {
            try { NativeProcessingRecovery.mark(this) } catch (_: Exception) { Log.w(TAG, "processing storage unavailable") }
            throw e
        }

        // 알림 히스토리에도 extraData 포함해서 저장 (신고 결과 탭 표시용)
        saveCrawlChangesToHistory(changes, prefs)

        // 외부 앱 알림에서 자동 enqueue 된 개별 건이 결과로 돌아온 경우 "개별" prefix 부착.
        val isIndividual = isAutoEnqueueActive()

        if (changes.length() > 20) {
            showPushNotif(
                title = "🔔 신고 변경",
                body = "${changes.length()}건의 변경사항이 있습니다",
                type = ServerContract.EVENT_CRAWL_CHANGES,
                notificationId = BULK_CHANGE_NOTIF_ID
            )
            return
        }

        for (i in 0 until changes.length()) {
            val record     = changes.getJSONObject(i)
            val notificationKind = record.optString("notification_kind", "report")
            if (notificationKind == "duplicate") {
                val title = record.optString("title", "🧩 중복 신고 변경")
                val body = record.optString("body", "").ifEmpty {
                    buildList {
                        val statusLabel = record.optString("status_label", "")
                        val representativeReportNumber = record.optString("representative_report_number", "")
                        val memberCount = record.optInt("member_count", 0)
                        if (statusLabel.isNotEmpty()) add("상태: $statusLabel")
                        if (representativeReportNumber.isNotEmpty()) add("대표 신고번호: $representativeReportNumber")
                        if (memberCount > 0) add("멤버 수: ${memberCount}건")
                    }.joinToString("\n")
                }
                showPushNotif(
                    title = title,
                    body = body,
                    type = ServerContract.EVENT_CRAWL_CHANGES,
                    payloadJson = record.toString()
                )
                continue
            }
            val changeType = record.optString("change_type", "변경")
            val reportNo   = record.optString("신고번호", "")
            val name       = record.optString("신고명", "신고")
            val status     = record.optString("처리상태", "")
            // 서버가 registry 로 푼 현행 기관명을 먼저, 없으면(구버전 서버) 원문.
            val agency     = record.optString("agency_name_current", "").ifEmpty { record.optString("처리기관", "") }
            val fine       = record.optString("범칙금_과태료", "")

            val titlePrefix = when {
                isIndividual && changeType == "신규" -> "🆕 개별 신규"
                isIndividual                         -> "🔄 개별 처리 변경"
                changeType == "신규"                  -> "🆕 신규 신고"
                else                                  -> "🔄 처리 변경"
            }

            val bodyLines = mutableListOf<String>()
            if (reportNo.isNotEmpty())                        bodyLines.add("신고번호: $reportNo")
            if (status.isNotEmpty())                          bodyLines.add("처리상태: $status")
            if (agency.isNotEmpty())                          bodyLines.add("처리기관: $agency")
            if (fine.isNotEmpty() && fine != "null")          bodyLines.add("범칙금/과태료: $fine")

            showPushNotif(
                title = "$titlePrefix — $name",
                body  = bodyLines.joinToString("\n"),
                type  = ServerContract.EVENT_CRAWL_CHANGES,
                payloadJson = record.toString()
            )
        }
    }

    private fun saveCrawlChangesToHistory(changes: org.json.JSONArray, prefs: android.content.SharedPreferences) {
        try {
            val ts = java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss", java.util.Locale.KOREA)
                .format(java.util.Date())
            val newArr = org.json.JSONArray()
            val baseMs = System.currentTimeMillis()
            // 한 묶음 안에서도 ID가 겹치지 않게 순번과 임의 꼬리를 붙인다. 앱은 같은 ID를 이미 합친 항목으로 보고 버린다.
            val batchTag = java.util.UUID.randomUUID().toString().take(8)

            for (i in 0 until minOf(changes.length(), 200)) {
                val record     = changes.getJSONObject(i)
                val notificationKind = record.optString("notification_kind", "report")
                if (notificationKind == "duplicate") {
                    val groupId = record.optString("group_id", "")
                    val title = record.optString("title", "🧩 중복 신고 변경")
                    val body = record.optString("body", "").ifEmpty {
                        buildList {
                            val statusLabel = record.optString("status_label", "")
                            val representativeReportNumber = record.optString("representative_report_number", "")
                            val memberCount = record.optInt("member_count", 0)
                            if (statusLabel.isNotEmpty()) add("상태: $statusLabel")
                            if (representativeReportNumber.isNotEmpty()) add("대표 신고번호: $representativeReportNumber")
                            if (memberCount > 0) add("멤버 수: ${memberCount}건")
                        }.joinToString("\n")
                    }

                    val item = JSONObject().apply {
                        put("id", "${baseMs}_${i}_${if (groupId.isNotEmpty()) groupId else "duplicate"}_$batchTag")
                        put("kind", "duplicate")
                        put("title", title)
                        put("body", body)
                        put("reportNumber", record.optString("representative_report_number", ""))
                        put("timestamp", ts)
                        put("isRead", false)
                        put("extraData", record)
                    }
                    newArr.put(item)
                    continue
                }

                val changeType = record.optString("change_type", "변경")
                val reportNo   = record.optString("신고번호", "")
                val name       = record.optString("신고명", "신고")
                val status     = record.optString("처리상태", "")
                val agency     = record.optString("agency_name_current", "").ifEmpty { record.optString("처리기관", "") }
                val fine       = record.optString("범칙금_과태료", "")

                val title = if (changeType == "신규") "🆕 $name" else "🔄 $name"
                val bodyLines = mutableListOf<String>()
                if (changeType.isNotEmpty()) bodyLines.add("[$changeType]")
                if (reportNo.isNotEmpty())   bodyLines.add("신고번호: $reportNo")
                if (status.isNotEmpty())     bodyLines.add("처리상태: $status")
                if (agency.isNotEmpty())     bodyLines.add("처리기관: $agency")
                if (fine.isNotEmpty() && fine != "null") bodyLines.add("범칙금/과태료: $fine")

                val item = JSONObject().apply {
                    put("id",           "${baseMs}_${i}_${reportNo}_$batchTag")
                    put("kind",         "report")
                    put("title",        title)
                    put("body",         bodyLines.joinToString("\n"))
                    put("reportNumber", reportNo)
                    put("timestamp",    ts)
                    put("isRead",       false)
                    put("extraData",    record)  // 전체 신고 데이터 보존
                }
                newArr.put(item)
            }
            // 기존 기록과 합치기·200개 자르기는 Flutter(NotificationHistoryProvider)가 한다.
            PrefsInbox.put(this, prefs, PrefsInbox.HISTORY, newArr.toString())
        } catch (e: Exception) {
            Log.e(TAG, "crawl_changes 히스토리 저장 오류: ${e.javaClass.simpleName}")
        }
    }

    private fun showPushNotif(
        title: String, body: String, type: String, payloadJson: String? = null, notificationId: Int? = null
    ) {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // 앱 열기 인텐트 — SINGLE_TOP으로 onNewIntent 트리거, 앱 재시작 방지
        // nav_event_type 엑스트라로 MainActivity가 알림 탭으로 자동 이동
        val openIntent = packageManager.getLaunchIntentForPackage(packageName)
            ?.apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                data = android.net.Uri.parse("mysafetyreport://notification/ws/${java.util.UUID.randomUUID()}")
                putExtra("nav_tab", 4)        // 알림 탭 인덱스
                putExtra("nav_event_type", type)
                if (!payloadJson.isNullOrEmpty()) putExtra("nav_payload_json", payloadJson)
            }
        val notifId = notificationId ?: pushIdGen.getAndIncrement()
        val pi = PendingIntent.getActivity(
            this, notifId,
            openIntent ?: Intent(),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val notif = NativeNotifications.builder(this, NOTIF_CHANNEL_PUSH)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setSmallIcon(R.drawable.ic_stat_logo)
            .setAutoCancel(true)
            .setContentIntent(pi)
            .build()

        // 변경 알림은 신고·중복군별 태그로 띄워 앱에서 읽으면 지울 수 있게 한다(NativeNotifications.changeTag).
        val changeTag = NativeNotifications.changeTag(payloadJson)
        if (changeTag != null) nm.notify(changeTag, NativeNotifications.CHANGE_NOTIF_ID, notif)
        else nm.notify("ws-push", notifId, notif)

        // 앱이 포그라운드일 때 in-app SnackBar 표시용 — SharedPreferences에 기록
        try {
            val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            val event = org.json.JSONObject().apply {
                put("title", title)
                put("body", body)
                put("type", type)
                if (!payloadJson.isNullOrEmpty()) put("payload_json", payloadJson)
            }
            prefs.edit().putString("flutter.foreground_event", event.toString()).apply()
        } catch (_: Exception) {}
    }

    // ─────────────────────────────────────────────────────────────────────────
    // 히스토리 저장 (Flutter SharedPreferences와 공유)
    // ─────────────────────────────────────────────────────────────────────────

    private fun saveToHistory(type: String, data: JSONObject, eventId: Long = 0, cursorKey: String? = null): Boolean {
        val prefs = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
        try {
            val count = data.optInt("changed_count", 0)
            val title = when (type) {
                ServerContract.EVENT_CRAWL_STARTED  -> "🔄 크롤링 시작"
                ServerContract.EVENT_CRAWL_FINISHED -> CrawlOutcome.title(data.optString("outcome", ""))
                else             -> type
            }
            val body = when (type) {
                ServerContract.EVENT_CRAWL_STARTED  -> {
                    val source = data.optString("source", "")
                    val sourceLabel = if (source.startsWith("mobile")) "📱 모바일" else "🖥️ 웹"
                    "$sourceLabel 에서 크롤링이 시작되었습니다."
                }
                ServerContract.EVENT_CRAWL_FINISHED -> CrawlOutcome.body(data.optString("outcome", ""), count)
                else -> ""
            }
            val item = JSONObject().apply {
                put("id",          "${System.currentTimeMillis()}_${java.util.UUID.randomUUID().toString().take(8)}")
                put("title",       title)
                put("body",        body)
                put("reportNumber","")
                put("timestamp",   java.text.SimpleDateFormat(
                    "yyyy-MM-dd HH:mm:ss", java.util.Locale.KOREA
                ).format(java.util.Date()))
                put("isRead", false)
            }
            PrefsInbox.put(this, prefs, PrefsInbox.HISTORY, org.json.JSONArray().put(item).toString(),
                terminalCursor = if (eventId > 0 && cursorKey != null) cursorKey to eventId else null)
            return true
        } catch (e: Exception) {
            Log.e(TAG, "히스토리 저장 오류: ${e.javaClass.simpleName}")
            return false
        }
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Foreground 알림 관리
    // ─────────────────────────────────────────────────────────────────────────

    private fun buildForegroundNotif(text: String): Notification {
        // 알림 탭 시 앱 실행
        val openIntent = packageManager.getLaunchIntentForPackage(packageName)
            ?.apply { flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP }
        val openPi = PendingIntent.getActivity(
            this, 0, openIntent ?: Intent(),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // 서비스 중지 버튼
        val stopIntent = Intent(this, WsService::class.java).apply { action = ACTION_STOP }
        val stopPi = PendingIntent.getService(
            this, 1, stopIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        return NativeNotifications.builder(this, NOTIF_CHANNEL_WS)
            .setContentTitle("나만의 안전신문고")
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_stat_logo)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openPi)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "중지", stopPi)
            .build()
    }

    private fun startForegroundCompat(text: String) {
        val notif = buildForegroundNotif(text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                FOREGROUND_NOTIF_ID,
                notif,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(FOREGROUND_NOTIF_ID, notif)
        }
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    private fun updateForegroundNotif(text: String) {
        // 서비스가 멈춘 뒤 루프 스레드(진행 중인 HTTP 확인 등)가 늦게 부르면 같은 ID 로 서비스 없는 알림이 남는다.
        if (!running.get()) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(FOREGROUND_NOTIF_ID, buildForegroundNotif(text))
    }

    private fun cancelForegroundNotif() {
        runCatching {
            (getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager).cancel(FOREGROUND_NOTIF_ID)
        }
    }

    /** 인증 확인이 곧 만료되면(7분 이상) 연결을 유지한 채 화면 없이 미리 다시 확인한다. */
    private fun maybeRenewGate(prefs: android.content.SharedPreferences) {
        if (running.get() && ClientGateGuard.needsRenewal(prefs)) requestGateRenewal()
    }

    private fun requestGateRenewal(expired: Boolean = false) {
        val now = System.currentTimeMillis()
        // 캐시가 열려 있으면(만료 전 갱신) 간격을 되돌린다 — 늘어난 간격이 미리 갱신을 막으면 다시 만료된다.
        if (!expired) renewRequestInterval = RENEW_REQUEST_MIN_INTERVAL_MS
        if (now - lastRenewRequestAt < renewRequestInterval) return
        lastRenewRequestAt = now
        if (expired) renewRequestInterval = (renewRequestInterval * 2).coerceAtMost(RENEW_REQUEST_MAX_INTERVAL_MS)
        Log.i(TAG, "Client gate renewal requested")
        runCatching { NotificationWork.scheduleGateRenewal(this) }
    }

    private fun shutdownService(reason: String) {
        Log.w(TAG, reason)
        running.set(false)
        closeActiveConnections()
        stopForegroundCompat()
        cancelForegroundNotif()
        stopSelf()
    }

    private fun closeActiveConnections() {
        activeWs?.cancel()
        activeWs = null
        okClient?.dispatcher?.executorService?.shutdown()
        okClient = null
        reconnectThread?.interrupt()
        reconnectThread = null
    }

    private fun createNotificationChannels() {
        if (android.os.Build.VERSION.SDK_INT < android.os.Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        // 서비스 지속 알림 채널 (낮은 중요도 — 소리 없음)
        val wsChannel = NotificationChannel(
            NOTIF_CHANNEL_WS,
            "안전신문고 백그라운드 연결",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "서버와의 WebSocket 연결 상태를 표시합니다."
            setShowBadge(false)
        }
        nm.createNotificationChannel(wsChannel)

        // 이벤트 푸시 알림 채널 (높은 중요도 — heads-up 팝업 표시)
        val pushChannel = NotificationChannel(
            NOTIF_CHANNEL_PUSH,
            "크롤링 이벤트 알림",
            NotificationManager.IMPORTANCE_HIGH
        ).apply {
            description = "크롤링 시작/완료 및 변경사항 알림"
            enableVibration(true)
        }
        nm.createNotificationChannel(pushChannel)
    }
}
