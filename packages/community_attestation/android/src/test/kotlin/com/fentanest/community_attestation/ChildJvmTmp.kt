package com.fentanest.community_attestation

import java.io.File
import java.io.IOException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes

/**
 * A child JVM's own java.io.tmpdir, removed by the parent after the child ends.
 *
 * Robolectric (NATIVE SQLite) unpacks its native runtime (about 200 MB, `robolectric-nativeruntime*`) and a few other
 * folders under java.io.tmpdir and removes them only from a JVM shutdown hook (org.robolectric.util.TempDirectory).
 * Runtime.halt and SIGKILL skip shutdown hooks. Each child gets a new folder under the CI job scratch or
 * `<checkout>/.agent-runs/child-jvm-tmp/`. CI can reclaim its job scratch even if the parent itself is killed.
 * The Python twin is test/native/android_campaign_host/child_jvm_tmp.py.
 */
internal object ChildJvmTmp {
    fun owner(checkout:File):File {
        val scratch = System.getenv("SR_CI_SCRATCH")
        return if (scratch.isNullOrEmpty()) File(checkout, ".agent-runs/child-jvm-tmp")
        else File(scratch, "child-jvm-tmp")
    }

    fun javaTmpdirArg(folder:File)="-Djava.io.tmpdir=${folder.path}"

    /** Runs [block] with a new folder under [owner]; removes the folder afterwards, also when [block] fails. */
    fun <T> use(owner:File,block:(File)->T):T {
        Files.createDirectories(owner.toPath())
        val folder=Files.createTempDirectory(owner.toPath(),"jvm-tmp-").toFile()
        val result=try {block(folder)}catch(failure:Throwable) {
            try {removeTree(folder.toPath())}catch(removal:Throwable) {failure.addSuppressed(removal)}
            throw failure
        }
        removeTree(folder.toPath())
        return result
    }

    /** Removes [folder] and what is in it without following symbolic links: a link is removed as a link, so nothing
     *  outside the folder is touched (File.deleteRecursively follows links into other folders). */
    fun removeTree(folder:Path) {
        Files.walkFileTree(folder,object:SimpleFileVisitor<Path>() {
            override fun visitFile(file:Path,attrs:BasicFileAttributes):FileVisitResult {Files.delete(file);return FileVisitResult.CONTINUE}
            override fun postVisitDirectory(dir:Path,exc:IOException?):FileVisitResult {
                if(exc!=null)throw exc
                Files.delete(dir);return FileVisitResult.CONTINUE
            }
        })
    }
}
