package com.fentanest.app_file_storage

import android.content.ContentUris
import android.content.Context
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import java.util.UUID

/** A bounded recovery policy for this installation's abandoned API-29 exports. */
internal object PendingExports {
    const val minimumAgeSeconds = 24 * 60 * 60L
    private const val prefix = "app_file_storage_pending_"
    private val generated = Regex("^${prefix}[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\\.[A-Za-z0-9]{1,16}$")
    private val legacy = Regex("^(?:(?:backup_data|sharing_records)_\\d{13,16}(?:_\\d+| \\(\\d+\\))?\\.db|안전신문고_\\d{8}_\\d{6}(?:_\\d+| \\(\\d+\\))?\\.xlsx|ownership-support-[A-Za-z0-9_-]{1,128}\\.json)$")

    fun name(extension: String) = prefix + UUID.randomUUID() + "." +
        extension.takeIf { it.matches(Regex("[A-Za-z0-9]{1,16}")) }.orEmpty().ifEmpty { "bin" }

    @androidx.annotation.RequiresApi(29)
    fun cleanup(context: Context, directory: String, nowSeconds: Long = System.currentTimeMillis() / 1000) {
        if (Build.VERSION.SDK_INT != 29 || nowSeconds <= minimumAgeSeconds) return
        val folder = directory.split('/').getOrNull(1) ?: return
        require(folder in setOf("mysafetyreport", "mysafetyreport-staging"))
        val approved = listOf("Documents", "Download").flatMap { root ->
            listOf("", "sunwi/", "downloads/", "raw_details/").map { "$root/$folder/$it" }
        }.toSet()
        val resolver = context.contentResolver
        val collection = MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val cutoff = nowSeconds - minimumAgeSeconds
        val condition = "${MediaStore.MediaColumns.IS_PENDING}=1 AND ${MediaStore.MediaColumns.OWNER_PACKAGE_NAME}=? AND ${MediaStore.MediaColumns.DATE_ADDED}>0 AND ${MediaStore.MediaColumns.DATE_ADDED}<? AND ${MediaStore.MediaColumns.RELATIVE_PATH} IN (${approved.joinToString(",") { "?" }})"
        val arguments = arrayOf(context.packageName, cutoff.toString(), *approved.toTypedArray())
        val projection = arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.IS_PENDING,
            MediaStore.MediaColumns.OWNER_PACKAGE_NAME, MediaStore.MediaColumns.DATE_ADDED)
        try {
            @Suppress("DEPRECATION")
            val query = MediaStore.setIncludePending(collection)
            resolver.query(query, projection, condition, arguments, null)?.use { cursor ->
                val columns = projection.map { cursor.getColumnIndex(it) }
                // Unknown owner/age/name metadata is never permission to delete.
                if (columns.any { it < 0 }) return@use
                while (cursor.moveToNext()) {
                    if (columns.any { cursor.isNull(it) }) continue
                    val id = cursor.getLong(columns[0])
                    val name = cursor.getString(columns[1])
                    val path = cursor.getString(columns[2])
                    val pending = cursor.getInt(columns[3])
                    val owner = cursor.getString(columns[4])
                    val added = cursor.getLong(columns[5])
                    if (id <= 0 || pending != 1 || owner != context.packageName || path !in approved ||
                        added <= 0 || added >= cutoff || !(generated.matches(name) || legacy.matches(name))) continue
                    // Keep the predicates on DELETE too: a row published after
                    // the query, or whose metadata changed, must survive.
                    val guard = condition + " AND ${MediaStore.MediaColumns.DISPLAY_NAME}=?"
                    try { resolver.delete(ContentUris.withAppendedId(collection, id), guard, arguments + name) }
                    catch (_: Exception) { Log.w("FILE_STORAGE", "pending_cleanup_denied") }
                }
            }
        } catch (_: Exception) {
            // Some providers cannot expose the required ownership columns. Save
            // normally, leaving every unverified old item untouched.
            Log.w("FILE_STORAGE", "pending_cleanup_unavailable")
        }
    }
}
