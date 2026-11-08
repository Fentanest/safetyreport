package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

/** Private writes shared by all engines, with process and OS locks. */
object PrivateFiles {
    private val activities = ConcurrentHashMap<String, String>()
    private val activeDirectories = ConcurrentHashMap.newKeySet<String>()
    private val activityGate = Any()
    private val locks = ConcurrentHashMap<String, Any>()

    fun path(context: Context, path: String): File =
        StoragePaths.withinAny(StoragePaths.privateRoots(context), File(path))

    fun ensureDirectory(context: Context, path: String): File = path(context, path).apply {
        check(isDirectory || mkdirs()) { "저장할 폴더를 만들지 못했어요." }
    }

    fun temp(context: Context, path: String, prefix: String): File {
        require(prefix.matches(Regex("[A-Za-z0-9_-]+")))
        val directory = ensureDirectory(context, path)
        repeat(5) {
            val target = File(directory, prefix + java.util.UUID.randomUUID())
            synchronized(activityGate) { if (target.mkdir()) { activeDirectories.add(target.canonicalPath); return target.canonicalFile } }
        }
        error("임시 폴더를 만들지 못했어요.")
    }

    fun remove(context: Context, path: String, recursive: Boolean) {
        val file = path(context, path)
        require(file !in StoragePaths.privateRoots(context).map { it.canonicalFile })
        try {
            if (file.exists()) check(if (recursive) removeTree(file) else file.delete()) { "임시 파일을 정리하지 못했어요." }
        } finally { activeDirectories.removeIf { it == file.path || it.startsWith(file.path + File.separator) } }
    }

    fun beginActivity(context: Context, targetPath: String): String = synchronized(activityGate) {
        val canonical = path(context, targetPath).path
        val token = java.util.UUID.randomUUID().toString()
        activities[token] = canonical
        token
    }
    fun endActivity(token: String) = synchronized(activityGate) { activities.remove(token); Unit }

    fun isStagingActive(path: String): Boolean = activeDirectories.contains(path)
    fun releaseStaging(paths: Collection<String>) = synchronized(activityGate) { activeDirectories.removeAll(paths.toSet()) }

    fun removeIfInactive(context: Context, targetPath: String, recursive: Boolean): Boolean = synchronized(activityGate) {
        val file = path(context, targetPath)
        if ((activeDirectories + activities.values).any { it == file.path || it.startsWith(file.path + File.separator) || file.path.startsWith(it + File.separator) }) return@synchronized false
        remove(context, file.path, recursive)
        true
    }

    fun move(context: Context, source: File, targetPath: String) {
        mutate(context, targetPath) { target ->
            val input = path(context, source.path)
            require(input != target && input.isFile)
            RandomAccessFile(input, "rw").use { it.fd.sync() }
            check(input.renameTo(target)) { "파일 저장을 마치지 못했어요." }
        }
    }

    private fun removeTree(file: File): Boolean {
        if (StoragePaths.isLink(file)) return file.delete()
        if (file.isDirectory) for (child in file.listFiles() ?: return false) if (!removeTree(child)) return false
        return file.delete()
    }

    fun write(context: Context, targetPath: String, bytes: ByteArray, recoverRawTmp: Boolean) {
        mutate(context, targetPath) { target ->
            if (recoverRawTmp) recoverLegacyRaw(target)
            atomic(target) { output -> output.write(bytes) }
        }
    }

    fun copy(context: Context, source: File, targetPath: String) {
        mutate(context, targetPath) { target ->
            val input = StoragePaths.source(context, source)
            require(input != target)
            atomic(target) { output -> input.inputStream().use { it.copyTo(output, 64 * 1024) } }
        }
    }

    internal fun readChecked(context:Context,path:String,validate:(ByteArray)->Unit):ByteArray? {
        var result:ByteArray?=null
        mutate(context,path) { target ->
            var live=true
            try { result=CheckedAtomicState(target,{check(live);this.path(context,path)}).read(validate) } finally {live=false}
        }
        return result
    }
    internal fun writeChecked(context:Context,path:String,bytes:ByteArray,validate:(ByteArray)->Unit) {
        mutate(context,path) { target ->
            var live=true
            try {CheckedAtomicState(target,{check(live);this.path(context,path)}).writeCompatibleEmpty(bytes,validate)}finally{live=false}
        }
    }
    internal fun writeGenerated(context:Context,path:String,write:(java.io.OutputStream)->Unit) {
        mutate(context,path) { target -> atomic(target,write) }
    }
    private fun mutate(context: Context, targetPath: String, action: (File) -> Unit) {
        val target = path(context, targetPath)
        synchronized(locks.computeIfAbsent(target.path) { Any() }) {
            val lockDirectory = ensureDirectory(context, File(target.parentFile, ".app-file-storage").path)
            val name = MessageDigest.getInstance("SHA-256").digest(target.name.toByteArray()).joinToString("") { "%02x".format(it) }
            val lockFile = path(context, File(lockDirectory, "$name.lock").path)
            RandomAccessFile(lockFile, "rw").use { handle -> handle.channel.lock().use {
                // Revalidate after waiting for another process/engine.
                path(context, targetPath)
                action(target)
            } }
        }
    }

    private fun recoverLegacyRaw(target: File) {
        val old = File(target.path + ".tmp")
        if (StoragePaths.isLink(old) || !old.isFile || !target.isFile) return
        val valid = runCatching { target.length() <= 16 * 1024 * 1024 && JsonFiles.completeObject(target.readBytes()) }.getOrDefault(false)
        if (valid) check(old.delete()) { "남은 임시 파일을 정리하지 못했어요." }
    }

    private fun atomic(target: File, write: (FileOutputStream) -> Unit) {
        val pending = StoragePaths.within(target.parentFile!!, File(target.path + ".file-storage-part"))
        try {
            FileOutputStream(pending).use { output -> write(output); output.fd.sync() }
            check(pending.renameTo(target)) { "파일 저장을 마치지 못했어요." }
        } finally {
            if (pending.exists()) check(pending.delete()) { "임시 파일을 정리하지 못했어요." }
        }
    }
}
