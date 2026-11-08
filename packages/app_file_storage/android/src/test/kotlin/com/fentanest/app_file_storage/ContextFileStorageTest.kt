package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE, application=Application::class, sdk=[24,28,29,33,35])
class ContextFileStorageTest {
    @Test fun bootstrapRetainsDirectoryRaceAndPlatformStreamAppendContract() {
        val app=RuntimeEnvironment.getApplication()
        val data=File(app.packageManager.getApplicationInfo(app.packageName,0).dataDir)
        val dir=File(data,"app_staging_runtime/context-c5")
        val created=ContextFileStorage.ensureDirectory(app,dir)
        assertEquals(created,ContextFileStorage.ensureDirectory(app,dir))
        val file=File(created,"test")
        ContextFileStorage.openPlatformOutput(app,file,false).use{it.write("one".toByteArray())}
        ContextFileStorage.openPlatformOutput(app,file,true).use{it.write("two".toByteArray())}
        assertEquals("onetwo",file.readText())
        ContextFileStorage.openPlatformOutput(app,file,false).use{it.write("new".toByteArray())}
        assertEquals("new",file.readText())
        assertTrue(ContextFileStorage.deletePlatformFile(app,file));assertFalse(file.exists())
        assertThrows(IllegalArgumentException::class.java) {
            ContextFileStorage.ensureDirectory(app,File(data.parentFile,"outside-c5"))
        }
    }
}
