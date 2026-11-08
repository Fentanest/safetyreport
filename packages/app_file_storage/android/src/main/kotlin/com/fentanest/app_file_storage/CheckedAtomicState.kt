package com.fentanest.app_file_storage

import android.system.Os
import android.system.OsConstants
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.channels.FileLock

/** A borrowed, still-valid existing business lock; this class never reacquires it.
 * Owner/engine/epoch/TTL and the JVM business mutex remain the caller's policy.
 */
class HeldStateLock internal constructor(private val file: File, private val handle: RandomAccessFile, private val lock: FileLock) {
    internal fun checkPath(expected: File) { require(file == expected.canonicalFile); check() }
    fun check() {
        check(lock.isValid && lock.channel() === handle.channel && !lock.isShared)
        val path = Os.lstat(file.path); val fd = Os.fstat(handle.fd)
        check(path.st_dev == fd.st_dev && path.st_ino == fd.st_ino) { "state_lock_inode_changed" }
    }
}

/** The checked backend has no AtomicFile.finishWrite success dependency. */
internal interface StateIo {
    fun write(file: File, bytes: ByteArray)
    fun syncFile(file: File)
    fun syncDirectory(directory: File)
    fun rename(from: File, to: File)
    fun remove(file: File)
}
internal object AndroidStateIo : StateIo {
    override fun write(file: File, bytes: ByteArray) {
        FileOutputStream(file).use { output ->
            output.write(bytes,0,bytes.size/2); StorageIoFaults.step("write_half",file)
            output.write(bytes,bytes.size/2,bytes.size-bytes.size/2)
            StorageIoFaults.step("file_sync",file);output.fd.sync();StorageIoFaults.step("write_synced",file)
        }
        StorageIoFaults.step("close",file)
    }
    override fun syncFile(file: File) { StorageIoFaults.step("file_sync",file);RandomAccessFile(file, "r").use { it.fd.sync() } }
    override fun syncDirectory(directory: File) {
        StorageIoFaults.step("directory_sync",directory)
        NativeStorage.systemCallsForTest?.let {it.syncDirectory(directory);return}
        val fd = Os.open(directory.path, OsConstants.O_RDONLY, 0)
        try { check(OsConstants.S_ISDIR(Os.fstat(fd).st_mode)); Os.fsync(fd) } finally { Os.close(fd) }
    }
    override fun rename(from: File, to: File) {
        StorageIoFaults.step("rename",to)
        NativeStorage.systemCallsForTest?.let {it.rename(from,to);return}
        Os.rename(from.path, to.path)
    }
    override fun remove(file: File) {
        StorageIoFaults.step("remove",file)
        NativeStorage.systemCallsForTest?.let {it.remove(file);return}
        Os.remove(file.path)
    }
}

/** Checked IO used by native state producers; business locks stay in callers.
 * base/.bak/.new paths and caller bytes stay compatible with API24+ AtomicFile.
 * The caller supplies validation and its actual old reader (no serialization here).
 * Directory fsync unsupported/failure is failure, never a successful allocation.
 */
class CheckedAtomicState internal constructor(
    private val base: File,
    private val proof: () -> Unit,
    private val io: StateIo = AndroidStateIo,
    private val verifyPath: (File) -> Unit = { StoragePaths.within(base.parentFile!!, it) },
    firstCreationRole:String?=null,
) {
    private val creation=firstCreationRole?.let {FirstCreationEvidence(base,it,proof,io,verifyPath)}
    fun read(validate: (ByteArray) -> Unit): ByteArray? = read(validate) {
        android.util.AtomicFile(base).openRead().use { it.readBytes() }
    }
    fun write(bytes:ByteArray, validate:(ByteArray)->Unit) = write(bytes,validate) {
        android.util.AtomicFile(base).openRead().use { it.readBytes() }
    }
    internal fun writeCompatibleEmpty(bytes:ByteArray,validate:(ByteArray)->Unit) = writeImpl(bytes,validate,{
        android.util.AtomicFile(base).openRead().use { it.readBytes() }
    },true)
    private val backup = File(base.path + ".bak")
    private val fresh = File(base.path + ".new")
    private fun paths() {
        proof()
        for (file in listOf(base, backup, fresh)) verifyPath(file)
    }
    /** All absent means first creation. A lone .new is indeterminate, not zero. */
    fun read(validate: (ByteArray) -> Unit, oldReader: () -> ByteArray): ByteArray? {
        paths()
        if (!base.exists() && !backup.exists()) {
            if(fresh.exists()) {
                check(creation!=null) {"atomic_new_only_preserved"}
                creation.quarantineUnacknowledged(fresh)
            }
            creation?.emptyIsSafe()
            return null
        }
        val hadBackup=backup.exists();val hadFresh=fresh.exists()
        val needsWitness=creation?.needsReadCommit()==true
        val selected = if (hadBackup) backup else base
        check(selected.isFile)
        val bytes = selected.readBytes(); validate(bytes)
        val recovering=hadBackup||hadFresh||needsWitness
        if(recovering)io.syncFile(selected)
        if (hadBackup) { io.rename(backup, base); io.syncDirectory(base.parentFile!!) }
        // Only after a valid committed candidate is durable can uncommitted .new
        // be discarded. Corruption/ambiguous first creation is preserved above.
        if (fresh.exists()) { check(fresh.isFile); io.remove(fresh) }
        if(recovering)io.syncDirectory(base.parentFile!!)
        StorageIoFaults.step("readback",base)
        check(oldReader().contentEquals(bytes)) { "atomic_readback_mismatch" }
        proof()
        if(needsWitness)creation.acknowledgeExisting()
        return bytes
    }
    fun write(bytes: ByteArray, validate: (ByteArray) -> Unit, oldReader: () -> ByteArray) {
        writeImpl(bytes,validate,oldReader,false)
    }
    private fun writeImpl(bytes:ByteArray,validate:(ByteArray)->Unit,oldReader:()->ByteArray,allowEmpty:Boolean) {
        require(allowEmpty||bytes.isNotEmpty()); validate(bytes)
        val prior=read(validate, oldReader) // Recover/validate before touching any candidate.
        creation?.prepare(prior!=null)
        paths()
        // On failure leave .new as evidence; a valid base permits checked cleanup
        // on retry. New-only after first-create failure remains fail-closed.
        io.write(fresh, bytes) // write, checked FD sync and checked close
        proof()
        creation?.beforePublish()
        io.rename(fresh, base) // last path switch is a checked OS rename, no delete(base)
        io.syncDirectory(base.parentFile!!)
        check(base.isFile && base.readBytes().contentEquals(bytes)) { "atomic_commit_mismatch" }
        StorageIoFaults.step("readback",base)
        check(oldReader().contentEquals(bytes)) { "atomic_readback_mismatch" }
        proof()
    }
}

/** Scoped fault seam: null on product threads; never supplies successful IO. */
internal object StorageIoFaults {
    val current=ThreadLocal<((String,File)->Unit)?>()
    fun step(point:String,file:File) { current.get()?.invoke(point,file) }
}
