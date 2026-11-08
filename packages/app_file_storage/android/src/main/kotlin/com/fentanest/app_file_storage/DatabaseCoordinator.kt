package com.fentanest.app_file_storage

import android.system.Os
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.channels.FileLock
import java.nio.channels.OverlappingFileLockException

/** Connection IO foundation. No SQL/engine callbacks, owner/epoch/TTL decisions.
 * Three ranges in one permanent inode: 0=open admission, 1=connection lifetime,
 * 2=SQL write. tryLock only: callers close/drain on their own execution queues.
 * No production C caller participates until the separately reviewed C2 wiring.
 */
class DatabaseCoordinator internal constructor(
    file: File,
    private val identity: (File) -> String = { Os.lstat(it.path).let { s -> "${s.st_dev}:${s.st_ino}" } },
) {
    /** [range]: 0=open admission, 1=connection lifetime, 2=SQL write (diagnostics only). */
    class Busy(val range: Int = -1) : IllegalStateException("database_coordinator_busy")
    private val file = file.canonicalFile
    internal class Slot(val handle: RandomAccessFile, val inode: String) {
        val locks = mutableMapOf<Int, FileLock>()
        val references = mutableMapOf<Int, Int>()
    }
    companion object { private val slots = mutableMapOf<String, Slot>() }
    private fun slot(): Slot {
        file.parentFile!!.let { check(it.isDirectory || it.mkdirs()) }
        val existing = slots[file.path]
        if (existing != null) { check(identity(file) == existing.inode) { "database_lock_inode_changed" }; return existing }
        val handle = RandomAccessFile(file, "rw")
        try { return Slot(handle, identity(file)).also { slots[file.path] = it } }
        catch (e: Exception) { handle.close(); throw e }
    }
    private fun acquire(range: Int, shared: Boolean): Lease = synchronized(slots) {
        val slot = slot()
        val held = slot.locks[range]
        if (held != null) {
            if (!shared || !held.isShared) throw Busy(range)
        } else {
            val lock = try { slot.handle.channel.tryLock(range.toLong(), 1, shared) } catch (_: OverlappingFileLockException) { null }
            if (lock == null) {
                if (slot.locks.isEmpty()) { slot.handle.close(); slots.remove(file.path) }
                throw Busy(range)
            }
            slot.locks[range] = lock
        }
        slot.references[range] = (slot.references[range] ?: 0) + 1
        Lease(this, slot, range)
    }
    class Lease internal constructor(private val coordinator: DatabaseCoordinator, private val slot: Slot, private val range: Int) : Closeable {
        private var closed = false
        internal fun check() = synchronized(slots) {
            check(!closed && slot.locks[range]?.isValid == true && coordinator.identity(coordinator.file) == slot.inode) { "database_lease_invalid" }
        }
        override fun close() = synchronized(slots) {
            if (closed) return@synchronized
            closed = true
            val refs = slot.references.getValue(range) - 1
            if (refs == 0) { slot.locks.remove(range)!!.release(); slot.references.remove(range) }
            else slot.references[range] = refs
            if (slot.locks.isEmpty()) { slot.handle.close(); slots.remove(coordinator.file.path) }
        }
    }
    class Connection internal constructor(private val coordinator: DatabaseCoordinator, private val lease: Lease) : Closeable {
        internal fun checkFor(database: File) { lease.check(); require(coordinator.file == File(database.canonicalPath + ".file-storage-connection.lock")) }
        private val writes = mutableSetOf<Write>()
        @Synchronized fun beginWrite(): Write {
            lease.check()
            return Write(this, coordinator.acquire(2, true)).also { writes.add(it) }
        }
        @Synchronized fun exclusiveWrites(): Write {
            lease.check()
            return Write(this, coordinator.acquire(2, false)).also { writes.add(it) }
        }
        @Synchronized internal fun finished(write: Write) { writes.remove(write) }
        @Synchronized override fun close() { check(writes.isEmpty()) { "database_write_not_closed" }; lease.close() }
    }
    class Write internal constructor(private val connection: Connection, private val lease: Lease) : Closeable {
        override fun close() { lease.close(); connection.finished(this) }
    }
    class Drain internal constructor(private val coordinator: DatabaseCoordinator, private val admission: Lease) : Closeable {
        private var exchange: Exchange? = null
        @Synchronized fun tryExchange(): Exchange {
            admission.check(); check(exchange == null)
            return Exchange(coordinator, coordinator.acquire(1, false), admission).also { exchange = it }
        }
        @Synchronized override fun close() { exchange?.close(); exchange = null; admission.close() }
    }
    class Exchange internal constructor(private val coordinator: DatabaseCoordinator, private val lease: Lease, private val admission: Lease) : Closeable {
        internal fun checkFor(database: File) {
            lease.check(); admission.check()
            require(coordinator.file == File(database.canonicalPath + ".file-storage-connection.lock"))
        }
        override fun close() = lease.close()
    }
    fun openConnection(): Connection = acquire(0, true).use { Connection(this, acquire(1, true)) }
    fun beginDrain(): Drain = Drain(this, acquire(0, false))
}
