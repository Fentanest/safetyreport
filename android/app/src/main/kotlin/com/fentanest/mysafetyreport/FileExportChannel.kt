package com.fentanest.mysafetyreport

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.BinaryMessenger
import java.io.File

/** Compatibility channel; every actual write belongs to app_file_storage. */
class FileExportChannel(activity: Activity, messenger: BinaryMessenger) {
    private val storage = com.fentanest.app_file_storage.PickedFileExportChannel(activity, messenger)
    fun onActivityResult(request: Int, code: Int, data: Intent?) = storage.onActivityResult(request, code, data)
    fun dispose() = storage.dispose()
}
internal fun planFileExportNames(files: List<File>, existing: Set<String>) =
    com.fentanest.app_file_storage.planFileExportNames(files, existing)
