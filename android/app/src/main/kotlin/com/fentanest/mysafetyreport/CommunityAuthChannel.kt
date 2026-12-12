package com.fentanest.mysafetyreport

import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** 커뮤니티 로그인 복귀 링크(`com.fentanest.mysafetyreport://auth/callback`)를 Dart 에게 알린다. */
class CommunityAuthChannel(messenger: BinaryMessenger) {
    private var dartReady = false
    private val channel = MethodChannel(messenger, CHANNEL)

    init {
        channel.setMethodCallHandler(::onMethodCall)
    }

    internal fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "takePendingLink" -> {
                dartReady = true
                result.success(takePendingLink())
            }
            else -> result.notImplemented()
        }
    }

    /** Dart 핸들러가 준비됐으면 "새 링크 있음" 신호만 보낸다. 링크 원문은 takePendingLink 로만 전달한다. */
    fun notifyLinkIfReady() {
        if (!dartReady) return
        channel.invokeMethod("onCommunityAuthLink", null)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        dartReady = false
    }

    companion object {
        const val CHANNEL = "com.fentanest.mysafetyreport/community_auth"
        private const val SCHEME = "com.fentanest.mysafetyreport"
        private const val HOST = "auth"
        private const val PATH = "/callback"

        // 프로세스 안 한 칸짜리 보관함. 액티비티가 다시 만들어져도 남고, Dart 가 꺼내면 비운다.
        // 링크 원문(인가 코드 포함)은 로그에 남기지 않는다.
        private val linkLock = Any()
        private var pendingLink: String? = null

        /**
         * `com.fentanest.mysafetyreport://auth/callback` (scheme/host/path 정확히 일치) 만 받는다.
         * 받은 링크는 보관함에 넣고 intent 의 data 를 지워 재생성·최근 앱 복원 때 다시 처리되지 않게 한다.
         * 다른 data 를 가진 intent 는 건드리지 않는다.
         */
        fun captureLink(intent: Intent?, isRestore: Boolean): Boolean {
            val data = intent?.data ?: return false
            if (intent.action != Intent.ACTION_VIEW) return false
            if (data.scheme != SCHEME ||
                data.host != HOST ||
                data.path != PATH ||
                data.userInfo != null ||
                data.port != -1
            ) {
                return false
            }
            intent.data = null
            val fromHistory =
                (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
            if (isRestore || fromHistory) return false
            synchronized(linkLock) {
                pendingLink = data.toString()
            }
            return true
        }

        /** 보관한 링크를 한 번 꺼내고 비운다. */
        fun takePendingLink(): String? = synchronized(linkLock) {
            val link = pendingLink
            pendingLink = null
            link
        }
    }
}
