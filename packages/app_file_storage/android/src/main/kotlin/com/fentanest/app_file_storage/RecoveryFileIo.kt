package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest

/** Crash-step vocabulary for a split synced write. Point names stay with the
 * caller (recovery journal, probe); the boundary only guarantees the order:
 * first half, second half, file sync, close. */
data class SplitSyncPoints(
    val half: String,
    val beforeSync: String,
    val afterSync: String,
    val afterClose: String,
)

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
        fun open(context: Context, root: File): RecoveryFileIo {
            val trusted = StoragePaths.withinAny(
                StoragePaths.privateRoots(context.applicationContext),
                root,
            )
            require(trusted.isDirectory) { "복구 저장 위치를 확인하지 못했어요." }
            return RecoveryFileIo(trusted.canonicalFile)
        }
    }

    private fun owned(file: File): File {
        val target = StoragePaths.within(root, file)
        require(target.parentFile == root) { "복구 저장 위치를 확인하지 못했어요." }
        return target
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
