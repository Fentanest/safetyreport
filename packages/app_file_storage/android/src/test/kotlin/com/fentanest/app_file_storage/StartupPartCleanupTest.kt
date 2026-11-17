package com.fentanest.app_file_storage

import android.app.Application
import android.content.ContextWrapper
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 29, 33], shadows = [RealLstatShadow::class])
class StartupPartCleanupTest {
    @Before fun freshProcessStartup() {
        // Robolectric reuses the sandbox's Kotlin object across methods. Reset
        // only its admission flag to model a fresh OS process for each test.
        StartupPartCleanup::class.java.getDeclaredField("completed").apply {
            isAccessible = true
            setBoolean(StartupPartCleanup.process, false)
        }
    }

    private val app get() = RuntimeEnvironment.getApplication()
    private fun file(path: String, text: String = "partial") = File(path).apply { parentFile!!.mkdirs(); writeText(text) }

    @Test fun restartRemovesOnlyIncompleteOwnedCopiesAndPreservesEvidence() {
        val prepared = File(app.filesDir, "prepared-imports")
        val final = file("$prepared/picked_db_123.db", "complete")
        val marker = file("${final.path}.completed.json", "evidence")
        val part = file("${final.path}.file-storage-part")
        val staged = file("${app.cacheDir}/mysafetyreport_restore_staged_123/ready.db.file-storage-part")
        val db = app.getDatabasePath("standalone_reports.db")
        val good = file("${db.path}.exchange-good-123-ab.db.file-storage-part")
        val undo = file("${db.path}.import-undo-pending-123.db", "undo")
        val journal = file("${db.path}.exchange.json", "journal")
        val untouched = file("${app.cacheDir}/attachments/video.db.file-storage-part")
        val nested = file("$prepared/nested/untouched.file-storage-part")
        val unknown = file("${db.parent}/unknown.db.file-storage-part")
        val link = File("$prepared/link.db.file-storage-part")
        Files.createSymbolicLink(link.toPath(), final.toPath())
        val cleanup = StartupPartCleanup()
        cleanup.ensure(app)
        for (deleted in listOf(part, staged, good)) assertFalse(deleted.path, deleted.exists())
        assertEquals("complete", final.readText())
        assertEquals("evidence", marker.readText())
        assertEquals("journal", journal.readText())
        assertEquals("undo", undo.readText())
        for (kept in listOf(untouched, nested, unknown, link)) assertTrue(kept.path, kept.exists())
        // The second engine's attach uses the SAME process initializer. No age
        // heuristic may delete the live copy admitted after the first sweep.
        part.writeText("live copy")
        part.setLastModified(0)
        cleanup.ensure(app)
        assertEquals("live copy", part.readText())
    }

    @Test fun nativeAtomicInitializesBeforeCreatingPartAndLaterAttachCannotSweepIt() {
        val old = file("${app.filesDir}/prepared-imports/picked_db_456.db.file-storage-part")
        val target = File(app.cacheDir, "open_active.db")
        val copying = CountDownLatch(1)
        val finish = CountDownLatch(1)
        val worker = Executors.newSingleThreadExecutor()
        try {
            val result = worker.submit {
                PrivateFiles.writeGenerated(app, target.path) { output ->
                    assertFalse(old.exists())
                    output.write(7)
                    copying.countDown()
                    check(finish.await(10, TimeUnit.SECONDS))
                }
            }
            assertTrue(copying.await(10, TimeUnit.SECONDS))
            val part = File("${target.path}.file-storage-part")
            assertTrue(part.exists())
            StartupPartCleanup.process.ensure(app) // next engine attach
            assertTrue(part.exists())
            finish.countDown()
            result.get(10, TimeUnit.SECONDS)
            assertArrayEquals(byteArrayOf(7), target.readBytes())
            assertFalse(part.exists())
        } finally { finish.countDown(); worker.shutdownNow() }
    }

    @Test fun databasePathReplyFollowsCompletedCleanupAndDoesNotResweepLiveDartPart() {
        val part = file("${app.filesDir}/prepared-imports/picked_db_555.db.file-storage-part")
        val target = File(app.filesDir, "prepared-imports/picked_db_555.db")
        val args = mapOf("path" to target.path, "read" to false)
        val reply = DatabaseBridge.call(app, "dbValidateFile", args)
        assertEquals(target.canonicalPath, reply)
        assertFalse(part.exists()) // no reply may admit Dart IO before cleanup
        part.writeText("live Dart copy")
        StartupPartCleanup.process.ensure(app) // another plugin attaches
        DatabaseBridge.call(app, "dbValidateFile", args)
        assertEquals("live Dart copy", part.readText())
    }

    @Test fun concurrentFirstAdmissionsWaitUntilSweepCompletes() {
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val calls = java.util.concurrent.atomic.AtomicInteger()
        val context = object : ContextWrapper(app) {
            override fun getFilesDir(): File {
                calls.incrementAndGet()
                entered.countDown()
                check(release.await(10, TimeUnit.SECONDS))
                return app.filesDir
            }
        }
        val cleanup = StartupPartCleanup()
        val pool = Executors.newFixedThreadPool(2)
        try {
            val first = pool.submit { cleanup.ensure(context) }
            assertTrue(entered.await(10, TimeUnit.SECONDS))
            val second = pool.submit { cleanup.ensure(context) }
            assertFalse(first.isDone)
            assertFalse(second.isDone)
            release.countDown()
            first.get(10, TimeUnit.SECONDS)
            second.get(10, TimeUnit.SECONDS)
            assertEquals(1, calls.get())
        } finally { release.countDown(); pool.shutdownNow() }
    }

    @Test fun scanAndDeleteFailuresAreDistinctAndDoNotBlockAdmissionOrRetryInProcess() {
        val messages = mutableListOf<String>()
        val cannotDelete = object : File(app.cacheDir, "delete_failure.db.file-storage-part") {
            override fun delete(): Boolean = false
        }.apply { parentFile!!.mkdirs(); writeText("partial") }
        val badCache = object : File(app.cacheDir.path) { override fun listFiles(): Array<File>? = null }
        val context = object : ContextWrapper(app) { override fun getCacheDir(): File = badCache }
        val cleanup = StartupPartCleanup(messages::add)
        cleanup.ensure(context)
        assertTrue(messages.contains("part_cleanup_scan_failed"))
        val count = messages.size
        cleanup.ensure(context)
        assertEquals(count, messages.size)
        // Exercise a failed delete through an actual regular-file candidate.
        val deleteMessages = mutableListOf<String>()
        val raceContext = object : ContextWrapper(app) {
            override fun getCacheDir(): File = object : File(app.cacheDir.path) {
                override fun listFiles(): Array<File> = arrayOf(cannotDelete)
            }
        }
        StartupPartCleanup(deleteMessages::add).ensure(raceContext)
        assertTrue(deleteMessages.contains("part_cleanup_delete_failed"))
        assertTrue(cannotDelete.exists())
    }

    @Test fun boundedScanDoesNotTraverseLargeAttachmentTrees() {
        val prepared = File(app.filesDir, "prepared-imports").apply { mkdirs() }
        repeat(10000) { file("$prepared/picked_db_$it.db", "complete") }
        val orphan = file("$prepared/picked_db_10001.db.file-storage-part")
        val start = System.nanoTime()
        StartupPartCleanup().ensure(app)
        val millis = (System.nanoTime() - start) / 1000000
        println("PART_CLEANUP_BENCH sdk=${android.os.Build.VERSION.SDK_INT} completed_files=10000 ms=$millis")
        assertFalse(orphan.exists())
        assertEquals(10000, prepared.listFiles()!!.size)
    }
}
