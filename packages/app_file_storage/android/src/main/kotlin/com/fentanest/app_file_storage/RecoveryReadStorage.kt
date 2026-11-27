package com.fentanest.app_file_storage

import android.content.Context
import android.os.ParcelFileDescriptor
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.system.StructStat
import java.io.Closeable
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.nio.channels.Channels
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.SecureDirectoryStream
import java.nio.file.StandardOpenOption.READ
import java.nio.file.attribute.BasicFileAttributeView
import java.security.MessageDigest
import java.util.UUID

/** Closed failures crossing the F6 channel. No source names or platform error details. */
class RecoverySourceFailure(val kind: Kind) : IOException(kind.name) {
    enum class Kind { unsafePath, changedFamily }
}

private fun unsafe(): Nothing = throw RecoverySourceFailure(RecoverySourceFailure.Kind.unsafePath)
private fun changed(): Nothing = throw RecoverySourceFailure(RecoverySourceFailure.Kind.changedFamily)

internal enum class SourceType { DIRECTORY, FILE, OTHER }
internal data class SourceStat(
    val identity: Any,
    val type: SourceType,
    val size: Long,
    val modified: Any,
    val changedAt: Any,
) {
    fun sameFile(other: SourceStat) = identity == other.identity && type == other.type
}

internal interface SourceDirectory : Closeable {
    val identity: SourceStat
    fun stat(name: String): SourceStat?
    fun directory(name: String, expected: SourceStat): SourceDirectory
    fun names(): List<String>
    fun <T> read(name: String, expected: SourceStat, block: (InputStream) -> T): T
    fun <T> sharedLock(name: String, expected: SourceStat, block: () -> T): T
}

internal class AndroidSourceDirectory private constructor(private val fd: ParcelFileDescriptor) : SourceDirectory {
    private val anchor = File("/proc/self/fd/${fd.fd}")
    override val identity = Os.fstat(fd.fileDescriptor).sourceStat()

    private fun child(name: String) = File(anchor, name).path

    override fun stat(name: String): SourceStat? = try {
        Os.lstat(child(name)).sourceStat()
    } catch (error: ErrnoException) {
        if (error.errno == OsConstants.ENOENT) null else throw error
    }

    private fun openChild(name: String, extraFlags: Int) = try {
        Os.open(child(name), flags or extraFlags, 0)
    } catch (error: ErrnoException) {
        when (error.errno) {
            OsConstants.ENOENT -> changed()
            OsConstants.ELOOP, OsConstants.ENOTDIR -> unsafe()
            else -> throw error
        }
    }

    override fun directory(name: String, expected: SourceStat): SourceDirectory {
        val raw = openChild(name, directoryOnly)
        try {
            if (!expected.sameFile(Os.fstat(raw).sourceStat())) changed()
            return adopt(ParcelFileDescriptor.dup(raw))
        } finally {
            Os.close(raw)
        }
    }

    override fun names(): List<String> = anchor.list()?.toList() ?: throw IOException("source inventory")
    override fun close() = fd.close()

    override fun <T> read(name: String, expected: SourceStat, block: (InputStream) -> T): T {
        val raw = openChild(name, OsConstants.O_NONBLOCK)
        try {
            if (Os.fstat(raw).sourceStat() != expected) changed()
            val duplicate = ParcelFileDescriptor.dup(raw)
            val value = ParcelFileDescriptor.AutoCloseInputStream(duplicate).use(block)
            if (Os.fstat(raw).sourceStat() != expected || stat(name) != expected) changed()
            return value
        } finally {
            Os.close(raw)
        }
    }

    override fun <T> sharedLock(name: String, expected: SourceStat, block: () -> T): T =
        read(name, expected) { stream ->
            (stream as FileInputStream).channel.lock(0, Long.MAX_VALUE, true).use { block() }
        }

    companion object {
        private val flags get() = OsConstants.O_RDONLY or OsConstants.O_NOFOLLOW or OsConstants.O_CLOEXEC

        // O_DIRECTORY is not in the public Android SDK. Use the matching Linux
        // ABI bits from the NDK fcntl.h headers, selected by Bionic's O_NOFOLLOW.
        private val directoryOnly get() = when (OsConstants.O_NOFOLLOW) {
            0x8000 -> 0x4000 // ARM and AArch64
            0x20000 -> 0x10000 // x86, x86-64, and asm-generic
            else -> error("unsupported directory open flags")
        }

        private fun adopt(fd: ParcelFileDescriptor): AndroidSourceDirectory = try {
            AndroidSourceDirectory(fd)
        } catch (error: Exception) {
            fd.close()
            throw error
        }

        fun open(root: File): SourceDirectory {
            val expected = Os.lstat(root.path).sourceStat()
            if (expected.type != SourceType.DIRECTORY) unsafe()
            val raw = Os.open(root.path, flags or directoryOnly, 0)
            try {
                if (!expected.sameFile(Os.fstat(raw).sourceStat())) changed()
                return adopt(ParcelFileDescriptor.dup(raw))
            } finally {
                Os.close(raw)
            }
        }

        private fun StructStat.sourceStat() = SourceStat(
            st_dev to st_ino,
            when {
                OsConstants.S_ISDIR(st_mode) -> SourceType.DIRECTORY
                OsConstants.S_ISREG(st_mode) -> SourceType.FILE
                else -> SourceType.OTHER
            },
            st_size,
            if (android.os.Build.VERSION.SDK_INT >= 27) st_mtim.let { it.tv_sec to it.tv_nsec } else st_mtime,
            if (android.os.Build.VERSION.SDK_INT >= 27) st_ctim.let { it.tv_sec to it.tv_nsec } else st_ctime,
        )
    }
}

/** Host tests use the JVM's actual descriptor-relative filesystem provider. Robolectric's
 * shadow Linux ignores open flags and supplies synthetic stat values. */
private class JvmSourceDirectory(private val directory: SecureDirectoryStream<Path>) : SourceDirectory {
    private fun BasicFileAttributeView.stat(): SourceStat {
        val attrs = readAttributes()
        return SourceStat(
            attrs.fileKey() ?: throw IOException("file identity missing"),
            when {
                attrs.isDirectory -> SourceType.DIRECTORY
                attrs.isRegularFile -> SourceType.FILE
                else -> SourceType.OTHER
            },
            attrs.size(), attrs.lastModifiedTime(), attrs.creationTime(),
        )
    }

    override val identity get() = directory.getFileAttributeView(BasicFileAttributeView::class.java).stat()

    override fun stat(name: String): SourceStat? = try {
        directory.getFileAttributeView(Path.of(name), BasicFileAttributeView::class.java, NOFOLLOW_LINKS).stat()
    } catch (_: NoSuchFileException) {
        null
    }

    override fun directory(name: String, expected: SourceStat): SourceDirectory = try {
        JvmSourceDirectory(directory.newDirectoryStream(Path.of(name), NOFOLLOW_LINKS)).also {
            if (!expected.sameFile(it.identity)) {
                it.close()
                changed()
            }
        }
    } catch (error: java.nio.file.FileSystemException) {
        val current = stat(name)
        if (current?.type == SourceType.OTHER) unsafe()
        if (current == null || !expected.sameFile(current)) changed()
        throw error
    }

    override fun names(): List<String> = directory.newDirectoryStream(Path.of("."), NOFOLLOW_LINKS).use {
        it.map { path -> path.fileName.toString() }
    }

    override fun close() = directory.close()

    private fun <T> openFile(name: String, expected: SourceStat, block: (FileChannel) -> T): T = try {
        directory.newByteChannel(Path.of(name), setOf(READ, NOFOLLOW_LINKS)).use { channel ->
            if (stat(name) != expected || channel.size() != expected.size) changed()
            val value = block(channel as FileChannel)
            if (stat(name) != expected || channel.size() != expected.size) changed()
            value
        }
    } catch (error: java.nio.file.FileSystemException) {
        val current = stat(name)
        if (current?.type == SourceType.OTHER) unsafe()
        if (current == null || !expected.sameFile(current)) changed()
        throw error
    }

    override fun <T> read(name: String, expected: SourceStat, block: (InputStream) -> T): T =
        openFile(name, expected) { block(Channels.newInputStream(it)) }

    override fun <T> sharedLock(name: String, expected: SourceStat, block: () -> T): T =
        openFile(name, expected) { channel ->
            channel.lock(0, Long.MAX_VALUE, true).use { block() }
        }

    companion object {
        fun pid() = File("/proc/self").canonicalFile.name.toLong()
        fun processGone(pid: Int) = Files.notExists(Path.of("/proc/$pid"))

        fun open(root: File): SourceDirectory {
            val parent = root.parentFile ?: throw IOException("source root parent")
            val stream = Files.newDirectoryStream(parent.toPath())
            stream.use {
                val secure = it as? SecureDirectoryStream<Path> ?: throw IOException("secure directory unavailable")
                val dir = JvmSourceDirectory(secure)
                val expected = dir.stat(root.name) ?: throw IOException("source root missing")
                if (expected.type != SourceType.DIRECTORY) unsafe()
                return dir.directory(root.name, expected)
            }
        }
    }
}

/**
 * Kotlin-only recovery port. Callers select a fixed OS root and private relative names.
 * The only file exposed for SQLite opening is a disposable cache copy.
 */
class RecoveryReadStorage(private val context: Context) {
    private companion object {
        val scratchCleanupLock = Any()
    }

    enum class Root { NO_BACKUP, FILES, DATABASES, DATA, FLUTTER }
    class SqliteCopy internal constructor(
        val file: File,
        val identity: Any,
        val bytes: Long,
        val baseIdentity: String,
        val contentFingerprint: String,
    )

    private val roots = StoragePaths.recoveryRoots(context)
    private val noBackup = roots.getValue(Root.NO_BACKUP)
    private val files = roots.getValue(Root.FILES)
    private val data = roots.getValue(Root.DATA)
    private val cache = context.cacheDir.canonicalFile

    init {
        listOf(noBackup, files, cache, data).distinct().forEach { openRoot(it).close() }
    }

    private val androidVm get() = System.getProperty("java.vm.name") == "Dalvik"

    private fun openRoot(root: File): SourceDirectory =
        if (androidVm) AndroidSourceDirectory.open(root) else JvmSourceDirectory.open(root)

    private fun components(relative: String): List<String> =
        if (relative.isEmpty()) emptyList() else relative.split('/').also { parts ->
            if (parts.any { it.isEmpty() || it == "." || it == ".." || '\u0000' in it }) unsafe()
        }

    private fun <T> inDirectory(
        root: Root,
        relative: String,
        missing: T,
        databaseName: String = "community.db",
        block: (SourceDirectory) -> T,
    ): T {
        val start = when (root) {
            Root.NO_BACKUP -> noBackup
            Root.FILES -> files
            Root.DATABASES, Root.DATA, Root.FLUTTER -> data
        }
        val prefix = when (root) {
            Root.DATABASES -> listOf("databases")
            Root.FLUTTER -> listOf("app_flutter")
            else -> emptyList()
        }
        fun validateDatabaseGetter() {
            val reported = context.getDatabasePath(databaseName).absoluteFile
            val canonical = File(data, "databases/$databaseName")
            val original = File(context.applicationInfo.dataDir, "databases/$databaseName").absoluteFile
            if (reported != original && reported != canonical &&
                (reported.name != canonical.name || reported.parentFile?.name != "databases" ||
                    reported.parentFile?.parentFile?.canonicalFile != data)) unsafe()
        }
        val parts = prefix + components(relative)
        fun descend(parent: SourceDirectory, index: Int): T {
            if (index == parts.size) return block(parent)
            val name = parts[index]
            val stat = parent.stat(name) ?: return missing
            if (stat.type != SourceType.DIRECTORY) unsafe()
            val result = parent.directory(name, stat).use {
                // getDatabasePath can create the databases directory. Only ask
                // after its original entry was verified and opened.
                if (root == Root.DATABASES && index == 0) validateDatabaseGetter()
                descend(it, index + 1)
            }
            val after = parent.stat(name) ?: changed()
            if (!stat.sameFile(after)) changed()
            return result
        }
        return openRoot(start).use { rootFd ->
            val result = descend(rootFd, 0)
            openRoot(start).use { if (!rootFd.identity.sameFile(it.identity)) changed() }
            result
        }
    }

    private fun <T> atFile(root: Root, relative: String, missing: T, block: (SourceDirectory, String, SourceStat) -> T): T {
        val parts = components(relative)
        val name = parts.lastOrNull() ?: unsafe()
        return inDirectory(root, parts.dropLast(1).joinToString("/"), missing, databaseName = name) { dir ->
            val stat = dir.stat(name) ?: return@inDirectory missing
            if (stat.type != SourceType.FILE) unsafe()
            block(dir, name, stat)
        }
    }

    /** Only the two owner DB roles may resolve through this identity check. */
    internal fun ownerDbIdentity(requested: File): String {
        val name = requested.name
        if (name !in setOf("community.db", "standalone_reports.db", "standalone_reports_demo.db")) unsafe()
        val reported = context.getDatabasePath(name).absoluteFile
        val canonical = File(data, "databases/$name")
        if (requested.absoluteFile != reported && requested.absoluteFile != canonical) unsafe()
        return atFile<String?>(Root.DATABASES, name, null) { dir, leaf, stat ->
            dir.read(leaf, stat) {
                stat.identity.storageIdentity()
            }
        } ?: throw IOException("owner database missing")
    }

    /** Compare the historical OS spelling only after the role has been opened. */
    fun historicalRootIsAlias(root: Root, databaseName: String = "community.db"): Boolean =
        inDirectory(root, "", false, databaseName) {
            when (root) {
                Root.NO_BACKUP -> context.noBackupFilesDir.absoluteFile != noBackup
                Root.FILES -> context.filesDir.absoluteFile != files
                Root.DATABASES -> context.getDatabasePath(databaseName).absoluteFile.parentFile != File(data, "databases")
                Root.DATA, Root.FLUTTER -> false
            }
        }

    private fun Any.storageIdentity() = when (this) {
        is Pair<*, *> -> "$first:$second"
        else -> toString()
    }

    /** The two fixed OWNER database roles and the slot selected by their OS paths. */
    fun sameOwnerDbIdentities(personalName: String): Pair<String, String> {
        require(personalName in setOf("standalone_reports.db", "standalone_reports_demo.db"))
        return ownerDbIdentity(context.getDatabasePath("community.db")) to
            ownerDbIdentity(context.getDatabasePath(personalName))
    }

    fun requireD370OwnerLeases(personalName: String, engine: Any): Pair<String, String> {
        require(personalName in setOf("standalone_reports.db", "standalone_reports_demo.db"))
        val lock = PrivateFiles.requireOwnerSlotHold(context, File(data, "databases/community.db").path, engine)
        val exchange = DatabaseBridge.requireOwnerExchange(File(data, "databases/$personalName"), engine)
        return lock to exchange
    }

    fun controlBaseIdentity(): String? =
        atFile(Root.NO_BACKUP, "campaign_control_v1.db", null) { dir, name, stat ->
            dir.read(name, stat) { stat.identity.storageIdentity() }
        }

    fun sharedOwnerSlot(): Pair<String, ByteArray?> {
        val path = File(data, "databases/community.db").path
        val name = CreationScopeRecord.fileName(CreationScopeRecord.keyFor(path))
        return path to bytes(Root.NO_BACKUP, "creation-scope/$name", 16384)
    }

    fun names(root: Root, directory: String = ""): List<String>? =
        inDirectory(root, directory, null) { it.names() }

    fun size(root: Root, relative: String): Long? =
        atFile(root, relative, null) { dir, name, stat ->
            dir.read(name, stat) { stat.size }
        }

    fun bytes(root: Root, relative: String, limit: Int): ByteArray? =
        atFile(root, relative, null) { dir, name, stat ->
            if (stat.size > limit) throw IOException("source too large")
            dir.read(name, stat) {
                val bytes = ByteArray(stat.size.toInt())
                var offset = 0
                while (offset < bytes.size) {
                    val count = it.read(bytes, offset, bytes.size - offset)
                    if (count < 0) changed()
                    offset += count
                }
                if (it.read() != -1) changed()
                bytes
            }
        }

    enum class InventoryLock(val directory: String, val nameOnDisk: String) {
        SEQUENCE("community_attestation", "runtime.lock"),
        WORK_LOG("work_logs", "writer.lock"),
    }

    /** Coordinates with the existing exclusive writer without making a lock
     * file on an installation that has never written this store. */
    fun <T> withInventoryLock(role: InventoryLock, block: (List<String>) -> T): T? = synchronized(role) {
        inDirectory(Root.NO_BACKUP, role.directory, null) { dir ->
            val lock = dir.stat(role.nameOnDisk)
            if (lock == null) {
                val names = dir.names()
                val result = block(names)
                if (dir.names().toSet() != names.toSet() || dir.stat(role.nameOnDisk) != null) changed()
                result
            } else {
                if (lock.type != SourceType.FILE) unsafe()
                dir.sharedLock(role.nameOnDisk, lock) {
                    val names = dir.names()
                    block(names).also { if (dir.names().toSet() != names.toSet()) changed() }
                }
            }
        }

    }

    /** Stat only. Closing another local FD could release the sender's
     * process-scoped record lock on this inode. */
    fun verifySendLock(name: String) {
        if (!Regex("send-[0-9a-f-]{36}[.]lock").matches(name)) unsafe()
        if (atFile(Root.NO_BACKUP, "work_logs/$name", false) { _, _, _ -> true } != true) changed()
    }

    internal fun fingerprint(root: Root, relative: String): Pair<Long, String>? =
        atFile(root, relative, null) { dir, name, stat ->
            dir.read(name, stat) { input ->
                val digest = MessageDigest.getInstance("SHA-256")
                val buffer = ByteArray(64 * 1024)
                var total = 0L
                while (true) {
                    val n = input.read(buffer)
                    if (n < 0) break
                    digest.update(buffer, 0, n)
                    total += n
                }
                if (total != stat.size) changed()
                total to digest.digest().joinToString("") { "%02x".format(it) }
            }
        }

    /** Validates the fixed control lineage using the unchanged manifest rules. */
    fun verifyControlLineage() {
        DatabaseStartupRecovery.inspectOriginalControl(File(noBackup, "campaign_control_v1.db"), this)
    }

    fun treeSize(root: Root, relative: String, directoryOnly: Boolean = false): Long? {
        fun count(dir: SourceDirectory, name: String, stat: SourceStat): Long = when (stat.type) {
            SourceType.FILE -> dir.read(name, stat) { stat.size }
            SourceType.DIRECTORY -> dir.directory(name, stat).use { child ->
                val names = child.names()
                val size = names.sumOf { count(child, it, child.stat(it) ?: changed()) }
                if (child.names().toSet() != names.toSet() || dir.stat(name)?.sameFile(stat) != true) changed()
                size
            }
            SourceType.OTHER -> unsafe()
        }
        val parts = components(relative)
        val name = parts.lastOrNull() ?: unsafe()
        return inDirectory(root, parts.dropLast(1).joinToString("/"), null) { dir ->
            val stat = dir.stat(name) ?: return@inDirectory null
            if (directoryOnly && stat.type != SourceType.DIRECTORY) unsafe()
            count(dir, name, stat)
        }
    }

    private fun cleanupScratch(directory: File) {
        val files = directory.listFiles() ?: throw IOException("source scratch cleanup")
        for (file in files) if (!file.delete()) throw IOException("source scratch cleanup")
        if (!directory.delete()) throw IOException("source scratch cleanup")
    }

    private fun expiredScratch() = synchronized(scratchCleanupLock) {
        val name = Regex("""recovery-read-([1-9][0-9]*)-[0-9a-f-]{36}""")
        val entries = cache.listFiles() ?: throw IOException("source scratch inventory")
        for (entry in entries) {
            val match = name.matchEntire(entry.name) ?: continue
            val pid = match.groupValues[1].toIntOrNull() ?: continue
            // A PID reused since the snapshot is treated conservatively as live.
            val gone = if (androidVm) {
                try {
                    Os.kill(pid, 0)
                    false
                } catch (error: ErrnoException) {
                    error.errno == OsConstants.ESRCH
                }
            } else {
                JvmSourceDirectory.processGone(pid)
            }
            if (!gone) continue
            openRoot(cache).use { root ->
                val stat = root.stat(entry.name) ?: return@use
                if (stat.type != SourceType.DIRECTORY) unsafe()
                root.directory(entry.name, stat).use { cleanupScratch(entry) }
            }
        }
    }

    fun <T> sqlite(
        root: Root,
        base: String,
        retryChanged: Boolean = false,
        afterCopy: (() -> Unit)? = null,
        onSidecarOnly: (() -> T)? = null,
        read: (SqliteCopy?) -> T,
    ): T {
        if (components(base).size != 1) unsafe()
        expiredScratch()
        val attempts = if (retryChanged) 3 else 1
        repeat(attempts) { attempt ->
            try {
                return snapshot(root, base, afterCopy, onSidecarOnly, read)
            } catch (error: RecoverySourceFailure) {
                if (error.kind != RecoverySourceFailure.Kind.changedFamily || attempt == attempts - 1) throw error
                Thread.sleep(15L * (attempt + 1))
            }
        }
        error("unreachable")
    }

    private fun <T> snapshot(
        root: Root, base: String, afterCopy: (() -> Unit)?,
        onSidecarOnly: (() -> T)?, read: (SqliteCopy?) -> T,
    ): T {
        val suffixes = listOf("", "-wal", "-shm", "-journal")
        val pid = if (androidVm) android.os.Process.myPid().toLong() else JvmSourceDirectory.pid()
        val temp = File(cache, "recovery-read-$pid-${UUID.randomUUID()}")
        fun inventory(dir: SourceDirectory) = suffixes.associateWith { suffix ->
            dir.stat(base + suffix)?.also { if (it.type != SourceType.FILE) unsafe() }
        }
        fun hash(source: InputStream, destination: File? = null): Pair<Long, List<Byte>> {
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0L
            fun consume(output: java.io.OutputStream?) {
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = source.read(buffer)
                    if (count < 0) break
                    digest.update(buffer, 0, count)
                    output?.write(buffer, 0, count)
                    size += count
                }
            }
            if (destination == null) consume(null) else destination.outputStream().use(::consume)
            return size to digest.digest().toList()
        }
        var created = false
        var sidecarOnly = false
        var failure: Throwable? = null
        try {
            val copy = inDirectory<SqliteCopy?>(root, "", null, databaseName = base) { dir ->
                val before = inventory(dir)
                val primary = before.getValue("")
                if (primary?.size == 0L && listOf("-wal", "-journal").any { (before[it]?.size ?: 0L) > 0L }) changed()
                if (primary == null) {
                    if (inventory(dir) != before) changed()
                    sidecarOnly = before.values.any { it != null }
                    if (sidecarOnly && onSidecarOnly == null) changed()
                    return@inDirectory null
                }
                if (!temp.mkdir()) throw IOException("source scratch unavailable")
                created = true
                val hashes = before.mapNotNull { (suffix, stat) ->
                    if (stat == null || suffix == "-shm") return@mapNotNull null
                    val name = base + suffix
                    val result = dir.read(name, stat) { hash(it, File(temp, name)) }
                    if (result.first != stat.size) changed()
                    suffix to result
                }
                afterCopy?.invoke()
                for ((suffix, expected) in hashes) {
                    val name = base + suffix
                    if (dir.read(name, before.getValue(suffix)!!, { hash(it) }) != expected ||
                        File(temp, name).inputStream().use { hash(it) } != expected) changed()
                }
                val after = inventory(dir)
                if (suffixes.any { suffix ->
                    val a = before[suffix]
                    val b = after[suffix]
                    if (suffix == "-shm" && a != null && b != null) !a.sameFile(b) || a.size != b.size
                    else a != b
                }) changed()
                SqliteCopy(
                    File(temp, base), suffixes.map { before[it]?.identity }, primary.size,
                    primary.identity.storageIdentity(),
                    suffixes.joinToString("|") { part ->
                        val stat = before[part]
                        val hash = hashes.firstOrNull { it.first == part }?.second?.second?.joinToString("") { "%02x".format(it) }
                        "$part:${stat?.identity?.storageIdentity()}:${stat?.size}:$hash"
                    },
                )
            }
            // A stable sidecar-only inventory can prove presence, but there
            // are no main-file bytes to give SQLite or treat as an empty DB.
            return if (sidecarOnly) checkNotNull(onSidecarOnly).invoke() else read(copy)
        } catch (error: Throwable) {
            failure = error
            throw error
        } finally {
            if (created) {
                try {
                    cleanupScratch(temp)
                } catch (error: Exception) {
                    if (failure == null) throw error
                    failure.addSuppressed(error)
                }
            }
        }
    }
}
