package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock

/** Java/Worker facade. Application Context only; no channel, engine or Activity.
 * C1 adds this boundary without wiring any production C writer to it.
 */
object NativeStorage {
    @JvmStatic fun borrowStateLock(context: Context, path: String, handle: RandomAccessFile, lock: FileLock): HeldStateLock {
        val file = StoragePaths.withinAny(StoragePaths.privateRoots(context.applicationContext), File(path))
        return HeldStateLock(file, handle, lock).also { it.check() }
    }
    @JvmStatic fun personalDatabaseCoordinator(context: Context, name: String): DatabaseCoordinator {
        require(name in setOf("standalone_reports.db", "standalone_reports_demo.db"))
        val app = context.applicationContext
        val db = app.getDatabasePath(name)
        val lock = StoragePaths.within(db.parentFile!!, File(db.path + ".file-storage-connection.lock"))
        return DatabaseCoordinator(lock)
    }
    @JvmStatic fun quarantineFiles(context: Context, path: String): QuarantineFiles {
        val app = context.applicationContext
        val candidates = listOf(app.getDatabasePath("standalone_reports.db"), app.getDatabasePath("standalone_reports_demo.db"),
            File(app.noBackupFilesDir,"campaign_control_v1.db"))
        val target = File(path).absoluteFile
        val known = candidates.singleOrNull { it.canonicalFile == target.canonicalFile } ?: throw IllegalArgumentException("quarantine_database_scope")
        return QuarantineFiles(StoragePaths.within(known.parentFile!!, target))
    }
    @JvmStatic fun workLogFile(context: Context, name: String, held: HeldStateLock): CheckedAppendFile {
        require(name.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}\\.jsonl")))
        val trusted = context.applicationContext.noBackupFilesDir
        val root = StoragePaths.within(trusted, File(trusted,"work_logs"))
        val file = StoragePaths.within(root,File(root,name))
        held.checkPath(File(root,"writer.lock"))
        return CheckedAppendFile(file,{ held.checkPath(File(root,"writer.lock")) })
    }
    @JvmStatic fun checkedState(context: Context, path: String, held: HeldStateLock): CheckedAtomicState {
        val trusted = context.applicationContext.noBackupFilesDir
        val file = StoragePaths.within(trusted, File(path))
        val relative = file.relativeTo(trusted.canonicalFile).invariantSeparatorsPath
        val lock = when {
            relative == "community_install.id" -> File(trusted,"community_install.lock")
            relative == "work_logs/state.json" -> File(trusted,"work_logs/writer.lock")
            relative.matches(Regex("community_attestation/sequence-[0-9a-f]{64}")) -> File(trusted,"community_attestation/runtime.lock")
            else -> throw IllegalArgumentException("checked_state_scope")
        }
        require(file.parentFile!!.isDirectory);held.checkPath(lock)
        return CheckedAtomicState(file, held::check)
    }
}
