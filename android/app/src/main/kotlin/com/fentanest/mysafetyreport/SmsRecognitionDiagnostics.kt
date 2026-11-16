package com.fentanest.mysafetyreport

import android.content.SharedPreferences
import android.util.Log
import androidx.core.content.edit
import org.json.JSONObject

/** Closed codes and integer shape only. Private conversations contribute counts only. */
object SmsRecognitionDiagnostics {
    const val LAST_AT = "flutter.smsRecognitionLastAt"
    private val codes = setOf("accepted_number", "accepted_normalized_sender", "no_report_number", "redaction_marker", "sender_other", "sender_partial_name", "disabled", "storage_failed", "parse_failed", "schedule_failed", "demo")
    @Synchronized fun record(prefs: SharedPreferences, code: String, result: SmsNotification.Result? = null) = runCatching {
        require(code in codes)
        val key = "flutter.smsRecognitionCount.$code"
        val count = prefs.getLong(key, 0) + 1
        // Diagnostics are observational; failure never ACKs or drops processing work.
        prefs.edit {
            putLong(key, count)
            if (code in setOf("accepted_number", "accepted_normalized_sender")) putLong(LAST_AT, System.currentTimeMillis())
        }
        val data = JSONObject().put("v", 1).put("event", "sms_recognition").put("reason", code).put("count", count)
        if (result?.accepted == true) data.put("sender", result.sender.name.lowercase())
            .put("present_fields", result.presentFields).put("nonempty_fields", result.nonemptyFields)
            .put("sender_formatting_removed", result.senderFormattingRemoved)
            .put("redaction_marker", result.redactionMarker).put("group_summary", result.groupSummary)
        Log.i("SR_U2", data.toString())
    }
}
