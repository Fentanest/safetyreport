package com.fentanest.app_file_storage

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import java.io.File

/** User file deletion only: the raw copies and this flavor's public exports.
 * SQLite files in the app's databases/noBackup roots are never accepted. */
object ManagedFiles {
    fun remove(context: Context, path: String, folder: String) {
        require(folder in setOf("mysafetyreport", "mysafetyreport-staging"))
        val raw = StoragePaths.within(context.filesDir, File(context.filesDir, "raw_details"))
        val public = StoragePaths.publicRoots().map { StoragePaths.within(it, File(it, folder)) }
        val file = File(path).absoluteFile
        require(file.name !in setOf(".", "..", ""))
        val parent = StoragePaths.withinAny(listOf(raw) + public, file.parentFile!!)
        val entry = File(parent, file.name)
        val isPublic = public.any { parent == it || parent.path.startsWith(it.path + File.separator) }
        if (isPublic && Build.VERSION.SDK_INT <= 28 && ContextCompat.checkSelfPermission(context,
                Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) throw SecurityException("파일을 지울 권한이 필요해요.")
        require(StoragePaths.isLink(entry) || !entry.isDirectory) { "폴더는 지우지 않아요." }
        if (entry.exists() || StoragePaths.isLink(entry)) check(entry.delete()) { "파일을 지우지 못했어요." }
    }
}
