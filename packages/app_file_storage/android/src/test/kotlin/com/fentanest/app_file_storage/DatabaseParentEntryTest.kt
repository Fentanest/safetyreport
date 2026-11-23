package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

/** OWNER 12th review P1: on a new install the community open must create the app's databases directory itself.
 * `ensurePrivateDirectory` refuses it (it is not a private root), so the first open failed. The DB-parent entry
 * creates only that one directory; private roots are not widened and any other path is refused. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[24,28,33,35])
class DatabaseParentEntryTest {
    private fun call(app:Application,path:String)=DatabaseBridge.call(app,"dbEnsureDatabaseParent",mapOf("path" to path))

    @Test fun newInstallCreatesTheDatabasesDirectory() {
        val app=RuntimeEnvironment.getApplication()
        val root=app.getDatabasePath("community.db").parentFile!!
        root.deleteRecursively()
        assertFalse(root.exists())
        assertEquals(true,call(app,root.path))
        assertTrue(root.isDirectory)
        // Already present: same answer, nothing else created.
        assertEquals(true,call(app,root.path))
    }

    @Test fun privateDirectoryEntryStillRefusesTheDatabasesDirectory() {
        // The original refusal stays: this entry is a separate, DB-only door, not a private-root widening.
        val app=RuntimeEnvironment.getApplication()
        val root=app.getDatabasePath("community.db").parentFile!!
        try { PrivateFiles.ensureDirectory(app,root.path);fail("databases dir is not a private root") } catch (_: Exception) {}
    }

    @Test fun anyOtherPathIsRefusedAndNothingIsCreated() {
        val app=RuntimeEnvironment.getApplication()
        val root=app.getDatabasePath("community.db").parentFile!!
        val others=listOf(File(root,"sub"),File(app.filesDir,"databases"),File(root,"../escape"),File(app.cacheDir,"x"))
        for(other in others) {
            other.deleteRecursively()
            try { call(app,other.path);fail("refused: $other") } catch (_: SecurityException) {}
            assertFalse("not created: $other",other.exists())
        }
        // The app data directory itself (the databases dir's parent) is not the databases dir either.
        try { call(app,root.parentFile!!.path);fail("refused: data dir") } catch (_: SecurityException) {}
    }
}
