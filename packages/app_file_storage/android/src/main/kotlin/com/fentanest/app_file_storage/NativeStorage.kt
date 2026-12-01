package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock

/** Java/Worker facade. Application Context only; no channel, engine or Activity.
 * C1 adds this boundary without wiring any production C writer to it.
 */
object NativeStorage {
    /** Explicit byte-IO delegation for native callers and boundary checking. */
    @JvmStatic fun commitState(state:CheckedAtomicState,bytes:ByteArray,validate:(ByteArray)->Unit) {
        state.write(bytes,validate)
    }
    /** Robolectric's ShadowLinux cannot open directory FDs. Tests may supply
     * a checked host syscall; Android production always uses the null default. */
    @Volatile var systemCallsForTest:StorageSystemCalls?=null
    /** Test seam for the publication syscalls (same reason as above).
     * Android production always uses the null default. */
    @Volatile var publishSyscallsForTest:PublishSyscalls?=null
    internal fun effectivePublishSyscalls():PublishSyscalls =
        publishSyscallsForTest ?: AndroidPublishSyscalls
    @JvmStatic fun <T> withIoFaultForTest(fault:(String,File)->Unit,body:()->T):T {
        val previous=StorageIoFaults.current.get();StorageIoFaults.current.set(fault)
        try{return body()}finally{StorageIoFaults.current.set(previous)}
    }
    @JvmStatic fun attestationDirectory(context:Context):File = directory(context,File(context.applicationContext.noBackupFilesDir,"community_attestation"))
    @JvmStatic fun workLogDirectory(context:Context):File = directory(context,File(context.applicationContext.noBackupFilesDir,"work_logs"))
    private fun directory(context:Context,file:File):File {
        val existed=file.isDirectory
        val result=PrivateFiles.ensureDirectory(context.applicationContext,file.path)
        if(!existed)AndroidStateIo.syncDirectory(result.parentFile!!)
        return result
    }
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
    @JvmStatic fun workLogFile(context:Context,name:String,held:HeldStateLock):CheckedAppendFile = workLogFile(context,name,held,{})
    @JvmStatic fun workLogFile(context: Context, name: String, held: HeldStateLock, step:(String)->Unit): CheckedAppendFile {
        require(name.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}\\.jsonl")))
        val trusted = context.applicationContext.noBackupFilesDir
        val root = StoragePaths.within(trusted, File(trusted,"work_logs"))
        val file = StoragePaths.within(root,File(root,name))
        held.checkPath(File(root,"writer.lock"))
        return CheckedAppendFile(file,{ held.checkPath(File(root,"writer.lock")) },step=step)
    }
    @JvmStatic fun removeWorkLogFile(context:Context,name:String,held:HeldStateLock) {
        require(name.matches(Regex("[0-9]{4}-[0-9]{2}-[0-9]{2}\\.jsonl")))
        val root=workLogDirectory(context);held.checkPath(File(root,"writer.lock"))
        PrivateFiles.remove(context,StoragePaths.within(root,File(root,name)).path,false)
        syncWorkLogDirectory(context, held)
    }
    /** Reestablish the last directory change's durability under the writer lock. */
    @JvmStatic fun syncWorkLogDirectory(context: Context, held: HeldStateLock) {
        val root = workLogDirectory(context)
        held.checkPath(File(root, "writer.lock"))
        AndroidStateIo.syncDirectory(root)
        held.check()
    }
    @JvmStatic fun exportWorkLog(context:Context,directory:File,name:String,chunks:Sequence<ByteArray>):File {
        require(name.matches(Regex("work-log-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9a-f-]{36}\\.jsonl")))
        val folder=StoragePaths.within(context.applicationContext.cacheDir,directory)
        PrivateFiles.ensureDirectory(context,folder.path)
        val target=StoragePaths.within(folder,File(folder,name))
        val activity=PrivateFiles.beginActivity(context,target.path)
        try {
            val expected=java.security.MessageDigest.getInstance("SHA-256")
            PrivateFiles.writeGenerated(context,target.path) {output -> chunks.forEach {output.write(it);expected.update(it)} }
            AndroidStateIo.syncDirectory(folder)
            val actual=java.security.MessageDigest.getInstance("SHA-256")
            target.inputStream().use {input ->val buffer=ByteArray(65536);while(true){val n=input.read(buffer);if(n<0)break;actual.update(buffer,0,n)}}
            check(actual.digest().contentEquals(expected.digest())) {"work_log_export_readback"}
            return target
        } finally {PrivateFiles.endActivity(activity)}
    }
    private fun probe(context:Context,name:String):File {
        val app=context.applicationContext
        check(app.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
        require(name in setOf("config.json","outbox.json","result.json","token","hash"))
        return StoragePaths.within(app.filesDir,File(app.filesDir,"attestation_spike.$name"))
    }
    @JvmStatic fun readProbe(context:Context,name:String):ByteArray? = PrivateFiles.readChecked(context,probe(context,name).path) { require(it.size<=131072) }
    @JvmStatic fun writeProbe(context:Context,name:String,bytes:ByteArray) = PrivateFiles.writeChecked(context,probe(context,name).path,bytes) { require(it.size<=131072) }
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
        return CheckedAtomicState(file, held::check,firstCreationRole=when {
            relative=="community_install.id"->"installation"
            relative.startsWith("community_attestation/sequence-")->"sequence"
            else->null
        })
    }
}

/** Host test port for Robolectric's unsupported directory/rename syscalls.
 * The product null default always executes android.system.Os instead. */
interface StorageSystemCalls {
    fun syncDirectory(directory:File)
    fun rename(from:File,to:File)
    fun remove(file:File)
}
