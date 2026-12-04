package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import android.system.Os
import java.util.UUID

/** Crash-step vocabulary for a split synced write. Point names stay with the
 * caller (recovery journal, probe); the boundary only guarantees the order:
 * first half, second half, file sync, close. */
data class SplitSyncPoints(
    val half: String,
    val beforeSync: String,
    val afterSync: String,
    val afterClose: String,
)

/** Crash-step vocabulary of [RecoveryFileIo.writeAtomicFrom], in order: the staged bytes are written, the staged
 * file is synced and closed, it is moved to the final name, the final directory is synced. */
data class AtomicMovePoints(
    val written: String,
    val fileSynced: String,
    val moved: String,
    val directorySynced: String,
)

/** Atomic placement of the fully written file. */
enum class AtomicPlace {
    /** One rename replaces the old file: a reader sees the old or the new bytes, never a mix. */
    REPLACE,
}

/** File-rooted recovery IO without a Context on each call.
 *
 * The root is pinned once at [open] inside the app-private roots
 * ([StoragePaths.privateRoots]); every operation re-checks containment in the
 * canonical root and stays in the flat recovery namespace, otherwise it
 * refuses. Raw syscalls go through [NativeStorage.systemCallsForTest] when a
 * test installs it (Robolectric cannot open directory FDs); Android
 * production always executes the real syscalls.
 */
class RecoveryFileIo private constructor(val root: File) {
    companion object {
        private const val ATOMIC_PREFIX = "atomic-"
        private const val ATOMIC_SUFFIX = ".part"

        fun open(context: Context, root: File): RecoveryFileIo {
            val trusted = StoragePaths.withinAny(
                StoragePaths.privateRoots(context.applicationContext),
                root,
            )
            require(trusted.isDirectory) { "복구 저장 위치를 확인하지 못했어요." }
            return RecoveryFileIo(trusted.canonicalFile)
        }

        /** Creates or reopens one checked directory directly under the app cache. */
        fun openCacheSubdir(context: Context, name: String): RecoveryFileIo =
            open(context, context.applicationContext.cacheDir).ownedSubfolder(name)
    }

    private fun owned(file: File): File {
        val target = StoragePaths.within(root, file)
        require(target.parentFile == root) { "복구 저장 위치를 확인하지 못했어요." }
        return target
    }

    /** Identity of a fixed regular file with no other links, or null for an absent name. */
    fun singleLinkIdentity(file: File, expectedSize: Long? = null): PublishSyscalls.Identity? {
        val target = owned(file)
        return NativeStorage.effectivePublishSyscalls().stat(target.path)?.also {
            require(it.regular && it.nlink == 1L)
            if (expectedSize != null) {
                require(RandomAccessFile(target, "r").use { it.length() } == expectedSize)
            }
        }
    }

    /** Split write with a file sync: torn content on a mid-write crash stays
     * detectable by the caller, exactly like the previous direct write. */
    fun writeSplitSynced(
        file: File,
        bytes: ByteArray,
        splitAt: Int,
        step: (String) -> Unit,
        points: SplitSyncPoints,
    ) {
        val target = owned(file)
        require(bytes.isNotEmpty() && splitAt in 0..bytes.size) {
            "복구 저장 위치를 확인하지 못했어요."
        }
        FileOutputStream(target).use { out ->
            out.write(bytes, 0, splitAt)
            step(points.half)
            out.write(bytes, splitAt, bytes.size - splitAt)
            step(points.beforeSync)
            out.fd.sync()
            step(points.afterSync)
        }
        step(points.afterClose)
    }

    /** Read-only handle sync of a committed file. */
    fun syncFd(file: File) {
        val target = owned(file)
        require(target.isFile) { "복구 저장 위치를 확인하지 못했어요." }
        RandomAccessFile(target, "r").use { it.fd.sync() }
    }

    /** Streamed byte-identical work copy with a SHA-256 readback digest. */
    fun copyStreamedSha256(source: File, target: File): String {
        val input = owned(source)
        val output = owned(target)
        require(input != output && input.isFile) { "복구 저장 위치를 확인하지 못했어요." }
        val digest = MessageDigest.getInstance("SHA-256")
        input.inputStream().use { inp ->
            FileOutputStream(output).use { out ->
                val chunk = ByteArray(64 * 1024)
                while (true) {
                    val n = inp.read(chunk)
                    if (n < 0) break
                    out.write(chunk, 0, n)
                    digest.update(chunk, 0, n)
                }
                out.fd.sync()
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    /** D274 §1.2.2: the same streamed byte-identical copy, but into ANOTHER pinned recovery root (the restart
     * port copies the control family under `cacheDir/restart-probe/`, never next to the original). The source
     * must sit directly in this root and the target directly in [targetIo]'s root; links and escapes are refused
     * by both containment checks, and an existing target is never overwritten. */
    fun copyStreamedSha256To(source: File, targetIo: RecoveryFileIo, target: File): String {
        val input = owned(source)
        val output = targetIo.owned(target)
        require(input != output && input.isFile && !output.exists()) { "복구 저장 위치를 확인하지 못했어요." }
        val digest = MessageDigest.getInstance("SHA-256")
        input.inputStream().use { inp ->
            FileOutputStream(output).use { out ->
                val chunk = ByteArray(64 * 1024)
                while (true) {
                    val n = inp.read(chunk)
                    if (n < 0) break
                    out.write(chunk, 0, n)
                    digest.update(chunk, 0, n)
                }
                out.fd.sync()
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it) }
    }

    /**
     * Atomic write with NO new name in this root (the `.tmp` of an in-place write would be a new name next to the
     * final one): the bytes are written and fsynced to a temporary file directly under [staging]'s root, then moved
     * to [target] directly under this root by one rename, then this root is synced. The final name only ever holds
     * complete bytes. A failed move THROWS — never an in-place write instead.
     *
     * [staging] (TORN-WRITES decision): never this root itself, never a root that contains this root; when it lies
     * inside this root it must be ONE dedicated real sub-folder directly under it (no deeper path, no link), so the
     * move stays on the same file system and this root's flat namespace only gains that folder name. A leftover
     * staged file (a crash before the move) is removed by [sweepAtomicStaging] on the staging root.
     */
    fun writeAtomicFrom(staging: RecoveryFileIo, target: File, bytes: ByteArray, place: AtomicPlace, step: (String) -> Unit, points: AtomicMovePoints) {
        val output = owned(target)
        requireStagingRoot(staging)
        val temp = staging.owned(File(staging.root, ATOMIC_PREFIX + UUID.randomUUID() + ATOMIC_SUFFIX))
        try {
            FileOutputStream(temp).use { out ->
                out.write(bytes)
                step(points.written)
                out.fd.sync()
            }
            step(points.fileSynced)
            val host = NativeStorage.systemCallsForTest
            when (place) {
                AtomicPlace.REPLACE -> if (host != null) host.rename(temp, output) else Os.rename(temp.path, output.path)
            }
            step(points.moved)
            AndroidStateIo.syncDirectory(root)
            step(points.directorySynced)
        } catch (error: Throwable) {
            // The staged copy is ours and never read: remove it now when possible; a crash leaves it to the sweep.
            if (temp.exists()) runCatching { check(temp.delete()) }.exceptionOrNull()?.let { error.addSuppressed(it) }
            throw error
        }
    }

    /**
     * The owned, fixed-name folder directly under this root, opened (created when
     * absent) by the storage owner, so no other module creates a directory itself. [name] is one plain segment; the
     * folder must resolve directly under this root (no escape, no deeper path), must not be a link, and an existing
     * non-directory at that name is refused. An existing folder is reused as it is.
     */
    fun ownedSubfolder(name: String): RecoveryFileIo {
        require(name.matches(Regex("[A-Za-z0-9_.-]{1,64}")) && name != "." && name != "..") { "복구 저장 위치를 확인하지 못했어요." }
        val requested = File(root, name)
        require(!StoragePaths.isLink(requested)) { "복구 저장 위치를 확인하지 못했어요." }
        val dir = StoragePaths.within(root, requested)
        require(dir.parentFile == root) { "복구 저장 위치를 확인하지 못했어요." }
        if (!dir.exists()) check(dir.mkdir() || dir.isDirectory) { "복구 저장 위치를 확인하지 못했어요." }
        require(dir.isDirectory && !StoragePaths.isLink(dir) && dir.canonicalFile == dir.absoluteFile) { "복구 저장 위치를 확인하지 못했어요." }
        return RecoveryFileIo(dir.canonicalFile)
    }

    private fun requireStagingRoot(staging: RecoveryFileIo) {
        val inside = contains(root, staging.root)
        // Never this root itself nor a root around it (`contains` includes equality).
        require(!contains(staging.root, root)) { "복구 저장 위치를 확인하지 못했어요." }
        if (inside) {
            val direct = File(root, staging.root.name)
            require(staging.root.parentFile == root && !StoragePaths.isLink(direct) && direct.isDirectory && direct.canonicalFile == staging.root) {
                "복구 저장 위치를 확인하지 못했어요."
            }
        }
    }

    /** Removes the staged files [writeAtomicFrom] left in THIS (staging) root after a crash: only regular, non-link
     * `atomic-*.part` files directly in it. The caller holds the lock that serializes its own writes; anything else
     * in the folder is left alone. */
    fun sweepAtomicStaging() {
        for (f in root.listFiles() ?: throw java.io.IOException("복구 저장 위치를 확인하지 못했어요.")) {
            if (f.name.startsWith(ATOMIC_PREFIX) && f.name.endsWith(ATOMIC_SUFFIX) && !StoragePaths.isLink(f) && f.isFile) removeOwned(f)
        }
    }

    private fun contains(outer: File, inner: File): Boolean =
        inner == outer || inner.path.startsWith(outer.path.trimEnd(File.separatorChar) + File.separator)

    /** Checked delete of an owned file. Missing files are left alone. */
    fun removeOwned(file: File) {
        val target = owned(file)
        if (!target.exists()) return
        require(target.isFile) { "복구 저장 위치를 확인하지 못했어요." }
        StorageIoFaults.step("remove", target)
        val host = NativeStorage.systemCallsForTest
        if (host != null) {
            host.remove(target)
            return
        }
        check(target.delete()) { "임시 파일을 정리하지 못했어요." }
    }
}
