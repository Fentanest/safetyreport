package com.fentanest.mysafetyreport

import android.content.Context
import android.util.Log
import java.io.File
import java.util.UUID

/** Never put notification contents or credentials in a recovery log. */
object NativeProcessingRecovery {
    private const val PREFS = "NativeProcessingRecovery"
    fun required(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("required", false)

    fun mark(context: Context) {
        check(context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("required", true).commit())
        Log.w("ProcessingRecovery", "processing storage needs recovery; no completion acknowledged")
    }

    /** Preserve the original bytes before removing a malformed Flutter list. */
    fun quarantine(context: Context, raw: String) {
        val directory = com.fentanest.app_file_storage.PrivateFiles.ensureDirectory(context,
            File(context.filesDir, "processing-quarantine").path)
        val id = UUID.randomUUID().toString()
        com.fentanest.app_file_storage.PrivateFiles.write(context, File(directory, "$id.raw").path,
            raw.toByteArray(Charsets.UTF_8), false)
    }
}
