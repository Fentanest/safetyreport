package com.fentanest.app_file_storage

import android.system.ErrnoException
import android.system.OsConstants
import android.system.StructStat
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowLinux
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Paths
import java.nio.file.attribute.BasicFileAttributes

/** Robolectric 4.16's lstat delegates to stat and follows links. Use real JVM
 * NOFOLLOW_LINKS attributes for these filesystem regression tests instead. */
@Implements(className = "libcore.io.Linux", isInAndroidSdk = false)
class RealLstatShadow: ShadowLinux() {
    @Implementation
    override fun fstat(fd: java.io.FileDescriptor): StructStat = realFstat(fd)

    @Implementation
    override fun lstat(path: String): StructStat {
        return realLstat(path)
    }
}


fun realLstat(path: String): StructStat {
        val attributes = try { Files.readAttributes(Paths.get(path), BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS) }
        catch (_: NoSuchFileException) { throw ErrnoException("lstat", OsConstants.ENOENT) }
        val mode = when {
            attributes.isSymbolicLink -> OsConstants.S_IFLNK
            attributes.isDirectory -> OsConstants.S_IFDIR
            else -> OsConstants.S_IFREG
        }
        val identity = Files.readAttributes(Paths.get(path), "unix:dev,ino", LinkOption.NOFOLLOW_LINKS)
        return StructStat((identity["dev"] as Number).toLong(), (identity["ino"] as Number).toLong(), mode, 1, 0, 0, 0, attributes.size(), 0, 0, 0, 0, 0)
}

fun realFstat(fd: java.io.FileDescriptor): StructStat {
    val field = java.io.FileDescriptor::class.java.getDeclaredField("fd").apply { isAccessible = true }
    val path = Paths.get("/proc/self/fd/${field.getInt(fd)}").toRealPath()
    return realLstat(path.toString())
}
