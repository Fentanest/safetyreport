package com.fentanest.community_attestation

import java.io.File
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.StandardOpenOption.CREATE_NEW
import java.nio.file.StandardOpenOption.READ
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.BasicFileAttributes
import java.util.UUID

/**
 * A child JVM's own java.io.tmpdir, removed by the parent after the child ends.
 *
 * Robolectric (NATIVE SQLite) unpacks its native runtime (about 200 MB, `robolectric-nativeruntime*`) and a few other
 * folders under java.io.tmpdir and removes them only from a JVM shutdown hook (org.robolectric.util.TempDirectory).
 * Runtime.halt and SIGKILL skip shutdown hooks, so every child the tests halt or kill used to leave them in the
 * system temp folder for good. Each child gets a folder of its own; the parent removes it when the child has ended.
 *
 * If the parent itself is killed, the next user of this helper (or of test/native/android_campaign_host/child_jvm_tmp.py,
 * same names and lock protocol) removes the folder: `safetyreport-child-jvm-<id>.lock` holds a POSIX record lock for
 * as long as `safetyreport-child-jvm-<id>/` is in use, and a lock anyone can take belongs to an owner that is gone.
 * The owner locks the lock file before it creates the folder; a remover deletes the folder before the lock file.
 */
internal object ChildJvmTmp {
    private const val PREFIX="safetyreport-child-jvm-"
    // Closing any descriptor of a file drops every POSIX lock this process holds on it, so a sweep must never open a
    // lock file of this JVM (P2 runs two children at once). Names are added before the file exists.
    private val held=java.util.concurrent.ConcurrentHashMap.newKeySet<String>()

    fun javaTmpdirArg(folder:File)="-Djava.io.tmpdir=${folder.path}"

    fun <T> use(base:File=File(System.getProperty("java.io.tmpdir")),block:(File)->T):T {
        sweepAbandoned(base)
        val (lockFile,channel)=lockNew(base.toPath())
        val folder=File(base,lockFile.name.removeSuffix(".lock"))
        try {
            check(folder.mkdir()) {"could not create child java.io.tmpdir $folder"}
            return block(folder)
        }finally {
            try {channel.use {remove(lockFile,folder)}}finally {held.remove(lockFile.name)}
        }
    }

    /** Removes folders whose owner died before it could remove them. Returns the removed folder names. */
    fun sweepAbandoned(base:File):List<String> {
        val removed=mutableListOf<String>()
        val locks=base.listFiles {file -> file.name.startsWith(PREFIX) && file.name.endsWith(".lock") && file.name !in held}.orEmpty().sortedBy {it.name}
        for(lockFile in locks) {
            val channel=try {FileChannel.open(lockFile.toPath(),READ,WRITE)}catch(_:NoSuchFileException) {continue}
            channel.use {
                val opened=key(lockFile.toPath()) ?: return@use
                // Null: another live process holds it.
                it.tryLock() ?: return@use
                if(key(lockFile.toPath())==opened) {
                    val folder=File(base,lockFile.name.removeSuffix(".lock"))
                    remove(lockFile,folder);removed.add(folder.name)
                }
            }
        }
        return removed
    }

    private fun lockNew(base:Path):Pair<File,FileChannel> {
        while(true) {
            val path=base.resolve("$PREFIX${UUID.randomUUID()}.lock");held.add(path.fileName.toString())
            val channel=FileChannel.open(path,CREATE_NEW,READ,WRITE)
            val created=key(path)
            channel.lock()
            // Still linked: no other process's sweep took this lock file in the moment before it was locked.
            if(created!=null && key(path)==created)return path.toFile() to channel
            channel.close();held.remove(path.fileName.toString())
        }
    }

    private fun key(path:Path):Any? = try {Files.readAttributes(path,BasicFileAttributes::class.java).fileKey()}catch(_:NoSuchFileException) {null}

    private fun remove(lockFile:File,folder:File) {
        if(folder.exists())check(folder.deleteRecursively()) {"could not remove child java.io.tmpdir $folder"}
        Files.delete(lockFile.toPath())
    }
}
