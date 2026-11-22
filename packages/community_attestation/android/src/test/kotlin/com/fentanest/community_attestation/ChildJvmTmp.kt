package com.fentanest.community_attestation

import java.io.File
import java.nio.file.Files

/**
 * A child JVM's own java.io.tmpdir, inside a folder of this checkout, removed by the parent after the child ends.
 *
 * Robolectric (NATIVE SQLite) unpacks its native runtime (about 200 MB, `robolectric-nativeruntime*`) and a few other
 * folders under java.io.tmpdir and removes them only from a JVM shutdown hook (org.robolectric.util.TempDirectory).
 * Runtime.halt and SIGKILL skip shutdown hooks, so every child the tests halt or kill used to leave them in the
 * system temp folder for good. Each child gets a new folder under `<checkout>/.agent-runs/child-jvm-tmp/`; the parent
 * removes it when the child has ended. Nothing here looks at or removes anything else. If the parent itself is killed,
 * its folder stays inside the checkout (`.agent-runs/` is git-ignored; the CI checkout runs `git clean -ffdx`).
 * The Python twin is test/native/android_campaign_host/child_jvm_tmp.py.
 */
internal object ChildJvmTmp {
    fun owner(checkout:File)=File(checkout,".agent-runs/child-jvm-tmp")

    fun javaTmpdirArg(folder:File)="-Djava.io.tmpdir=${folder.path}"

    /** Runs [block] with a new folder under [owner]; removes the folder afterwards, also when [block] fails. */
    fun <T> use(owner:File,block:(File)->T):T {
        Files.createDirectories(owner.toPath())
        val folder=Files.createTempDirectory(owner.toPath(),"jvm-tmp-").toFile()
        val result=try {block(folder)}catch(failure:Throwable) {
            if(!folder.deleteRecursively())failure.addSuppressed(IllegalStateException("could not remove child java.io.tmpdir $folder"))
            throw failure
        }
        check(folder.deleteRecursively()) {"could not remove child java.io.tmpdir $folder"}
        return result
    }
}
