package com.fentanest.app_file_storage

import android.content.Context
import android.os.Environment
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import java.io.File

/** OS-provided roots may be aliases; only links below those roots are forbidden. */
internal object StoragePaths {
    /**
     * App-private roots. `flutterDocuments` is Flutter's own private folder (`getApplicationDocumentsDirectory()`,
     * `<data>/app_flutter`), where the capture retry records have always lived. Without it every retry-record
     * write was refused from alpha 207 on, and with it every report detail save (fold 2026-11-09).
     */
    fun privateRoots(context: Context) = listOf(context.filesDir, context.cacheDir, context.noBackupFilesDir, flutterDocuments(context))

    fun recoveryRoots(context: Context): Map<RecoveryReadStorage.Root, File> = mapOf(
        RecoveryReadStorage.Root.NO_BACKUP to context.noBackupFilesDir.canonicalFile,
        RecoveryReadStorage.Root.FILES to context.filesDir.canonicalFile,
        RecoveryReadStorage.Root.DATA to File(context.applicationInfo.dataDir).canonicalFile,
    )

    /** The same folder path_provider returns for getApplicationDocumentsDirectory() on Android. */
    fun flutterDocuments(context: Context): File = context.getDir("flutter", Context.MODE_PRIVATE)
    fun publicRoots() = listOf(Environment.DIRECTORY_DOCUMENTS, Environment.DIRECTORY_DOWNLOADS)
        .map { Environment.getExternalStoragePublicDirectory(it) }

    private fun contains(root: File, file: File) = file == root ||
        file.path.startsWith(root.path.trimEnd(File.separatorChar) + File.separator)

    fun isLink(file: File): Boolean = try {
        OsConstants.S_ISLNK(Os.lstat(file.path).st_mode)
    } catch (error: ErrnoException) {
        if (error.errno == OsConstants.ENOENT) false else throw error
    }

    fun within(root: File, target: File): File {
        val requested = target.absoluteFile
        val canonicalRoot = root.canonicalFile
        val canonicalTarget = requested.canonicalFile
        require(contains(canonicalRoot, canonicalTarget)) { "허용된 저장 위치가 아니에요." }
        val spelling = listOf(root.absoluteFile, canonicalRoot).filter { contains(it, requested) }
            .maxByOrNull { it.path.length } ?: run {
                // Accept another spelling of the same trusted root. Choose the
                // outermost root boundary so a descendant link back to the root
                // cannot be mistaken for the root alias itself.
                var cursor: File? = requested
                var boundary: File? = null
                while (cursor != null) {
                    if (cursor.canonicalFile == canonicalRoot) boundary = cursor
                    cursor = cursor.parentFile
                }
                boundary ?: throw IllegalArgumentException("저장 위치를 확인하지 못했어요.")
            }
        val relative = requested.path.removePrefix(spelling.path).trimStart(File.separatorChar)
        var cursor = spelling
        for (name in relative.split(File.separatorChar).filter { it.isNotEmpty() }) {
            require(name != "." && name != "..") { "저장 위치를 확인하지 못했어요." }
            cursor = File(cursor, name)
            require(!isLink(cursor)) { "바로가기 파일에는 저장하지 않아요." }
        }
        return canonicalTarget
    }

    fun withinAny(roots: List<File>, target: File): File {
        val requested = target.absoluteFile
        // Prefer the lexical root to detect a child link into another allowed
        // root; prefer the most specific root when trusted roots are nested.
        val lexical = roots.mapNotNull { root ->
            listOf(root.absoluteFile, root.canonicalFile).filter { contains(it, requested) }
                .maxOfOrNull { it.path.length }?.let { root to it }
        }.maxByOrNull { it.second }?.first
        if (lexical != null) return within(lexical, requested)
        val canonical = requested.canonicalFile
        val root = roots.filter { contains(it.canonicalFile, canonical) }.maxByOrNull { it.canonicalPath.length }
            ?: throw IllegalArgumentException("허용된 저장 위치가 아니에요.")
        return within(root, requested)
    }

    fun source(context: Context, file: File): File = withinAny(privateRoots(context) + publicRoots(), file).also {
        require(it.isFile) { "파일을 읽지 못했어요." }
    }
}
