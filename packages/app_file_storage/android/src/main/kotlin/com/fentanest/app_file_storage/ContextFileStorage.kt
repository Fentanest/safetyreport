package com.fentanest.app_file_storage

import android.content.Context
import java.io.File
import java.io.FileOutputStream

/** Bootstrap IO for a platform Context adapter, before filesDir is available.
 * Pass the underlying platform context, never the overriding adapter (recursion).
 * openFileOutput must retain Android's stream/append contract for third-party
 * plugins. Application publications must use PrivateFiles/PublicFiles instead.
 */
object ContextFileStorage {
    private fun scoped(base:Context,file:File):File {
        val data=File(base.packageManager.getApplicationInfo(base.packageName,0).dataDir)
        val canonicalData=data.canonicalFile
        val canonicalTarget=file.canonicalFile
        if(canonicalTarget==canonicalData || canonicalTarget.path.startsWith(canonicalData.path+File.separator))
            return StoragePaths.within(data,file)
        val roots=listOf(data)+base.getExternalFilesDirs(null).filterNotNull()+base.externalCacheDirs.filterNotNull()
        return StoragePaths.withinAny(roots,file)
    }
    @JvmStatic fun ensureDirectory(base:Context,directory:File):File {
        val file=scoped(base,directory)
        // Another engine may create it between the two observations.
        check(file.isDirectory || file.mkdirs() || file.isDirectory) {"staging_directory_unavailable"}
        return file
    }
    @JvmStatic fun openPlatformOutput(base:Context,file:File,append:Boolean):FileOutputStream =
        FileOutputStream(scoped(base,file),append)
    @JvmStatic fun deletePlatformFile(base:Context,file:File):Boolean = scoped(base,file).delete()
}
