package com.fentanest.mysafetyreport

import android.content.SharedPreferences

/** Same single-value contract as Dart NotificationSources; no two-key transition. */
data class NotificationSources(val official: Boolean = true, val message: String = "kakao") {
    init { require(message in setOf("none", "kakao", "sms")) }

    fun acceptsPackage(packageName: String, defaultSmsPackage: String?): Boolean = when (packageName) {
        "kr.go.safepeople" -> official
        "com.kakao.talk" -> message == "kakao"
        else -> message == "sms" && !defaultSmsPackage.isNullOrBlank() && packageName == defaultSmsPackage
    }

    fun reports(packageName: String, defaultSmsPackage: String?, parts: List<String?>): Set<String> {
        if (!acceptsPackage(packageName, defaultSmsPackage)) return emptySet()
        if (packageName != "kr.go.safepeople" && packageName != "com.kakao.talk") {
            // EXTRA_TITLE is the sender/conversation label. Body mentions alone
            // must not turn a private conversation into a SafetyReport message.
            val sender = parts.firstOrNull()?.trim().orEmpty()
            val body = parts.drop(1).filterNotNull().joinToString(" ")
            val senderMatches = sender == "안전신문고" || senderNumber.containsMatchIn(sender)
            if (!senderMatches || !body.contains("안전신문고")) return emptySet()
        }
        return NotificationReports.extract(parts)
    }

    companion object {
        const val KEY = "flutter.notificationSourcesV1"
        private val senderNumber = Regex("(?<![0-9])1600[- ]?7395(?![0-9])")
        fun read(prefs: SharedPreferences): NotificationSources = decode(prefs.getString(KEY, null))
        fun decode(raw: String?): NotificationSources {
            if (raw == null) return NotificationSources()
            val values = raw.split(':')
            require(values.size == 2 && values[0] in setOf("0", "1"))
            return NotificationSources(values[0] == "1", values[1])
        }
    }
}
