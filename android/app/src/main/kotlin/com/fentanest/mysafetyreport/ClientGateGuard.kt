package com.fentanest.mysafetyreport

import android.content.SharedPreferences
import org.json.JSONObject

/** 처리 대기 항목의 소유 범위와 설정 지문(Standalone 공용). */
object ClientGateGuard {
    const val PROCESSING_IDENTITY = "flutter.community_processing_identity_v1"
    private const val ACCESS_REVISION = "flutter.community_access_revision_v1"

    /** Authentication/queue identity is retained separately from a transient gate result. */
    private fun processingIdentity(prefs: SharedPreferences): JSONObject? = try {
        val raw = prefs.getString(PROCESSING_IDENTITY, null)
        if (raw == null) null else JSONObject(raw).takeIf {
            it.optInt("version") == 1 && it.opt("owner") is String && it.optString("owner").isNotBlank() &&
                it.opt("queue_owner") is String && it.optString("queue_owner").isNotBlank() &&
                (it.optString("queue_owner") == it.optString("owner") || it.optString("queue_owner").startsWith(it.optString("owner") + ":")) &&
                it.optLong("native_generation", -1L) ==
                    ((prefs.all["flutter.native_config_generation"] as? Number)?.toLong() ?: 0L)
        }
    } catch (_: Exception) { null }

    private fun hash(raw: String) = java.security.MessageDigest.getInstance("SHA-256")
        .digest(raw.toByteArray()).joinToString("") { "%02x".format(it) }

    /** Queue binding may be committed only while this configuration/denial stamp is unchanged. */
    fun baseStamp(prefs: SharedPreferences): String = hash(
        listOf("flutter.appMode", "flutter.baseUrl", "flutter.apiKey", "flutter.standaloneUsername",
            "flutter.native_config_generation", ACCESS_REVISION)
            .joinToString("\u0000") { prefs.all[it]?.toString() ?: "" })

    fun configStamp(prefs: SharedPreferences): String {
        val legacy = listOf("flutter.appMode", "flutter.baseUrl", "flutter.apiKey", "flutter.standaloneUsername", "flutter.native_config_generation")
            .joinToString("\u0000") { prefs.all[it]?.toString() ?: "" } + "\u0000" + ownerScope(prefs)
        val revision = prefs.getString(ACCESS_REVISION, null)
        val identity = processingIdentity(prefs)
        val context = identity?.optJSONObject("context")
        val execution = if (identity == null) "" else listOf(identity.optString("identity"),
            context?.optString("connection_id") ?: "", context?.optString("consent_grant_id") ?: "",
            context?.optString("writer_epoch") ?: "", context?.optString("policy_version") ?: "").joinToString("\u0000", prefix = "\u0000")
        return hash(legacy + (if (revision == null) "" else "\u0000$revision") + execution)
    }

    fun authenticatedOwner(prefs: SharedPreferences): String = processingIdentity(prefs)?.optString("owner")
        ?: if (prefs.contains(PROCESSING_IDENTITY)) "" else legacyOwner(prefs)

    fun ownerScope(prefs: SharedPreferences): String = processingIdentity(prefs)?.optString("queue_owner")
        ?: if (prefs.contains(PROCESSING_IDENTITY)) "" else legacyOwner(prefs)

    private fun legacyOwner(prefs: SharedPreferences): String = try {
        val cache = JSONObject(prefs.getString("flutter.community_gate_cache_v1", "") ?: "")
        if (cache.opt("owner") is String) cache.optString("owner") else ""
    } catch (_: Exception) { "" }
}
