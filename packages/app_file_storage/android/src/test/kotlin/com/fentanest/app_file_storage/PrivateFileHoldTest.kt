package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/** OWNER creation guard's exclusive lock through the boundary module (file-write boundary, review condition 4):
 * one holder per path in the whole process (POSIX locks alone let a second same-process acquire succeed), the
 * held file's dev/ino is compared at every transition (a re-created file with a restored mtime is detected), and
 * another process's non-blocking attempt is BLOCKED while held. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[28,33,35])
class PrivateFileHoldTest {
    @org.junit.Before fun realPathIdentity() {
        // Robolectric's Os.stat is a stub returning 0:0 (Os.fstat is real); read the same dev/ino from the host file system.
        PrivateFiles.pathIdentityForTest = { f -> java.nio.file.Files.readAttributes(f.toPath(),"unix:dev,ino").let { longArrayOf((it["dev"] as Number).toLong(),(it["ino"] as Number).toLong()) } }
    }
    @org.junit.After fun clear() { PrivateFiles.pathIdentityForTest = null }
    private fun lockFile(app:Application)=File(app.noBackupFilesDir,"creation-scope/x.creation-record.json.lock").apply { parentFile!!.mkdirs() }

    @Test fun secondAcquireInTheSameProcessIsRefusedUntilRelease() {
        val app=RuntimeEnvironment.getApplication();val file=lockFile(app)
        val first=PrivateFiles.holdExclusive(app,file.path)
        try { PrivateFiles.holdExclusive(app,file.path);fail("same-process second acquire") } catch (_: PrivateFiles.HoldBusy) {}
        PrivateFiles.releaseHold(first)
        val again=PrivateFiles.holdExclusive(app,file.path)
        PrivateFiles.releaseHold(again)
    }

    @Test fun verifyDetectsARecreatedFileEvenWithTheSameModifiedTime() {
        val app=RuntimeEnvironment.getApplication();val file=lockFile(app)
        val hold=PrivateFiles.holdExclusive(app,file.path)
        try {
            PrivateFiles.verifyHold(hold)
            val mtime=file.lastModified()
            assertTrue(file.delete());file.writeText("");file.setLastModified(mtime)
            try { PrivateFiles.verifyHold(hold);fail("re-created lock file") } catch (_: PrivateFiles.HoldChanged) {}
        } finally { PrivateFiles.releaseHold(hold) }
    }

    @Test fun anotherProcessNonBlockingAttemptIsBlockedWhileHeld() {
        val app=RuntimeEnvironment.getApplication();val file=lockFile(app)
        fun other():String {
            val script="import fcntl,sys\nf=open(sys.argv[1],'a')\ntry:\n fcntl.lockf(f,fcntl.LOCK_EX|fcntl.LOCK_NB);print('ACQUIRED')\nexcept OSError:\n print('BLOCKED')\n"
            val p=ProcessBuilder("python3","-c",script,file.path).redirectErrorStream(true).start()
            return p.inputStream.bufferedReader().readText().trim().also { p.waitFor() }
        }
        val hold=PrivateFiles.holdExclusive(app,file.path)
        try { assertEquals("BLOCKED",other()) } finally { PrivateFiles.releaseHold(hold) }
        assertEquals("ACQUIRED",other())
    }

    @Test fun pathsOutsidePrivateRootsAreRefused() {
        val app=RuntimeEnvironment.getApplication()
        val outside=File(app.getDatabasePath("community.db").parentFile!!,"x.lock")
        try { PrivateFiles.holdExclusive(app,outside.path);fail("outside private roots") } catch (_: IllegalArgumentException) {}
    }
}
