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
import java.nio.file.Files

/** RecoveryFileIo root pinning on real StoragePaths checks (Robolectric). */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class RecoveryFileIoTest {
    private lateinit var app: Application
    private lateinit var root: File
    private lateinit var io: RecoveryFileIo
    private val points = SplitSyncPoints("half", "beforeSync", "afterSync", "afterClose")
    private val seen = mutableListOf<String>()
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        root = File(app.noBackupFilesDir, "recovery-io-${java.util.UUID.randomUUID()}").also { it.mkdirs() }
        io = RecoveryFileIo.open(app, root)
    }
    @Test fun splitWriteRoundTripsAndStepsInOrder() {
        val file = File(root, "journal.json")
        io.writeSplitSynced(file, "0123456789".toByteArray(), 5, seen::add, points)
        assertEquals(listOf("half", "beforeSync", "afterSync", "afterClose"), seen)
        assertEquals("0123456789", file.readText())
    }
    @Test fun splitAtZeroWritesWholeContent() {
        val file = File(root, "one.bin")
        io.writeSplitSynced(file, byteArrayOf(0x41), 0, seen::add, points)
        assertArrayEquals(byteArrayOf(0x41), file.readBytes())
    }
    @Test fun copyStreamsBytesAndReportsDigest() {
        val source = File(root, "control.db").also { it.writeBytes(ByteArray(70000) { (it % 251).toByte() }) }
        val target = File(root, "control-copy.db")
        val expected = java.security.MessageDigest.getInstance("SHA-256").digest(source.readBytes()).joinToString("") { "%02x".format(it) }
        assertEquals(expected, io.copyStreamedSha256(source, target))
        assertArrayEquals(source.readBytes(), target.readBytes())
    }
    @Test fun removeDeletesOwnedFileAndIgnoresMissing() {
        val file = File(root, "scratch.db").also { it.writeText("x") }
        io.removeOwned(file)
        assertFalse(file.exists())
        io.removeOwned(file)
    }
    @Test fun rootOutsidePrivateRootsIsRefused() {
        val outside = Files.createTempDirectory("recovery-outside-").toFile()
        try {
            assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, outside) }
        } finally {
            outside.deleteRecursively()
        }
    }
    @Test fun escapingOrNestedFilesAreRefused() {
        assertThrows(IllegalArgumentException::class.java) {
            io.writeSplitSynced(File(root, "../escape.json"), "x".toByteArray(), 0, seen::add, points)
        }
        assertThrows(IllegalArgumentException::class.java) {
            io.copyStreamedSha256(File(root, "a.db"), File(File(root, "sub"), "b.db"))
        }
        assertThrows(IllegalArgumentException::class.java) { io.removeOwned(File(root, "sub").also { it.mkdirs() }) }
        assertThrows(IllegalArgumentException::class.java) { io.syncFd(File(root, "missing.db")) }
        assertTrue(seen.isEmpty())
        assertFalse(File(root.parentFile, "escape.json").exists())
    }
    @Test fun nonDirectoryRootIsRefused() {
        val plain = File(root, "plain").also { it.writeText("x") }
        assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, plain) }
    }
}
