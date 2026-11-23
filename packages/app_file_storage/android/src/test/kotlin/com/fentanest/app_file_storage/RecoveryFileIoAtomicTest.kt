package com.fentanest.app_file_storage

import android.app.Application
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption

/** TORN-WRITES: the rename-only atomic write and its staging-root rule (decision (가): never the target root, never a
 * root around it, only ONE dedicated real sub-folder directly under it when inside). The JVM's real rename/dir sync
 * stand in for the syscalls Robolectric cannot make. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [28])
class RecoveryFileIoAtomicTest {
    private lateinit var app: Application
    private lateinit var root: File
    private lateinit var io: RecoveryFileIo
    private val seen = mutableListOf<String>()
    private val points = AtomicMovePoints("written", "fileSynced", "moved", "directorySynced")
    private var refuseRename = false
    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        root = File(app.noBackupFilesDir, "atomic-io-${java.util.UUID.randomUUID()}").also { it.mkdirs() }
        io = RecoveryFileIo.open(app, root)
        NativeStorage.systemCallsForTest = object : StorageSystemCalls {
            override fun syncDirectory(directory: File) { FileChannel.open(directory.toPath(), StandardOpenOption.READ).use { it.force(true) } }
            override fun rename(from: File, to: File) {
                if (refuseRename) throw java.io.IOException("EXDEV")
                Files.move(from.toPath(), to.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
            }
            override fun remove(file: File) { Files.delete(file.toPath()) }
        }
    }
    @After fun cleanup() { NativeStorage.systemCallsForTest = null; root.deleteRecursively() }
    private fun staging(name: String = "control-recovery-tmp") = RecoveryFileIo.open(app, File(root, name).also { it.mkdirs() })

    @Test fun aDirectSubFolderStagesAndTheFinalNameHoldsOnlyCompleteBytes() {
        val target = File(root, "native_origin_audit_v1.json")
        io.writeAtomicFrom(staging(), target, "complete".toByteArray(), AtomicPlace.REPLACE, seen::add, points)
        assertEquals("complete", target.readText())
        assertEquals(listOf("written", "fileSynced", "moved", "directorySynced"), seen)
        assertEquals(setOf("native_origin_audit_v1.json", "control-recovery-tmp"), root.list()!!.toSet()) // no new name next to it
        assertEquals(emptyList<String>(), File(root, "control-recovery-tmp").list()!!.toList())
    }
    @Test fun aKillAtEveryStepLeavesNoFileOrTheCompleteFile() {
        for (cut in listOf("written", "fileSynced", "moved", "directorySynced")) {
            val target = File(root, "pin-$cut.json")
            runCatching { io.writeAtomicFrom(staging(), target, "complete-$cut".toByteArray(), AtomicPlace.REPLACE, { if (it == cut) throw IllegalStateException("killed") }, points) }
            assertTrue(cut, !target.exists() || target.readText() == "complete-$cut")
            assertEquals(cut, target.exists(), cut in setOf("moved", "directorySynced"))
        }
    }
    @Test fun aRefusedMoveThrowsLeavesNothingAndNeverWritesInPlace() {
        refuseRename = true
        val target = File(root, "native_origin_audit_v1.json")
        assertThrows(java.io.IOException::class.java) { io.writeAtomicFrom(staging(), target, "x".toByteArray(), AtomicPlace.REPLACE, seen::add, points) }
        assertFalse(target.exists())
        assertEquals(emptyList<String>(), File(root, "control-recovery-tmp").list()!!.toList())
    }
    @Test fun theStagingRootRule() {
        val target = File(root, "t.json")
        fun refused(staging: RecoveryFileIo) = assertThrows(IllegalArgumentException::class.java) { io.writeAtomicFrom(staging, target, "x".toByteArray(), AtomicPlace.REPLACE, seen::add, points) }
        refused(io) // the target root itself
        refused(RecoveryFileIo.open(app, root.parentFile!!)) // a root around the target root
        refused(RecoveryFileIo.open(app, File(root, "a/b").also { it.mkdirs() })) // deeper than one level
        // A linked staging folder never becomes a staging root (open() refuses a link on the way).
        Files.createSymbolicLink(File(root, "linked").toPath(), File(root, "real").also { it.mkdirs() }.toPath())
        assertThrows(IllegalArgumentException::class.java) { RecoveryFileIo.open(app, File(root, "linked")) }
        assertFalse(target.exists())
        io.writeAtomicFrom(staging("real"), target, "ok".toByteArray(), AtomicPlace.REPLACE, seen::add, points) // a direct real sub-folder
        assertEquals("ok", target.readText())
    }
    @Test fun theSweepRemovesOnlyStagedPartsInsideTheStagingFolder() {
        val st = staging()
        val keep = listOf("native_origin_audit_v1.json", "campaign_control_recovery_v1.json", "campaign_control_v1.db", "atomic-root.part")
            .map { File(root, it).also { f -> f.writeText("keep") } }
        File(st.root, "atomic-1.part").writeText("left"); File(st.root, "other.txt").writeText("keep")
        st.sweepAtomicStaging()
        assertTrue(keep.all { it.readText() == "keep" })
        assertEquals(listOf("other.txt"), st.root.list()!!.toList())
    }

    // ---- TORN-WRITES-BOUNDARY: the owner opens the fixed-name staging folder ----

    @Test fun theOwnedSubfolderIsCreatedDirectlyUnderTheRootAndReused() {
        val st = io.ownedSubfolder("control-recovery-tmp")
        assertEquals(File(root, "control-recovery-tmp").canonicalFile, st.root)
        File(st.root, "atomic-left.part").writeText("left")
        val again = io.ownedSubfolder("control-recovery-tmp") // an existing folder is reused as it is
        assertEquals(st.root, again.root)
        assertEquals(listOf("atomic-left.part"), again.root.list()!!.toList())
        io.writeAtomicFrom(again, File(root, "t.json"), "ok".toByteArray(), AtomicPlace.REPLACE, seen::add, points)
        assertEquals("ok", File(root, "t.json").readText())
    }
    @Test fun aNameOutsideTheRootOrNotDirectlyUnderItIsRefused() {
        for (name in listOf("..", ".", "", "a/b", "../escape", "/abs", "a\\b")) {
            assertThrows(name, IllegalArgumentException::class.java) { io.ownedSubfolder(name) }
        }
        assertFalse(File(root.parentFile, "escape").exists())
        assertEquals(emptyList<String>(), root.list()!!.toList()) // nothing was created
    }
    @Test fun aLinkedOrNonDirectoryNameIsRefused() {
        val elsewhere = Files.createTempDirectory("owned-subfolder-elsewhere").toFile()
        try {
            Files.createSymbolicLink(File(root, "linked").toPath(), elsewhere.toPath())
            assertThrows(IllegalArgumentException::class.java) { io.ownedSubfolder("linked") }
            File(root, "plain").writeText("a file, not a folder")
            assertThrows(IllegalArgumentException::class.java) { io.ownedSubfolder("plain") }
            assertEquals("a file, not a folder", File(root, "plain").readText())
            assertEquals(emptyList<String>(), elsewhere.list()!!.toList())
        } finally { elsewhere.deleteRecursively() }
    }
}
