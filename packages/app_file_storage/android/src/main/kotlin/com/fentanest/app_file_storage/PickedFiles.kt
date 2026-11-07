package com.fentanest.app_file_storage

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import java.io.File
import java.io.InterruptedIOException

object PickedFiles {
    fun remove(context: Context, uri: Uri) {
        check(DocumentsContract.deleteDocument(context.contentResolver, uri)) { "미완료 파일을 지우지 못했어요." }
    }

    class CleanupRequired(cause: Exception): java.io.IOException("미완료 파일을 지우지 못했어요.", cause)

    fun publish(context: Context, source: File, uri: Uri, createdByUs: Boolean = false, cancelled: () -> Boolean = { false }) {
        try { write(context, source, uri, cancelled) }
        catch (error: Exception) {
            if (createdByUs) {
                try { remove(context, uri) }
                catch (_: Exception) { throw CleanupRequired(error) }
            }
            throw error
        }
    }

    fun write(context: Context, source: File, uri: Uri, cancelled: () -> Boolean = { false }) {
        val inputFile = StoragePaths.source(context, source)
        val size = inputFile.length()
        val output = context.contentResolver.openOutputStream(uri, "w") ?: error("저장 위치를 열지 못했어요.")
        output.use { out -> inputFile.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            var written = 0L
            while (true) {
                if (cancelled()) throw InterruptedIOException()
                val count = input.read(buffer)
                if (count < 0) break
                out.write(buffer, 0, count)
                written += count
            }
            out.flush()
            check(written == size && inputFile.length() == size) { "파일 저장이 중간에 끊겼어요." }
            if (cancelled()) throw InterruptedIOException()
        } }
        val actual = context.contentResolver.openFileDescriptor(uri, "r")?.use { it.statSize }
        check(actual == null || actual < 0 || actual == size) { "파일 저장이 중간에 끊겼어요." }
    }
}
