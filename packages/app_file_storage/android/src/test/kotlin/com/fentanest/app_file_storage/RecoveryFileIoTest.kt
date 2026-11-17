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
    /** Kotlin file-boundary review P3: a name inside the pinned root that is a symbolic link out of it is refused
     * for every operation (canonical containment, not the spelling), and the outside file is never touched. */
    @Test fun symbolicLinkEscapeInsideTheRootIsRefused() {
        val outside = Files.createTempDirectory("recovery-link-target-").toFile()
        try {
            val victim = File(outside, "victim.json").also { it.writeText("keep") }
            val link = File(root, "journal.json")
            Files.createSymbolicLink(link.toPath(), victim.toPath())
            assertThrows(IllegalArgumentException::class.java) {
                io.writeSplitSynced(link, "x".toByteArray(), 0, seen::add, points)
            }
            assertThrows(IllegalArgumentException::class.java) { io.removeOwned(link) }
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256(link, File(root, "copy.db")) }
            val source = File(root, "control.db").also { it.writeBytes(byteArrayOf(1, 2, 3)) }
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256(source, link) }
            assertTrue(seen.isEmpty())
            assertEquals("keep", victim.readText())
            assertFalse(File(root, "copy.db").exists())
        } finally {
            outside.deleteRecursively()
        }
    }
    @Test fun rootThatIsASymbolicLinkOutOfThePrivateRootsIsRefused() {
        val outside = Files.createTempDirectory("recovery-root-target-").toFile()
        try {
            val linkRoot = File(app.noBackupFilesDir, "recovery-link-${java.util.UUID.randomUUID()}")
            Files.createSymbolicLink(linkRoot.toPath(), outside.toPath())
            assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, linkRoot) }
        } finally {
            outside.deleteRecursively()
        }
    }
    /** D274 §1.2.2: the restart port's copy goes into ANOTHER pinned root (cacheDir/restart-probe/). */
    @Test fun copyIntoAnotherPinnedRootKeepsBytesAndRefusesEscapesAndLinks() {
        val cacheRoot = File(app.cacheDir, "restart-probe-${java.util.UUID.randomUUID()}").also { it.mkdirs() }
        val other = RecoveryFileIo.open(app, cacheRoot)
        try {
            val source = File(root, "campaign_control_v1.db").also { it.writeBytes(ByteArray(70001) { (it % 249).toByte() }) }
            val target = File(cacheRoot, "campaign_control_probe-x.db")
            val expected = java.security.MessageDigest.getInstance("SHA-256").digest(source.readBytes()).joinToString("") { "%02x".format(it) }
            assertEquals(expected, io.copyStreamedSha256To(source, other, target))
            assertEquals(source.length(), target.length())
            assertArrayEquals(source.readBytes(), target.readBytes())
            // An existing target is never overwritten.
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(source, other, target) }
            // Target not directly under the target root (nested, or in the source root), source outside this root.
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(source, other, File(File(cacheRoot, "sub").also { it.mkdirs() }, "x.db")) }
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(source, other, File(root, "x.db")) }
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(File(cacheRoot, "campaign_control_probe-x.db"), other, File(cacheRoot, "y.db")) }
            assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(source, other, File(cacheRoot, "../escape.db")) }
            assertFalse(File(root, "x.db").exists() || File(cacheRoot.parentFile, "escape.db").exists())
            val outside = Files.createTempDirectory("recovery-copy-link-").toFile()
            try {
                val victim = File(outside, "victim.db").also { it.writeText("keep") }
                val sourceLink = File(root, "linked.db")
                Files.createSymbolicLink(sourceLink.toPath(), victim.toPath())
                assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(sourceLink, other, File(cacheRoot, "z.db")) }
                val targetLink = File(cacheRoot, "target-link.db")
                Files.createSymbolicLink(targetLink.toPath(), victim.toPath())
                assertThrows(IllegalArgumentException::class.java) { io.copyStreamedSha256To(source, other, targetLink) }
                assertEquals("keep", victim.readText())
                assertFalse(File(cacheRoot, "z.db").exists())
            } finally { outside.deleteRecursively() }
        } finally { cacheRoot.deleteRecursively() }
    }
    @Test fun nonDirectoryRootIsRefused() {
        val plain = File(root, "plain").also { it.writeText("x") }
        assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, plain) }
    }
}
