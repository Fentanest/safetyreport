package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 29, 33])
class PrivateFilesTest {
    private lateinit var app: Application
    private lateinit var target: File
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        target = File(app.filesDir, "raw_details/report.json")
        target.parentFile!!.mkdirs()
    }

    @Test fun atomicWriteRecoversInterruptedNewFileAndKeepsOnlyValidFinalBytes() {
        target.writeText("{\"old\":true}")
        File(target.path + ".file-storage-part").writeText("{partial")
        PrivateFiles.write(app, target.path, "{\"new\":true}".toByteArray(), true)
        assertEquals("{\"new\":true}", target.readText())
        assertFalse(File(target.path + ".file-storage-part").exists())
        assertFalse(File(target.path + ".tmp").exists())
    }

    @Test fun legacyTmpRequiresCompleteFinalObjectBeforeDeletion() {
        for (old in listOf(null, "{broken", "[]", "{unquoted:1}", "{} trailing", "{}")) {
            target.delete()
            if (old != null) target.writeText(old)
            val tmp = File(target.path + ".tmp").apply { writeText("only recovery copy") }
            PrivateFiles.write(app, target.path, "{\"result\":{}}".toByteArray(), true)
            assertEquals(old != "{}", tmp.exists())
            if (old != "{}") assertEquals("only recovery copy", tmp.readText())
        }
    }

    @Test fun failedAtomicCopyRetainsPreviousCompleteFileAndDeletesPartialNew() {
        target.writeText("previous")
        try { PrivateFiles.copy(app, File(app.cacheDir, "absent"), target.path); fail("copy must fail") }
        catch (_: Exception) { }
        assertEquals("previous", target.readText())
        assertFalse(File(target.path + ".file-storage-part").exists())
    }

    @Test fun malformedUtf8PreservesLegacyRecoveryCopy() {
        target.writeBytes(byteArrayOf(123, 34, 120, 34, 58, 34, -1, 34, 125))
        val temporary = File(target.path + ".tmp").apply { writeText("preserve") }
        PrivateFiles.write(app, target.path, "{}".toByteArray(), true)
        assertEquals("preserve", temporary.readText())
    }

    @Test fun concurrentEnginesUseTheSameProcessLockAndPublishCompleteFiles() {
        val executor = Executors.newFixedThreadPool(4)
        val bytes = ("한글".repeat(1000)).toByteArray()
        val futures = (1..20).map { executor.submit { PrivateFiles.write(app, target.path, bytes, false) } }
        futures.forEach { it.get(20, TimeUnit.SECONDS) }
        executor.shutdown()
        assertArrayEquals(bytes, target.readBytes())
        assertFalse(File(target.path + ".file-storage-part").exists())
    }
}
