package com.fentanest.app_file_storage

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.content.pm.PackageManager
import android.provider.MediaStore
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import java.io.File
import java.io.IOException

object PublicFiles {
    open class LocationRequired(cause: Exception? = null) : IOException("저장할 위치를 선택해 주세요.", cause)

    fun source(context: Context, path: String): File {
        val file = StoragePaths.within(context.cacheDir, File(path))
        require(file != context.cacheDir.canonicalFile) { "내보내기 임시 사본만 저장할 수 있어요." }
        require(file.isFile && file.length() > 0) { "저장할 파일을 준비하지 못했어요." }
        return file
    }

    fun databaseSource(context: Context, path: String): File = source(context, path).also {
        require(it.extension == "db") { "DB 내보내기 파일이 아니에요." }
    }

    @Synchronized
    fun publish(context: Context, source: File, filename: String, directory: String, replaceOwnedAutomatic: Boolean = false): Map<String, Any> = try {
        try {
            require(Regex("^(Documents|Download)/mysafetyreport(-staging)?/(sunwi/|downloads/|raw_details/)?$").matches(directory)) {
                "파일을 저장할 폴더가 올바르지 않아요."
            }
            if (replaceOwnedAutomatic) OwnedAutomaticFiles.validate(directory, filename)
            if (Build.VERSION.SDK_INT == 29) {
                // MediaStore provides no atomic replacement transaction for an
                // existing document's bytes. Never truncate it or create _2/_3
                // copies pretending to replace "latest". Keep the last file and
                // let the automatic caller record an unsaved notice.
                if (replaceOwnedAutomatic) {
                    val projection = arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH)
                    val rows = context.contentResolver.query(MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), projection,
                        "${MediaStore.MediaColumns.DISPLAY_NAME}=? AND ${MediaStore.MediaColumns.RELATIVE_PATH}=?", arrayOf(filename, directory), null)
                        ?: error("자동 파일을 확인하지 못했어요.")
                    rows.use { cursor ->
                        while (cursor.moveToNext()) if (cursor.getString(0) == filename && cursor.getString(1) == directory) throw OwnedAutomaticFiles.Unavailable()
                    }
                }
                publishSnapshot(context, source, filename, directory, replaceOwnedAutomatic)
            } else publishDirect(context, source, filename, directory, replaceOwnedAutomatic)
        } catch (e: Exception) {
            if (e is OwnedAutomaticFiles.Unavailable) throw e
            if (directory.startsWith("Documents/")) throw LocationRequired(e)
            throw e
        }
    } catch (e: Exception) {
        // Never pass exceptions to Log: their messages can contain private paths.
        val code = when (e) {
            is SecurityException -> "permission_denied"
            is IOException -> "file_io"
            is IllegalArgumentException -> "invalid_target"
            is IllegalStateException -> "incomplete"
            else -> "other"
        }
        Log.w("SR_DB_EXPORT", "failed step=publish code=$code")
        throw e
    }

    @Synchronized
    private fun publishDirect(context: Context, source: File, filename: String, directory: String, replaceOwnedAutomatic: Boolean): Map<String, Any> {
        if (Build.VERSION.SDK_INT <= 28 && ContextCompat.checkSelfPermission(context,
                android.Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            throw SecurityException("파일 저장 권한이 필요해요.")
        }
        val root = Environment.getExternalStoragePublicDirectory(
            if (directory.startsWith("Documents/")) Environment.DIRECTORY_DOCUMENTS else Environment.DIRECTORY_DOWNLOADS)
        val folder = StoragePaths.within(root, File(root, directory.trimEnd('/').substringAfter('/')))
        check(folder.isDirectory || folder.mkdirs()) { "파일을 저장할 폴더를 만들지 못했어요." }
        val name = File(filename).name
        require(name == filename && name.isNotBlank() && name != "." && name != ".." && !name.contains('\\'))
        val stem = name.substringBeforeLast('.', name)
        val extension = name.substringAfterLast('.', "").let { if (it.isEmpty()) "" else ".$it" }
        // The private lock is shared by every process/engine of this installation.
        // No empty destination is reserved: the first final-path write is rename.
        val locks = PrivateFiles.ensureDirectory(context, File(context.filesDir, ".app-file-storage-public-locks").path)
        val id = java.security.MessageDigest.getInstance("SHA-256").digest(folder.path.toByteArray()).joinToString("") { "%02x".format(it) }
        java.io.RandomAccessFile(StoragePaths.within(locks, File(locks, "$id.lock")), "rw").use { handle -> handle.channel.lock().use {
            val staging = StoragePaths.within(folder, File(folder, ".app-file-storage"))
            check(staging.isDirectory || staging.mkdir())
            // Only our generated staging names, under this locked folder, can
            // be abandoned. Never touch user JSON, DBs or legacy .json.tmp here.
            for (old in staging.listFiles() ?: emptyArray()) {
                if (old.name.matches(Regex("public-[a-f0-9-]+\\.part")) && !StoragePaths.isLink(old) && old.isFile)
                    check(old.delete()) { "미완료 파일을 정리하지 못했어요." }
            }
            val temporary = StoragePaths.within(staging, File(staging, "public-${java.util.UUID.randomUUID()}.part"))
            try {
                source.inputStream().use { input ->
                    java.io.FileOutputStream(temporary).use { out -> input.copyTo(out, 64 * 1024); out.fd.sync() }
                }
                check(temporary.length() == source.length() && temporary.length() > 0) { "파일 저장이 중간에 끊겼어요." }
                var index = 1
                var target = File(folder, name)
                if (!replaceOwnedAutomatic) {
                    while (StoragePaths.isLink(target) || target.exists()) {
                        index++
                        target = File(folder, "${stem}_${index}$extension")
                    }
                }
                target = StoragePaths.within(folder, target)
                val verifyOwnership = if (replaceOwnedAutomatic) OwnedAutomaticFiles.prepare(context, target, temporary) else ({})
                val uri = FileProvider.getUriForFile(context, "${context.packageName}.exports", target)
                verifyOwnership()
                check(temporary.renameTo(target)) { "파일 저장을 마치지 못했어요." }
                return mapOf("uri" to uri.toString(), "filename" to target.name, "location" to directory, "downloads" to false)
            } finally {
                if (temporary.exists()) check(temporary.delete()) { "미완료 파일을 정리하지 못했어요." }
                // The staging folder must stay next to the target so the final rename is atomic.
                // Once it is empty, remove it so no stray folder remains in the user's folder.
                // File.delete() refuses a non-empty folder and the folder lock is still held.
                if (!StoragePaths.isLink(staging) && staging.listFiles()?.isEmpty() == true) staging.delete()
            }
        } }
    }

    @androidx.annotation.RequiresApi(Build.VERSION_CODES.Q)
    private fun publishSnapshot(context: Context, source: File, filename: String, directory: String, exactName: Boolean = false): Map<String, Any> {
        check(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
        // Dart supplies AppStoragePaths' flavor-specific Documents root. Downloads
        // rejects Documents paths, so use the general Files collection instead.
        val resolver = context.contentResolver
        PendingExports.cleanup(context, directory)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, PendingExports.name(source.extension))
            put(MediaStore.MediaColumns.MIME_TYPE, android.webkit.MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(source.extension.lowercase()) ?: "application/octet-stream")
            put(MediaStore.MediaColumns.RELATIVE_PATH, directory)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        // Download is an explicit user choice, never an automatic retry.
        val collection = if (directory.startsWith("Documents/"))
            MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        else MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values)
            ?: error("파일을 저장할 폴더를 만들지 못했어요.")
        try {
            copy(context, source, uri)
            val completed = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, File(filename).name)
                put(MediaStore.MediaColumns.IS_PENDING, 0)
            }
            check(resolver.update(uri, completed, null, null) == 1)
            var actualName = File(filename).name
            var actualLocation = directory
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH), null, null, null)?.use {
                if (it.moveToFirst()) { actualName = it.getString(0); actualLocation = it.getString(1) }
            }
            check(!exactName || actualName == filename) { "자동 파일 이름이 겹쳐 저장하지 않았어요." }
            return mapOf("uri" to uri.toString(), "filename" to actualName, "location" to actualLocation, "downloads" to true) // Existing channel flag means a MediaStore URI, including Files.
        } catch (e: Exception) {
            try { resolver.delete(uri, null, null) } catch (_: Exception) { /* Keep the original failure. */ }
            throw e
        }
    }

    fun cleanupLegacyRaw(context: Context, name: String) {
        require(name in setOf("mysafetyreport", "mysafetyreport-staging"))
        if (Build.VERSION.SDK_INT <= 28 && ContextCompat.checkSelfPermission(context,
                android.Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) return
        for (root in listOf(Environment.DIRECTORY_DOCUMENTS, Environment.DIRECTORY_DOWNLOADS)) {
            val trusted = Environment.getExternalStoragePublicDirectory(root)
            val directory = runCatching { StoragePaths.within(trusted, File(trusted, "$name/raw_details")) }.getOrNull() ?: continue
            val files = directory.listFiles() ?: continue
            for (temporary in files) {
                if (!temporary.name.matches(Regex("[A-Za-z0-9_-]{1,64}\\.json\\.tmp")) ||
                    StoragePaths.isLink(temporary) || !temporary.isFile) continue
                val target = File(directory, temporary.name.removeSuffix(".tmp"))
                val valid = runCatching {
                    if (!target.isFile || target.length() > 16 * 1024 * 1024 || StoragePaths.isLink(target)) false
                    else {
                        JsonFiles.completeObject(target.readBytes())
                    }
                }.getOrDefault(false)
                // Ownership/permission errors leave the recovery copy in place.
                if (valid) temporary.delete()
            }
        }
    }

    fun copy(context: Context, source: File, uri: Uri) = PickedFiles.write(context, source, uri)
}
