package com.fentanest.app_file_storage

import android.app.Application
import android.system.OsConstants
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.security.MessageDigest
import java.util.UUID

/**
 * Journaled no-clobber publication (optlink-4.1 Q2, OWNER).
 *
 * Fake syscalls use real files and real hard links; only the inode/link-count
 * view is emulated. Real-device filesystem support stays NOT_RUN.
 */
@RunWith(RobolectricTestRunner::class)
@Config(manifest = Config.NONE, application = Application::class, sdk = [24, 28, 29, 33], shadows = [RealLstatShadow::class])
class PublishNoReplaceTest {
    private lateinit var dir: File
    private lateinit var app: Application
    private val owner = "test-owner-${UUID.randomUUID()}"

    private class CrashSim : RuntimeException("simulated_process_kill")

    private inner class FakeSyscalls(val scope: File) : PublishSyscalls {
        val syncedDirs = mutableListOf<String>()
        var linkError: Int? = null
        var linkHook: ((stage: String, target: String) -> Unit)? = null
        override fun stat(path: String): PublishSyscalls.Identity? {
            val p = File(path).toPath()
            if (!Files.exists(p, LinkOption.NOFOLLOW_LINKS)) return null
            val attrs = Files.readAttributes(p, java.nio.file.attribute.BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            if (attrs.isSymbolicLink || attrs.isDirectory) {
                return PublishSyscalls.Identity(1, -1, 1, false)
            }
            val ino = (Files.getAttribute(p, "unix:ino", LinkOption.NOFOLLOW_LINKS) as Number).toLong()
            var nlink = 0
            scope.walkTopDown().filter { it.isFile }.forEach {
                try {
                    if ((Files.getAttribute(it.toPath(), "unix:ino", LinkOption.NOFOLLOW_LINKS) as Number).toLong() == ino) nlink++
                } catch (_: Exception) { }
            }
            return PublishSyscalls.Identity(1, ino, nlink.toLong(), true)
        }
        override fun link(stage: String, target: String) {
            linkHook?.invoke(stage, target)
            linkError?.let { throw PublishErrno(it) }
            try {
                Files.createLink(File(target).toPath(), File(stage).toPath())
            } catch (e: java.nio.file.FileAlreadyExistsException) {
                throw PublishErrno(OsConstants.EEXIST)
            }
        }
        override fun unlink(path: String) {
            Files.deleteIfExists(File(path).toPath())
        }
        override fun syncDir(dir: String) {
            syncedDirs.add(dir)
        }
        override fun sha256(path: String): String {
            val digest = MessageDigest.getInstance("SHA-256")
            File(path).inputStream().use { input ->
                val buffer = ByteArray(65536)
                while (true) { val n = input.read(buffer); if (n < 0) break; digest.update(buffer, 0, n) }
            }
            return digest.digest().joinToString("") { "%02x".format(it) }
        }
    }

    private lateinit var io: FakeSyscalls

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        dir = Files.createTempDirectory("publish-noreplace").toFile()
        io = FakeSyscalls(dir)
        DatabaseBridge.attach(owner)
    }

    @After fun teardown() {
        DatabaseBridge.detach(owner)
        NativeStorage.publishSyscallsForTest = null
        dir.deleteRecursively()
    }

    /** Runs [body] with the host syscall seam rooted at [scope] (Robolectric
     * cannot open directory FDs; production always uses the null default). */
    private fun <T> withSeam(scope: File, body: () -> T): T {
        val previous = NativeStorage.publishSyscallsForTest
        NativeStorage.publishSyscallsForTest = FakeSyscalls(scope)
        try {
            return body()
        } finally {
            NativeStorage.publishSyscallsForTest = previous
        }
    }

    private fun stageWith(content: String, name: String = "stage.db"): File =
        File(dir, name).apply { writeText(content) }

    private fun entryFor(stage: File, targetName: String = "target.db", op: String = UUID.randomUUID().toString()): PublishEntry =
        PublishEntry(
            op = op, stage = stage.path, target = File(dir, targetName).path,
            expectedHash = io.sha256(stage.path), epoch = 7,
        )

    private fun publish(entry: PublishEntry, writer: PublishPhaseWriter, fault: ((String) -> Unit)? = null, useOwner: String = owner): PublishOutcome =
        publishNoReplaceInternal(entry, writer, useOwner, listOf(dir), io, fault)

    private fun writerFor(target: File): FilePublishPhaseWriter =
        FilePublishPhaseWriter(File(target.path + ".publish-journal"), io)

    @Test fun freshPublishesExactPairThenCollapsesToSingleTarget() {
        val stage = stageWith("hello")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("hello", target.readText())
        assertFalse("stage alias is unlinked", stage.exists())
        assertEquals(1, io.stat(target.path)!!.nlink)
        assertEquals(PublishPhase.PUBLISHED, writer.read()!!.phase)
        assertTrue(io.syncedDirs.contains(dir.path))
    }

    @Test fun crashBetweenPlannedAndLink_retriesLink() {
        val stage = stageWith("retry")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        // A kill after the PLANNED commit, before any link: journal only.
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("retry", target.readText())
        assertFalse(stage.exists())
    }

    @Test fun crashAfterLink_completesPair() {
        val stage = stageWith("pair")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        try {
            publish(entry, writer, fault = { if (it == "link") throw CrashSim() })
            fail("kill after link")
        } catch (_: CrashSim) { }
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("pair", target.readText())
        assertFalse(stage.exists())
        assertEquals(PublishPhase.PUBLISHED, writer.read()!!.phase)
    }

    @Test fun crashAfterTargetDurable_unlinksOnlyStage() {
        val stage = stageWith("durable")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        try {
            publish(entry, writer, fault = { if (it == "commit_target_durable") throw CrashSim() })
            fail("kill after target_durable")
        } catch (_: CrashSim) { }
        // The pair is still in progress; only the stage alias may go.
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("durable", target.readText())
        assertFalse(stage.exists())
    }

    @Test fun crashAfterUnlink_confirmsPublished() {
        val stage = stageWith("gone")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        try {
            publish(entry, writer, fault = { if (it == "unlink") throw CrashSim() })
            fail("kill after unlink")
        } catch (_: CrashSim) { }
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("gone", target.readText())
    }

    @Test fun targetOnlyWithPlanned_refusesConflictAndPreservesTarget() {
        val stage = stageWith("new")
        val target = File(dir, "target.db").apply { writeText("foreign") }
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, 999, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        val outcome = publish(entry, writer)
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), outcome)
        assertEquals("foreign stays", "foreign", target.readText())
        assertEquals("new", stage.readText())
    }

    @Test fun stageOnlyWithTargetDurable_refusesNoRepublish() {
        val stage = stageWith("orphan")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.TARGET_DURABLE),
        )
        // The durable target is lost: no re-publication, stage preserved.
        assertEquals(PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED), publish(entry, writer))
        assertFalse(target.exists())
        assertEquals("orphan", stage.readText())
    }

    @Test fun publishedConfirmsWithoutRehashingOldStage() {
        val stage = stageWith("v1")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        // Ordinary later use changes the target: not rejected by the old hash.
        target.writeText("v2-ordinary-use")
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("v2-ordinary-use", target.readText())
    }

    @Test fun publishedPair_refuses() {
        val stage = stageWith("v1")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        // Both names after published is not an in-progress pair.
        val recreated = stageWith("v1-recreated")
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(entry, writer))
        assertEquals("v1-recreated", recreated.readText())
    }

    @Test fun changedEvidence_refusesAndPreserves() {
        val stage = stageWith("v1")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        val changed = entry.copy(expectedHash = "0".repeat(64))
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(changed, writer))
        assertFalse(target.exists())
        assertEquals("v1", stage.readText())
    }

    @Test fun existingTarget_freshCallRefusesTargetExists() {
        val stage = stageWith("new")
        File(dir, "target.db").apply { writeText("existing") }
        val entry = entryFor(stage)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS),
            publish(entry, writerFor(File(dir, "target.db"))),
        )
        assertEquals("existing", File(dir, "target.db").readText())
    }

    @Test fun linkRaceResolvedToOurPair_continues() {
        // Our own stage was linked to our target by a racing engine run, then
        // EEXIST: the exact same-op proof (same dev/inode + content) continues.
        val stage = stageWith("race")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        Files.createLink(target.toPath(), stage.toPath())
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("race", target.readText())
    }

    @Test fun linkRaceLostToForeign_refusesTargetExists() {
        val stage = stageWith("mine")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        io.linkHook = { _, t ->
            File(t).writeText("foreign-winner")
            throw PublishErrno(OsConstants.EEXIST)
        }
        assertEquals(PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS), publish(entry, writer))
        assertEquals("foreign-winner", target.readText())
        assertEquals("mine", stage.readText())
    }

    @Test fun exdev_refusesUnsupportedWithoutFallback() {
        val stage = stageWith("src")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        io.linkError = OsConstants.EXDEV
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.UNSUPPORTED),
            publish(entry, writerFor(target)),
        )
        assertFalse("no copy fallback", target.exists())
        assertEquals("src", stage.readText())
    }

    @Test fun changedStageAfterPlanned_refuses() {
        val stage = stageWith("v1")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        stage.appendText("tampered")
        assertEquals(PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED), publish(entry, writer))
        assertFalse(target.exists())
    }

    @Test fun prelinkedStage_freshCallRefuses() {
        val stage = stageWith("shared")
        Files.createLink(File(dir, "alias.db").toPath(), stage.toPath())
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
    }

    @Test fun detachedOwner_refuses() {
        val stage = stageWith("x")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED),
            publish(entry, writerFor(target), useOwner = "gone-engine"),
        )
        assertFalse(target.exists())
    }

    @Test fun unknownExchangeToken_refuses() {
        val stage = stageWith("x")
        val target = File(dir, "target.db")
        val entry = entryFor(stage).copy(exchangeToken = "no-such-token")
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
    }

    @Test fun exchangeTokenBoundToLiveExchange_allowsPublish() {
        val db = app.getDatabasePath("standalone_reports.db")
        db.parentFile!!.mkdirs()
        val drain = DatabaseBridge.call(app, "dbDrain", mapOf("path" to db.path), owner) as String
        val exchange = try {
            DatabaseBridge.call(app, "dbExchange", mapOf("token" to drain), owner) as String
        } catch (e: Exception) {
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to drain), owner)
            throw e
        }
        try {
            val stage = stageWith("bound")
            val target = File(dir, "target.db")
            val entry = entryFor(stage).copy(exchangeToken = exchange)
            assertEquals(PublishOutcome.Published, publish(entry, writerFor(target)))
            assertEquals("bound", target.readText())
        } finally {
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to exchange), owner)
            DatabaseBridge.call(app, "dbRelease", mapOf("token" to drain), owner)
        }
    }

    @Test fun exchangeTokenOfOtherOwner_refuses() {
        val other = "other-engine-${UUID.randomUUID()}"
        DatabaseBridge.attach(other)
        try {
            val db = app.getDatabasePath("standalone_reports.db")
            db.parentFile!!.mkdirs()
            val drain = DatabaseBridge.call(app, "dbDrain", mapOf("path" to db.path), other) as String
            val exchange = DatabaseBridge.call(app, "dbExchange", mapOf("token" to drain), other) as String
            try {
                val stage = stageWith("x")
                val target = File(dir, "target.db")
                val entry = entryFor(stage).copy(exchangeToken = exchange)
                assertEquals(
                    PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED),
                    publish(entry, writerFor(target)),
                )
                assertFalse(target.exists())
            } finally {
                DatabaseBridge.call(app, "dbRelease", mapOf("token" to exchange), other)
                DatabaseBridge.call(app, "dbRelease", mapOf("token" to drain), other)
            }
        } finally {
            DatabaseBridge.detach(other)
        }
    }

    @Test fun corruptJournal_refusesAndPreserves() {
        val stage = stageWith("v")
        val target = File(dir, "target.db")
        val entry = entryFor(stage)
        val writer = writerFor(target)
        File(target.path + ".publish-journal").writeText("{broken")
        assertEquals(PublishOutcome.Refused(PublishRefusal.JOURNAL_CORRUPT), publish(entry, writer))
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun differentOpAfterJournal_conflicts() {
        val stage = stageWith("v1")
        val target = File(dir, "target.db")
        val first = entryFor(stage, op = "op-1")
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(first, writer))
        val second = entryFor(stageWith("v2", "stage2.db"), "target.db", op = "op-2")
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(second, writer))
        assertEquals("v1", target.readText())
    }

    @Test fun missingStage_freshCallRefuses() {
        val target = File(dir, "target.db")
        val entry = PublishEntry(UUID.randomUUID().toString(), File(dir, "absent.db").path, target.path, "0".repeat(64), 7)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.STAGE_MISSING),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
    }

    @Test fun distinctParents_eachGetDirectorySync() {
        val subA = File(dir, "a").apply { mkdirs() }
        val subB = File(dir, "b").apply { mkdirs() }
        val stage = File(subA, "stage.db").apply { writeText("split") }
        val target = File(subB, "target.db")
        val entry = PublishEntry(UUID.randomUUID().toString(), stage.path, target.path, io.sha256(stage.path), 9)
        val writer = FilePublishPhaseWriter(File(target.path + ".publish-journal"), io)
        assertEquals(PublishOutcome.Published, publishNoReplaceInternal(entry, writer, owner, listOf(dir), io, null))
        assertEquals("split", target.readText())
        assertTrue(io.syncedDirs.contains(subA.path))
        assertTrue(io.syncedDirs.contains(subB.path))
    }

    @Test fun journalRoundTrip_preservesExactRecord() {
        val target = File(dir, "target.db")
        val writer = writerFor(target)
        val record = PublishRecord("op-1", File(dir, "s.db").path, target.path, 11, 22, "ab".repeat(32), 9, "link_then_unlink", PublishPhase.TARGET_DURABLE)
        writer.commit(record)
        assertEquals(record, writer.read())
    }

    // ---- Channel dispatch (DatabaseBridge): routing, owner binding, mapping.

    private fun dispatchArgs(stage: File, target: File, journal: File, hash: String, op: String = "op-dispatch"): Map<String, Any> =
        mapOf(
            "op" to op, "stage" to stage.path, "target" to target.path,
            "expectedHash" to hash, "epoch" to 1L, "journal" to journal.path,
        )

    @Test fun dispatch_refusesDetachedOwnerBeforeAnyIo() {
        val home = File(app.filesDir, "pub-detached").apply { mkdirs() }
        val stage = File(home, "stage.db").apply { writeText("x") }
        val target = File(home, "target.db")
        val journal = File(home, "target.db.publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(home) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, hash), "gone-engine")
                fail("detached owner must refuse")
            } catch (e: PublishRefused) {
                assertEquals(PublishRefusal.OWNER_DETACHED, e.code)
            }
        }
        assertFalse(target.exists())
        assertFalse(journal.exists())
    }

    @Test fun dispatch_refusesNonSiblingJournal() {
        val home = File(app.filesDir, "pub-scope").apply { mkdirs() }
        val stage = File(home, "stage.db").apply { writeText("x") }
        val target = File(home, "target.db")
        val elsewhere = File(app.cacheDir, "elsewhere.publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(home) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, elsewhere, hash), owner)
                fail("journal outside the target directory must refuse")
            } catch (e: IllegalStateException) {
                assertEquals("publish_journal_scope", e.message)
            }
        }
        assertFalse(target.exists())
    }

    @Test fun dispatch_mapsJournalCorruptToTypedRefusal() {
        val home = File(app.filesDir, "pub-corrupt").apply { mkdirs() }
        val stage = File(home, "stage.db").apply { writeText("x") }
        val target = File(home, "target.db")
        val journal = File(home, "target.db.publish-journal").apply { writeText("{broken") }
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(home) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, hash), owner)
                fail("corrupt journal must refuse")
            } catch (e: PublishRefused) {
                assertEquals(PublishRefusal.JOURNAL_CORRUPT, e.code)
            }
        }
        assertFalse(target.exists())
    }

    @Test fun dispatch_confirmsPublishedTargetWithoutRehashing() {
        val home = File(app.filesDir, "pub-confirm").apply { mkdirs() }
        val stage = File(home, "stage.db").apply { writeText("done") }
        val target = File(home, "target.db").apply { writeText("later-ordinary-use") }
        val journal = File(home, "target.db.publish-journal")
        val lstat = android.system.Os.lstat(stage.path)
        FilePublishPhaseWriter(journal, FakeSyscalls(home)).commit(
            PublishRecord("op-dispatch", stage.path, target.path, lstat.st_dev, lstat.st_ino,
                MessageDigest.getInstance("SHA-256").digest("done".toByteArray()).joinToString("") { "%02x".format(it) },
                1, "link_then_unlink", PublishPhase.PUBLISHED),
        )
        val hash = MessageDigest.getInstance("SHA-256").digest("done".toByteArray()).joinToString("") { "%02x".format(it) }
        // Entry content differs from the stored one: re-entry with changed
        // evidence is refused before the published-confirm path.
        withSeam(home) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, "0".repeat(64)), owner)
                fail("changed evidence must refuse")
            } catch (e: PublishRefused) {
                assertEquals(PublishRefusal.CONFLICT, e.code)
            }
        }
        // The published pair already collapsed: the stage alias is gone, so a
        // later ordinary change of the target is confirmed, not rejected.
        assertTrue(stage.delete())
        withSeam(home) {
            assertEquals(
                "published",
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, hash), owner),
            )
            assertEquals("later-ordinary-use", target.readText())
            // Confirming again stays idempotent.
            assertEquals(
                "published",
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, hash), owner),
            )
            assertEquals("later-ordinary-use", target.readText())
        }
    }
}
