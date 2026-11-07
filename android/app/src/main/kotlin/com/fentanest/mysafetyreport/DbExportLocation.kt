package com.fentanest.mysafetyreport

import android.app.DownloadManager
import android.app.Activity
import android.app.AlertDialog
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.widget.Toast
import java.io.File

/** Only finalized export snapshots in the app cache can be published. */
object DbExportLocation {
    fun source(context: Context, path: String) = com.fentanest.app_file_storage.PublicFiles.databaseSource(context, path)
    fun publish(context: Context, source: File, filename: String, directory: String) =
        com.fentanest.app_file_storage.PublicFiles.publish(context, this.source(context, source.path), filename, directory)
    fun copy(context: Context, source: File, uri: Uri) =
        com.fentanest.app_file_storage.PublicFiles.copy(context, this.source(context, source.path), uri)

    fun locationIntent(context: Context, uri: Uri, downloads: Boolean): Intent {
        // Ask the provider for its real document URI; never fabricate an ID/path.
        val document = if (!downloads) uri.takeUnless { it.authority == "${context.packageName}.exports" } else try {
            if (Build.VERSION.SDK_INT >= 29) MediaStore.getDocumentUri(context, uri) else null
        } catch (_: Exception) { null }
        // Keep old Download notifications useful, but never send Documents
        // exports to the Downloads screen when a provider cannot convert the URI.
        if (document == null && uri.pathSegments.contains("downloads")) {
            return Intent(DownloadManager.ACTION_VIEW_DOWNLOADS)
        }
        return Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            if (Build.VERSION.SDK_INT >= 26 && document != null) putExtra(DocumentsContract.EXTRA_INITIAL_URI, document)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    }

    fun open(context: Context, uri: Uri, downloads: Boolean, action: String): Boolean = try {
        val mime = context.contentResolver.getType(uri) ?: "application/octet-stream"
        val intent = when (action) {
            "share" -> Intent(Intent.ACTION_SEND).apply {
                type = mime; putExtra(Intent.EXTRA_STREAM, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            "file" -> Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            else -> locationIntent(context, uri, downloads)
        }.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        true
    } catch (_: Exception) {
        if (action != "location") false else try {
            context.startActivity(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE); type = "*/*"
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }); true
        } catch (_: Exception) { false }
    }

    fun notifyCompleted(context: Context, data: Map<String, Any>) {
        val uri = Uri.parse(data["uri"] as String)
        val intent = Intent(context, MainActivity::class.java).apply {
            this.data = Uri.parse("mysafetyreport://notification/db-export/${java.util.UUID.randomUUID()}")
            putExtra("db_export_uri", uri.toString())
            putExtra("db_export_downloads", data["downloads"] == true)
            putExtra("db_export_filename", data["filename"] as? String)
            putExtra("db_export_location", data["location"] as? String)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val id = uri.toString().hashCode()
        val pi = PendingIntent.getActivity(context, id, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(NotificationChannel("db_exports", "DB 저장 완료", NotificationManager.IMPORTANCE_DEFAULT))
        }
        manager.notify("db_exports", id, NativeNotifications.builder(context, "db_exports")
            .setSmallIcon(R.drawable.ic_stat_logo).setContentTitle("DB 저장 완료: ${data["filename"]}")
            .setContentText("${data["location"]} · 눌러 저장 위치 열기").setContentIntent(pi).setAutoCancel(true).build())
    }

    /** Notification taps must retain useful completion details even without a file browser. */
    fun showUnavailable(activity: Activity, uri: Uri, downloads: Boolean, filename: String?, location: String?) {
        var actualName = filename
        var actualLocation = location
        // Older completion notifications did not include these fields. Read the real provider.
        try {
            val columns = if (downloads) arrayOf(OpenableColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH)
                else arrayOf(OpenableColumns.DISPLAY_NAME)
            activity.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    actualName = cursor.getString(0) ?: actualName
                    if (downloads) actualLocation = cursor.getString(1) ?: actualLocation
                }
            }
        } catch (_: Exception) { /* Completed notification metadata remains available. */ }
        val detail = "${actualName ?: "DB 내보내기 파일"}\n${actualLocation ?: uri.toString()}"
        val dialog = AlertDialog.Builder(activity)
            .setTitle("DB 저장 완료")
            .setMessage("저장 위치를 열 수 있는 파일 앱이 없습니다.\n\n$detail")
            .setPositiveButton("파일 열기", null)
            .setNegativeButton("공유", null)
            .setNeutralButton("닫기", null)
            .create()
        dialog.setOnShowListener {
            for ((button, action) in listOf(AlertDialog.BUTTON_POSITIVE to "file", AlertDialog.BUTTON_NEGATIVE to "share")) {
                dialog.getButton(button).setOnClickListener {
                    if (open(activity, uri, downloads, action)) dialog.dismiss()
                    else Toast.makeText(activity, "처리할 앱이 없습니다.\n$detail", Toast.LENGTH_LONG).show()
                }
            }
        }
        dialog.show()
    }
}
