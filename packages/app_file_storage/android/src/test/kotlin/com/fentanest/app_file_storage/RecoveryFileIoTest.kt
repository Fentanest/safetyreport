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
    // ---- D274-O5 writeAtomicFrom -------------------------------------------------------------------------------
    private val atomicPoints = AtomicMovePoints("atomic_written", "atomic_file_synced", "atomic_moved", "atomic_directory_synced")
    private val synced = mutableListOf<String>()
    /** Host syscalls (Robolectric has no directory fsync): real renames/links of the JVM file system. */
    private fun host(rename: (File, File) -> Unit = { a, b -> Files.move(a.toPath(), b.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE, java.nio.file.StandardCopyOption.REPLACE_EXISTING) }) =
        object : StorageSystemCalls {
            override fun syncDirectory(directory: File) { synced += directory.name }
            override fun rename(from: File, to: File) = rename(from, to)
            override fun remove(file: File) { Files.delete(file.toPath()) }
            override fun link(from: File, to: File) { Files.createLink(to.toPath(), from.toPath()) }
        }
    private fun staging(): Pair<File, RecoveryFileIo> {
        val dir = File(app.cacheDir, "atomic-staging-${java.util.UUID.randomUUID()}").also { it.mkdirs() }
        return dir to RecoveryFileIo.open(app, dir)
    }
    private fun leftovers(dir: File) = dir.list()!!.filter { it.startsWith("atomic-") }

    @Test fun atomicWriteLandsCompleteBytesWithNoNewNameInTheTargetRoot() {
        val (dir, stage) = staging()
        NativeStorage.systemCallsForTest = host()
        try {
            val pin = File(root, "native_origin_audit_v1.json")
            val bytes = ByteArray(5000) { (it % 97).toByte() }
            io.writeAtomicFrom(stage, pin, bytes, AtomicPlace.REFUSE_EXISTING, seen::add, atomicPoints)
            assertArrayEquals(bytes, pin.readBytes())
            assertEquals(listOf("atomic_written", "atomic_file_synced", "atomic_moved", "atomic_directory_synced"), seen)
            assertTrue("the target directory is synced after the move", synced.contains(root.name))
            assertEquals("no other name ever appears in the target root", listOf("native_origin_audit_v1.json"), root.list()!!.toList())
            assertTrue("the staged file is gone", leftovers(dir).isEmpty())
            // REFUSE_EXISTING: first write wins, nothing is replaced.
            assertThrows(IllegalArgumentException::class.java) { io.writeAtomicFrom(stage, pin, byteArrayOf(1), AtomicPlace.REFUSE_EXISTING, {}, atomicPoints) }
            assertArrayEquals(bytes, pin.readBytes())
            // REPLACE: one rename swaps the whole file.
            io.writeAtomicFrom(stage, pin, byteArrayOf(9, 9), AtomicPlace.REPLACE, {}, atomicPoints)
            assertArrayEquals(byteArrayOf(9, 9), pin.readBytes())
            assertTrue(leftovers(dir).isEmpty())
        } finally { NativeStorage.systemCallsForTest = null; dir.deleteRecursively() }
    }

    /** A crash at every step leaves the final name absent (or the old file) or complete — never partial. */
    @Test fun aCutAtEveryStepLeavesTheFinalNameAbsentOrComplete() {
        val bytes = ByteArray(70000) { (it % 251).toByte() }
        val old = byteArrayOf(1, 2, 3)
        for (place in AtomicPlace.values()) for (cut in listOf("atomic_written", "atomic_file_synced", "atomic_moved", "atomic_directory_synced")) {
            val (dir, stage) = staging()
            val target = File(root, "cut-${place}-$cut.json").also { if (place == AtomicPlace.REPLACE) it.writeBytes(old) }
            NativeStorage.systemCallsForTest = host()
            try {
                assertThrows("$place $cut", IllegalStateException::class.java) {
                    io.writeAtomicFrom(stage, target, bytes, place, { if (it == cut) throw IllegalStateException("killed at $it") }, atomicPoints)
                }
                val after = if (target.exists()) target.readBytes() else null
                val moved = cut == "atomic_moved" || cut == "atomic_directory_synced"
                val expected = if (moved) bytes else if (place == AtomicPlace.REPLACE) old else null
                assertTrue("$place $cut: ${after?.size} bytes", if (expected == null) after == null else after != null && after.contentEquals(expected))
                assertEquals("$place $cut: no other name in the target root", emptySet<String>(), root.list()!!.filter { it.startsWith("atomic-") || it.endsWith(".part") }.toSet())
            } finally { NativeStorage.systemCallsForTest = null; dir.deleteRecursively(); target.delete() }
        }
    }

    /** A failed move (EXDEV across file systems) throws; nothing is written in place instead. */
    @Test fun aFailedMoveThrowsAndNeverWritesInPlace() {
        val (dir, stage) = staging()
        val target = File(root, "exdev.json")
        NativeStorage.systemCallsForTest = host(rename = { _, _ -> throw android.system.ErrnoException("rename", android.system.OsConstants.EXDEV) })
        try {
            val e = assertThrows(android.system.ErrnoException::class.java) {
                io.writeAtomicFrom(stage, target, byteArrayOf(1, 2), AtomicPlace.REPLACE, seen::add, atomicPoints)
            }
            assertEquals(android.system.OsConstants.EXDEV, e.errno)
            assertFalse("no in-place write", target.exists())
            assertEquals(listOf("atomic_written", "atomic_file_synced"), seen)
            assertTrue("the staged copy was removed", leftovers(dir).isEmpty())
            // A host without a no-clobber link refuses loudly (no check-then-rename fallback).
            NativeStorage.systemCallsForTest = object : StorageSystemCalls {
                override fun syncDirectory(directory: File) = Unit
                override fun rename(from: File, to: File) = Unit
                override fun remove(file: File) = Unit
            }
            assertThrows(UnsupportedOperationException::class.java) { io.writeAtomicFrom(stage, target, byteArrayOf(1), AtomicPlace.REFUSE_EXISTING, {}, atomicPoints) }
            assertFalse(target.exists())
        } finally { NativeStorage.systemCallsForTest = null; dir.deleteRecursively() }
    }

    @Test fun aStagingRootEqualToInsideOrAroundTheTargetIsRefused() {
        NativeStorage.systemCallsForTest = host()
        val inside = File(root, "staging-inside").also { it.mkdirs() }
        try {
            for ((name, stage) in listOf("same root" to io, "inside the target root" to RecoveryFileIo.open(app, inside))) {
                assertThrows(name, IllegalArgumentException::class.java) { io.writeAtomicFrom(stage, File(root, "x.json"), byteArrayOf(1), AtomicPlace.REPLACE, {}, atomicPoints) }
            }
            val outer = RecoveryFileIo.open(app, app.noBackupFilesDir)
            assertThrows("around the target root", IllegalArgumentException::class.java) {
                outer.writeAtomicFrom(io, File(app.noBackupFilesDir, "x.json"), byteArrayOf(1), AtomicPlace.REPLACE, {}, atomicPoints)
            }
            assertFalse(File(root, "x.json").exists() || File(app.noBackupFilesDir, "x.json").exists())
            assertTrue(inside.list()!!.isEmpty())
        } finally { NativeStorage.systemCallsForTest = null; inside.deleteRecursively() }
    }

    @Test fun theSweepRemovesOnlyStagedLeftovers() {
        val (dir, stage) = staging()
        try {
            val left = File(dir, "atomic-${java.util.UUID.randomUUID()}.part").also { it.writeText("torn") }
            val other = File(dir, "keep.json").also { it.writeText("{}") }
            stage.sweepAtomicStaging()
            assertFalse(left.exists())
            assertEquals("{}", other.readText())
        } finally { dir.deleteRecursively() }
    }

    @Test fun nonDirectoryRootIsRefused() {
        val plain = File(root, "plain").also { it.writeText("x") }
        assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, plain) }
    }
}
