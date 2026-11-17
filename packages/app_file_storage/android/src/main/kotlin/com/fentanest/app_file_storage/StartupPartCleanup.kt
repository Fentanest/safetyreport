package com.fentanest.app_file_storage

import android.content.Context
import android.system.Os
import android.system.OsConstants
import android.system.ErrnoException
import android.util.Log
import java.io.File

/** Android has one app process (guarded by a repository test). Run before the
 * first native atomic write or Flutter storage channel is admitted. Every Dart
 * DB copy awaits that channel's path validation before it opens its part file.
 * Subsequent engines MUST NOT sweep: their peer may already be copying.
 */
internal class StartupPartCleanup(
    private val report: (String) -> Unit = { Log.w("FILE_STORAGE", it) },
) {
    private var completed = false

    @Synchronized fun ensure(context: Context) {
        if (completed) return
        // Even a failed sweep is terminal for this process: once admission is
        // open, a leftover part can have a new live owner. Retry next process.
        try {
            val files = context.filesDir
            for (name in listOf("prepared-imports", "prepared-imports-staging")) {
                scan(File(files, name)) { it.endsWith(".file-storage-part") }
            }
            val cache = context.cacheDir
            scan(cache) { it.endsWith(".file-storage-part") }
            // Staged DBs are direct children, never an unbounded cache walk.
            for (entry in children(cache)) {
                if (stagePrefixes.any { entry.name.startsWith(it) } && isDirectory(entry)) {
                    scan(entry) { it.endsWith(".file-storage-part") }
                }
            }
            scan(context.getDatabasePath("standalone_reports.db").parentFile!!) {
                personalPart.matches(it)
            }
        } catch (_: Exception) {
            report("part_cleanup_scan_failed")
        } finally {
            completed = true
        }
    }

    private fun children(directory: File): List<File> = try {
        if (!isDirectory(directory)) emptyList()
        else directory.listFiles()?.toList() ?: run {
            report("part_cleanup_scan_failed")
            emptyList()
        }
    } catch (_: Exception) {
        report("part_cleanup_scan_failed")
        emptyList()
    }

    private fun mode(file: File): Int? = try {
        Os.lstat(file.path).st_mode
    } catch (error: ErrnoException) {
        if (error.errno != OsConstants.ENOENT) report("part_cleanup_scan_failed")
        null
    } catch (_: Exception) {
        report("part_cleanup_scan_failed")
        null
    }

    private fun isDirectory(file: File): Boolean = mode(file)?.let { OsConstants.S_ISDIR(it) } == true

    private fun scan(directory: File, accepts: (String) -> Boolean) {
        for (file in children(directory)) {
            if (!accepts(file.name)) continue
            val mode = mode(file) ?: continue
            if (!OsConstants.S_ISREG(mode)) continue // Never follow links.
            try {
                if (!file.delete()) report("part_cleanup_delete_failed")
            } catch (_: Exception) {
                report("part_cleanup_delete_failed")
            }
        }
    }

    companion object {
        val process = StartupPartCleanup()
        private val stagePrefixes = listOf(
            "mysafetyreport_pick_", "mysafetyreport_import_", "mysafetyreport_preflight_",
            "mysafetyreport_restore_staged_", "db-snapshot-", "sr_duplicate_stage_",
        )
        private val personalPart = Regex(
            "standalone_reports(?:_demo)?\\.db(?:\\.exchange-good-[0-9a-f-]+\\.db|\\.exchange-recovery)?\\.file-storage-part"
        )
    }
}
