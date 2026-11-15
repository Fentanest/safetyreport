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

    /** The checked rename of the atomic write: when it cannot replace the target the write fails, the target is
     * untouched and the temporary is removed (callers such as the D256 counter rely on this). */
    @Test fun aWriteWhoseRenameFailsIsAnErrorAndLeavesTheTargetAndNoTemporary() {
        target.mkdirs(); File(target, "keep").writeText("keep") // a non-empty directory cannot be replaced by rename
        try { PrivateFiles.write(app, target.path, "{}".toByteArray(), false); fail("write must fail") }
        catch (e: IllegalStateException) { assertEquals("파일 저장을 마치지 못했어요.", e.message) }
        assertEquals("keep", File(target, "keep").readText())
        assertFalse(File(target.path + ".file-storage-part").exists())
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

    @Test fun activeStagingSurvivesGcAndReleasedStagingCanBeCollected() {
        val directory = PrivateFiles.temp(app, app.cacheDir.path, "transfer-")
        val source = File(directory, "content.part").apply { writeBytes(byteArrayOf(1, 2, 3)) }
        assertFalse(PrivateFiles.removeIfInactive(app, directory.path, true))
        val ready = File(app.cacheDir, "ready.bin")
        PrivateFiles.move(app, source, ready.path)
        assertArrayEquals(byteArrayOf(1, 2, 3), ready.readBytes())
        assertFalse(PrivateFiles.removeIfInactive(app, directory.path, true))
        PrivateFiles.releaseStaging(listOf(directory.path))
        assertTrue(PrivateFiles.removeIfInactive(app, directory.path, true))
        assertFalse(directory.exists())
    }

    @Test fun overlappingActivityLeasesProtectUntilTheirLastOwnerFinishes() {
        val file = File(app.cacheDir, "backup_data_old.db").apply { writeText("old valid copy") }
        val first = PrivateFiles.beginActivity(app, file.path)
        val second = PrivateFiles.beginActivity(app, file.path)
        assertFalse(PrivateFiles.removeIfInactive(app, file.path, false))
        PrivateFiles.endActivity(first)
        assertFalse(PrivateFiles.removeIfInactive(app, file.path, false))
        PrivateFiles.endActivity(second)
        assertTrue(PrivateFiles.removeIfInactive(app, file.path, false))
        assertFalse(file.exists())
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

    @Test fun ensureDirectory_rejectsDatabasesDir() {
        // P1 root-cause pin (community_store open parent mkdir): the
        // private-files boundary only allows privateRoots, and the
        // databases dir is outside them — so DB parent creation must go
        // through a DB-side entry, never PrivateFiles. A private root
        // stays allowed (control).
        val dbRoot = app.getDatabasePath("community.db").parentFile!!
        try {
            PrivateFiles.ensureDirectory(app, dbRoot.path)
            fail("databases dir must be refused by the private-files boundary")
        } catch (e: IllegalArgumentException) {
            assertEquals("허용된 저장 위치가 아니에요.", e.message)
        }
        val allowed = File(app.noBackupFilesDir, "creation-scope-probe")
        try {
            PrivateFiles.ensureDirectory(app, allowed.path)
            assertTrue(allowed.isDirectory)
        } finally {
            allowed.deleteRecursively()
        }
    }
}
