package com.fentanest.mysafetyreport

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InterruptedIOException
import java.util.concurrent.atomic.AtomicBoolean

/** Activity picker only; streams run on a worker. No public filesystem destination writes. */
class FileExportChannel(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "com.fentanest.mysafetyreport/file_export")
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null
    private var sources = emptyList<File>()
    private val cancelled = AtomicBoolean(false)
    private var closed = false
    companion object { const val REQUEST = 9147 }

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "cancel" -> { cancelled.set(true); result.success(null) }
                "export" -> {
                    if (pending != null) { result.error("BUSY", "다른 내보내기가 진행 중입니다", null) }
                    else {
                        val paths = call.argument<List<String>>("paths")
                        if (paths.isNullOrEmpty()) { result.error("EMPTY", "파일을 선택하세요", null) }
                        else {
                            sources = paths.map { File(it) }
                            cancelled.set(false)
                            pending = result
                            val intent = if (sources.size == 1) Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = mime(sources.first())
                                putExtra(Intent.EXTRA_TITLE, sources.first().name)
                            } else Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                            try { activity.startActivityForResult(intent, REQUEST) }
                            catch (_: Exception) {
                                pending = null; sources = emptyList()
                                result.error("PICKER", "저장 위치를 열지 못했습니다", null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun mime(file: File) = MimeTypeMap.getSingleton()
        .getMimeTypeFromExtension(file.extension.lowercase()) ?: "application/octet-stream"

    fun onActivityResult(request: Int, resultCode: Int, data: Intent?): Boolean {
        if (request != REQUEST) return false
        val result = pending ?: return true
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending = null; sources = emptyList(); result.success(null); return true
        }
        val files = sources.toList()
        Thread({
            var done = 0
            var exported = 0
            var failed = 0
            var lastProgressAt = 0L
            val errors = mutableListOf<String>()
            val resolver = activity.contentResolver
            try {
                val parent = if (files.size > 1) DocumentsContract.buildDocumentUriUsingTree(
                    uri, DocumentsContract.getTreeDocumentId(uri)) else null
                // Query names once. Reserve each new name too; never request an existing name.
                val names = mutableSetOf<String>()
                if (parent != null) {
                    val children = DocumentsContract.buildChildDocumentsUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
                    resolver.query(children, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { cursor ->
                        while (cursor.moveToNext()) names.add(cursor.getString(0))
                    } ?: throw java.io.IOException("폴더의 파일 이름을 읽지 못했습니다")
                }
                val outputNames = planFileExportNames(files, names)
                for (source in files) {
                    if (cancelled.get()) {
                        if (parent == null) try { DocumentsContract.deleteDocument(resolver, uri) } catch (_: Exception) { }
                        break
                    }
                    var destination: Uri? = null
                    try {
                        // Do not follow symbolic links to arbitrary application/private files.
                        val parentDirectory = source.absoluteFile.parentFile
                            ?: throw java.io.IOException("파일 경로를 읽을 수 없습니다")
                        if (!source.isFile || source.canonicalFile != File(parentDirectory.canonicalFile, source.name)) {
                            throw java.io.IOException("파일을 읽을 수 없습니다")
                        }
                        destination = if (parent == null) uri else {
                            val name = outputNames.getValue(source)
                            DocumentsContract.createDocument(resolver, parent, mime(source), name)
                                ?: throw java.io.IOException("파일을 만들지 못했습니다")
                        }
                        source.inputStream().use { input ->
                            (resolver.openOutputStream(destination, "w") ?: throw java.io.IOException("저장 위치를 열지 못했습니다")).use { output ->
                                val buffer = ByteArray(64 * 1024)
                                while (true) {
                                    if (cancelled.get()) throw InterruptedIOException()
                                    val count = input.read(buffer)
                                    if (count < 0) break
                                    output.write(buffer, 0, count)
                                }
                                output.flush()
                            }
                        }
                        exported++
                    } catch (e: Exception) {
                        destination?.let { try { DocumentsContract.deleteDocument(resolver, it) } catch (_: Exception) { } }
                        if (!cancelled.get()) {
                            failed++
                            errors.add(when (e) {
                            is SecurityException -> "파일 읽기 또는 저장 권한이 없습니다"
                            else -> "파일을 읽거나 저장하지 못했습니다"
                            })
                        }
                    }
                    done++
                    val now = android.os.SystemClock.elapsedRealtime()
                    if (now - lastProgressAt >= 100 || done == files.size || cancelled.get()) {
                        lastProgressAt = now
                        val progress = done
                        main.post { if (!closed) channel.invokeMethod("progress", mapOf("done" to progress, "total" to files.size)) }
                    }
                }
            } catch (_: Exception) { failed += files.size - done; errors.add("선택한 폴더를 읽지 못했습니다") }
            val response = mapOf("exported" to exported, "failed" to failed,
                "cancelled" to cancelled.get(), "errors" to errors.distinct())
            main.post {
                pending = null; sources = emptyList()
                if (!closed) result.success(response)
            }
        }, "file-export").start()
        return true
    }

    fun dispose() {
        closed = true
        cancelled.set(true)
        pending?.success(mapOf("exported" to 0, "failed" to 0, "cancelled" to true, "errors" to emptyList<String>()))
        pending = null
        channel.setMethodCallHandler(null)
    }
}

/** Keep a backup and its sidecar suffixes paired after collision renaming. */
internal fun planFileExportNames(files: List<File>, existing: Set<String>): Map<File, String> {
    val names = existing.toMutableSet()
    val outputNames = mutableMapOf<File, String>()
    val sourcePaths = files.map { it.path }.toSet()
    for (source in files) {
        if (outputNames.containsKey(source)) continue
        val suffixes = if (source.extension == "db") listOf("-wal", "-shm", "-journal")
            .filter { sourcePaths.contains(source.path + it) } else emptyList()
        var name = source.name
        var index = 1
        while (names.contains(name) || suffixes.any { names.contains(name + it) }) {
            val extension = source.extension.let { if (it.isEmpty()) "" else ".$it" }
            name = "${source.nameWithoutExtension} (${index++})$extension"
        }
        outputNames[source] = name
        names.add(name)
        for (suffix in suffixes) {
            outputNames[File(source.path + suffix)] = name + suffix
            names.add(name + suffix)
        }
    }
    return outputNames
}
