package com.fentanest.app_file_storage

import android.app.Application
import android.content.Context
import android.content.ContextWrapper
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

    private inner class FakeSyscalls(val scope: File, val events: MutableList<String>? = null) : PublishSyscalls {
        val syncedDirs = mutableListOf<String>()
        var linkError: Int? = null
        var linkHook: ((stage: String, target: String) -> Unit)? = null
        /** Simulated replacement: report a different inode for these paths. */
        var inoOverride = mapOf<String, Long>()
        private fun inoOf(p: java.nio.file.Path): Long {
            inoOverride[p.toString()]?.let { return it }
            return Files.getAttribute(p, "unix:ino", LinkOption.NOFOLLOW_LINKS) as Long
        }
        override fun stat(path: String): PublishSyscalls.Identity? {
            val p = File(path).toPath()
            if (!Files.exists(p, LinkOption.NOFOLLOW_LINKS)) return null
            val attrs = Files.readAttributes(p, java.nio.file.attribute.BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
            if (attrs.isSymbolicLink || attrs.isDirectory) {
                return PublishSyscalls.Identity(1, -1, 1, false)
            }
            val ino = inoOf(p)
            var nlink = 0
            scope.walkTopDown().filter { it.isFile }.forEach {
                try {
                    if (inoOf(it.toPath()) == ino) nlink++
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
            events?.add("syncDir:${File(dir).path}")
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

    private lateinit var controlDir: File

    @Before fun setup() {
        app = RuntimeEnvironment.getApplication()
        dir = Files.createTempDirectory("publish-noreplace").toFile()
        io = FakeSyscalls(dir)
        controlDir = File(dir, "control").apply { mkdirs() }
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

    private fun stageFor(target: File, content: String): File =
        File(target.path + ".publish-stage").apply { writeText(content) }

    private fun entryFor(target: File, op: String = UUID.randomUUID().toString(), epoch: Long = 7, programRef: PublishProgramRef? = null, creationOp: String? = null): PublishEntry =
        PublishEntry(
            op = op, stage = target.path + ".publish-stage", target = target.path,
            expectedHash = io.sha256(target.path + ".publish-stage"), epoch = epoch,
            programRef = programRef, creationOp = creationOp,
        )

    /** Write-if-absent creation-scope record; returns its op. Mirrors the
     * creator flow (Dart ensureForOpen): reuse existing, never overwrite. */
    private fun ensureRecord(target: File): String {
        val root = CreationScopeRecord.root(app).apply { mkdirs() }
        val canonical = target.canonicalPath
        val file = CreationScopeRecord.fileFor(root, canonical)
        CreationScopeRecord.decode(if (file.isFile) file.readText() else null)?.let {
            return it.creationOperationId
        }
        val op = UUID.randomUUID().toString()
        file.writeText(
            CreationScopeRecord.encode(
                creationOperationId = op, logicalStore = canonical,
                stage = "$canonical.publish-stage", dbUuid = "db-test",
                creator = "test", operation = "test-op",
            ),
        )
        return op
    }

    private fun deleteRecord(target: File) {
        CreationScopeRecord.fileFor(
            CreationScopeRecord.root(app), target.canonicalPath,
        ).delete()
    }

    /** Normalize: fill a missing creationOp from the ensured record (the
     * creator's write-ahead). Tests pinning absence pass explicit ops and
     * call the internal entry point directly. */
    private fun norm(entry: PublishEntry, target: File): PublishEntry =
        if (entry.creationOp != null) entry
        else entry.copy(creationOp = ensureRecord(target))

    private fun proofFor(entry: PublishEntry, useOwner: String = owner): PersonalOwnerProof =
        PublishOwnerProofs.forOriginalCreator(app, useOwner, File(entry.target), entry.creationOp)

    private fun publish(
        entry: PublishEntry,
        writer: PublishPhaseWriter,
        fault: ((String) -> Unit)? = null,
        useOwner: String = owner,
        personalRoot: File = dir,
        controlRoot: File = controlDir,
    ): PublishOutcome {
        val target = File(entry.target)
        val normalized = norm(entry, target)
        return publishNoReplaceInternal(
            normalized, writer, proofFor(normalized, useOwner), listOf(dir, controlDir), io,
            personalRoot, controlRoot, CreationScopeRecord.root(app), fault,
        )
    }

    private fun writerFor(target: File): FilePublishPhaseWriter =
        FilePublishPhaseWriter(File(target.path + ".publish-journal"), io)

    @Test fun personalBridgePublishesAndReentersThroughOsDatabaseRootAlias() {
        val databases = File(dir, "data/databases").apply { mkdirs() }
        val aliasParent = Files.createSymbolicLink(File(dir, "user-0").toPath(), databases.parentFile!!.toPath()).toFile()
        val context = object : ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getDatabasePath(name: String) = File(aliasParent, "databases/$name")
        }
        val target = context.getDatabasePath("community.db")
        val canonical = File(databases, target.name)
        assertNotEquals(canonical, target)
        assertEquals(canonical, target.canonicalFile)
        val stage = stageFor(canonical, "personal candidate")
        val entry = entryFor(target, creationOp = ensureRecord(canonical))
        val args = mapOf(
            "op" to entry.op, "stage" to entry.stage, "target" to entry.target,
            "journal" to entry.target + ".publish-journal", "expectedHash" to entry.expectedHash,
            "epoch" to entry.epoch, "creationOp" to entry.creationOp,
        )

        withSeam(databases) {
            assertEquals("published", DatabaseBridge.call(context, "dbPublishNoReplace", args, owner))
            assertEquals("published", DatabaseBridge.call(context, "dbPublishNoReplace", args, owner))
            val synced = (NativeStorage.publishSyscallsForTest as FakeSyscalls).syncedDirs
            assertTrue(synced.isNotEmpty())
            assertTrue(synced.all { it == databases.path })
        }
        assertEquals("personal candidate", canonical.readText())
        assertFalse(stage.exists())
        assertEquals(PublishPhase.PUBLISHED, writerFor(canonical).read()!!.phase)
    }

    @Test fun osRootAliasPublishesControlCandidateAndReentersSameOperation() {
        val realRoot = app.noBackupFilesDir.canonicalFile
        val alias = Files.createSymbolicLink(File(dir, "no-backup-alias").toPath(), realRoot.toPath()).toFile()
        val context = object : ContextWrapper(app) {
            override fun getApplicationContext(): Context = this
            override fun getNoBackupFilesDir() = alias
        }
        val (handle, lock, held) = campaignLock()
        val syscalls = object : PublishSyscalls by FakeSyscalls(realRoot) {
            override fun rename(stage: String, target: String) {
                Files.move(File(stage).toPath(), File(target).toPath())
            }
        }
        NativeStorage.publishSyscallsForTest = syscalls
        try {
            val target = File(realRoot, "campaign_control_v1.db")
            val stage = stageFor(target, "control candidate")
            val ref = ref()
            val entry = entryWithRef(target, ref).copy(strategy = CONTROL_PUBLISH_STRATEGY)
            val proof = PublishOwnerProofs.forControl(context, held, stubAuth(ref, entry.op, entry.epoch, entry.expectedHash))
            val journal = File(target.path + ".publish-journal")
            assertEquals(PublishOutcome.Published, NativeStorage.publishNoReplace(context, entry, FilePublishPhaseWriter(journal, syscalls), proof))
            val record = FilePublishPhaseWriter(journal, syscalls).read()!!
            assertEquals(PublishPhase.PUBLISHED, record.phase)
            assertEquals(entry.op, record.op)
            assertEquals(ref, record.programRef)
            assertEquals(PublishOutcome.Published, NativeStorage.publishNoReplace(context, entry, FilePublishPhaseWriter(journal, syscalls), proof))
            assertEquals(record, FilePublishPhaseWriter(journal, syscalls).read())
            assertEquals("control candidate", target.readText())
            assertFalse(stage.exists())
        } finally {
            NativeStorage.publishSyscallsForTest = null
            lock.release()
            handle.close()
            Files.delete(alias.toPath())
        }
    }

    @Test fun controlRootAliasDoesNotAuthorizeAnotherRootOrReplaceAnExistingTarget() {
        val alias = Files.createSymbolicLink(File(dir, "control-alias").toPath(), controlDir.toPath()).toFile()
        val (handle, lock, held) = campaignLock()
        try {
            val target = File(controlDir, "control.db").apply { writeText("existing target") }
            val foreign = File(dir, "other/control.db").apply { parentFile!!.mkdirs() }
            val existingIdentity = io.stat(target.path)
            for ((file, expected) in listOf(target to PublishRefusal.TARGET_EXISTS, foreign to PublishRefusal.CONFLICT)) {
                val stage = stageFor(file, "candidate")
                val entry = entryWithRef(file, ref())
                val proof = PublishOwnerProofs.forControl(app, held, stubAuth(ref(), entry.op, entry.epoch, entry.expectedHash))
                val writer = writerFor(file)
                assertEquals(
                    PublishOutcome.Refused(expected),
                    publishNoReplaceInternal(entry, writer, proof, listOf(dir, alias), io, dir, alias, CreationScopeRecord.root(app)),
                )
                assertNull(writer.read())
                assertEquals("candidate", stage.readText())
            }
            assertEquals(existingIdentity, io.stat(target.path))
            assertEquals("existing target", target.readText())
            assertFalse(foreign.exists())
        } finally {
            lock.release()
            handle.close()
            Files.delete(alias.toPath())
        }
    }

    @Test fun freshPublishesExactPairThenCollapsesToSingleTarget() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "hello")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("hello", target.readText())
        assertFalse("stage alias is unlinked", stage.exists())
        assertEquals(1, io.stat(target.path)!!.nlink)
        assertEquals(PublishPhase.PUBLISHED, writer.read()!!.phase)
        assertTrue(io.syncedDirs.contains(dir.path))
    }

    @Test fun adoptionRecordWithIntakeDigest_decodesAndFirstPublishPasses() {
        // Dart 입양 record 모양 그대로(13키, legacy origin, digest): Kotlin이
        // decode·검증하고 그 위 첫 발행이 통과한다. 12키 형식에선 decode가
        // null이라 발행이 거절된다(수리 전 적색).
        val target = File(dir, "community.db")
        val stage = stageFor(target, "adopted-content")
        val adoptionOp = "11111111-1111-4111-8111-111111111111"
        val digest = "cd".repeat(32)
        val canonical = target.canonicalPath
        fun jq(s: String) = "\"" + s.replace("\\", "\\\\").replace("\"", "\\\"") + "\""
        val recordJson =
            "{\"format\":1," +
            "\"creationOperationId\":" + jq(adoptionOp) + "," +
            "\"logicalStore\":" + jq(canonical) + "," +
            "\"stage\":" + jq("$canonical.publish-stage") + "," +
            "\"dbUuid\":\"22222222-2222-4222-8222-222222222222\"," +
            "\"creator\":\"legacy-adoption\"," +
            "\"operation\":\"legacy_empty_exception\"," +
            "\"installationId\":null," +
            "\"origin\":\"legacy_empty_exception\"," +
            "\"revision\":1," +
            "\"phase\":\"PUBLISHED\"," +
            "\"activation\":null," +
            "\"intakeDigest\":" + jq(digest) + "}"
        val root = CreationScopeRecord.root(app).apply { mkdirs() }
        CreationScopeRecord.fileFor(root, canonical).writeText(recordJson)
        val decoded = CreationScopeRecord.decode(recordJson)
        assertNotNull(decoded)
        assertEquals(digest, decoded!!.intakeDigest)
        assertEquals("legacy_empty_exception", decoded.origin)
        val entry = entryFor(target, creationOp = adoptionOp)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("adopted-content", target.readText())
        assertFalse("stage alias is unlinked", stage.exists())
    }

    @Test fun crashBetweenPlannedAndLink_retriesLink() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "retry")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "pair")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "durable")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "gone")
        val entry = entryFor(target)
        val writer = writerFor(target)
        try {
            publish(entry, writer, fault = { if (it == "unlink") throw CrashSim() })
            fail("kill after unlink")
        } catch (_: CrashSim) { }
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("gone", target.readText())
    }

    @Test fun targetOnlyWithPlanned_refusesConflictAndPreservesTarget() {
        val target = File(dir, "target.db").apply { writeText("foreign") }
        val stage = stageFor(target, "new")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "orphan")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        // Ordinary later use changes the target: not rejected by the old hash.
        target.writeText("v2-ordinary-use")
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("v2-ordinary-use", target.readText())
    }

    @Test fun publishedPair_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        // Both names after published is not an in-progress pair.
        val recreated = stageFor(target, "v1-recreated")
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(entry, writer))
        assertEquals("v1-recreated", recreated.readText())
    }

    @Test fun changedEvidence_refusesAndPreserves() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db").apply { writeText("existing") }
        val stage = stageFor(target, "new")
        val entry = entryFor(target)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.TARGET_EXISTS),
            publish(entry, writerFor(File(dir, "target.db"))),
        )
        assertEquals("existing", File(dir, "target.db").readText())
    }

    @Test fun linkRaceResolvedToOurPair_continues() {
        // Our own stage was linked to our target by a racing engine run, then
        // EEXIST: the exact same-op proof (same dev/inode + content) continues.
        val target = File(dir, "target.db")
        val stage = stageFor(target, "race")
        val entry = entryFor(target)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        Files.createLink(target.toPath(), stage.toPath())
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        assertEquals("race", target.readText())
    }

    @Test fun linkRaceLostToForeign_refusesTargetExists() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "mine")
        val entry = entryFor(target)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "src")
        val entry = entryFor(target)
        io.linkError = OsConstants.EXDEV
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.UNSUPPORTED),
            publish(entry, writerFor(target)),
        )
        assertFalse("no copy fallback", target.exists())
        assertEquals("src", stage.readText())
    }

    @Test fun changedStageAfterPlanned_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        stage.appendText("tampered")
        assertEquals(PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED), publish(entry, writer))
        assertFalse(target.exists())
    }

    @Test fun prelinkedStage_freshCallRefuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "shared")
        Files.createLink(File(dir, "alias.db").toPath(), stage.toPath())
        val entry = entryFor(target)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
    }

    @Test fun detachedOwner_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "x")
        val entry = entryFor(target)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED),
            publish(entry, writerFor(target), useOwner = "gone-engine"),
        )
        assertFalse(target.exists())
    }

    @Test fun unknownExchangeToken_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "x")
        val entry = entryFor(target).copy(exchangeToken = "no-such-token")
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
            val target = File(dir, "target.db")
            val stage = stageFor(target, "bound")
            val entry = entryFor(target).copy(exchangeToken = exchange)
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
                val target = File(dir, "target.db")
                val stage = stageFor(target, "x")
                val entry = entryFor(target).copy(exchangeToken = exchange)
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
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target)
        val writer = writerFor(target)
        File(target.path + ".publish-journal").writeText("{broken")
        assertEquals(PublishOutcome.Refused(PublishRefusal.JOURNAL_CORRUPT), publish(entry, writer))
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun differentOpAfterJournal_conflicts() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val first = entryFor(target, op = "op-1")
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(first, writer))
        File(target.path + ".publish-stage").writeText("v2")
        val second = entryFor(target, op = "op-2")
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(second, writer))
        assertEquals("v1", target.readText())
    }

    @Test fun missingStage_freshCallRefuses() {
        val target = File(dir, "target.db")
        val entry = PublishEntry(UUID.randomUUID().toString(), target.path + ".publish-stage", target.path, "0".repeat(64), 7)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.STAGE_MISSING),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
    }


    @Test fun journalRoundTrip_preservesExactRecord() {        val target = File(dir, "target.db")
        val writer = writerFor(target)
        val record = PublishRecord("op-1", File(dir, "s.db").path, target.path, 11, 22, "ab".repeat(32), 9, "link_then_unlink", PublishPhase.TARGET_DURABLE)
        writer.commit(record)
        assertEquals(record, writer.read())
    }

    private class RecordingFileOps(val events: MutableList<String>) : PublishFileOps {
        override fun exists(path: String) = File(path).isFile
        override fun readBytes(path: String) = File(path).readBytes()
        override fun writeBytesSynced(path: String, bytes: ByteArray) {
            events.add("write")
            val out = java.io.FileOutputStream(path)
            try {
                out.write(bytes)
                events.add("fileSync")
                out.fd.sync()
            } finally {
                out.close()
            }
        }
        override fun rename(from: String, to: String) {
            events.add("rename")
            check(File(from).renameTo(File(to)))
        }
        override fun deleteIfExists(path: String) {
            events.add("delete")
            File(path).delete()
        }
    }

    @Test fun journalCommitSyncsFileBeforeRename() {
        val events = mutableListOf<String>()
        val journal = File(dir, "target.db.publish-journal")
        val writer = FilePublishPhaseWriter(journal, FakeSyscalls(dir, events), RecordingFileOps(events))
        writer.commit(PublishRecord("op-1", "s", "t", 1, 2, "ab".repeat(32), 9, "link_then_unlink", PublishPhase.PLANNED))
        assertEquals(
            listOf("write", "fileSync", "syncDir:${dir.path}", "rename", "syncDir:${dir.path}"),
            events,
        )
        assertEquals(PublishPhase.PLANNED, writer.read()!!.phase)
    }

    @Test fun journalCommitWriteFailure_refusesCorruptPreserved() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target)
        val failing = object : PublishPhaseWriter {
            override fun read(): PublishRecord? = null
            override fun commit(record: PublishRecord) { throw java.io.IOException("injected") }
        }
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED),
            publishNoReplaceInternal(norm(entry, File(entry.target)), failing, proofFor(norm(entry, File(entry.target))), listOf(dir), io, dir, controlDir, CreationScopeRecord.root(app), null),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
        assertFalse(File(target.path + ".publish-journal").exists())
    }

    @Test fun realWriterCommitFailure_mapsToCorruptPreserved() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target)
        val failingFiles = object : PublishFileOps by RealPublishFileOps {
            override fun writeBytesSynced(path: String, bytes: ByteArray) {
                throw java.io.IOException("injected")
            }
        }
        val writer = FilePublishPhaseWriter(File(target.path + ".publish-journal"), io, failingFiles)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CORRUPT_PRESERVED),
            publishNoReplaceInternal(norm(entry, File(entry.target)), writer, proofFor(norm(entry, File(entry.target))), listOf(dir), io, dir, controlDir, CreationScopeRecord.root(app), null),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun publishedTargetReplaced_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        // A different file now lives at the target path (same bytes, other
        // inode): not our publication. The override simulates the swap
        // deterministically (host inode reuse would hide it).
        io.inoOverride = mapOf(target.path to (io.stat(target.path)!!.ino + 1000000L))
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(entry, writer))
        assertEquals("v1", target.readText())
    }

    @Test fun publishedTargetExtraAlias_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(PublishOutcome.Published, publish(entry, writer))
        Files.createLink(File(dir, "alias.db").toPath(), target.toPath())
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(entry, writer))
        assertEquals("v1", target.readText())
        assertTrue(File(dir, "alias.db").exists())
    }

    @Test fun targetDurableExtraAlias_refuses() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "v1")
        val entry = entryFor(target)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.TARGET_DURABLE),
        )
        // Simulate the post-unlink state, then an unexpected second alias.
        Files.createLink(target.toPath(), stage.toPath())
        assertTrue(stage.delete())
        Files.createLink(File(dir, "alias.db").toPath(), target.toPath())
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(entry, writer))
        assertEquals("v1", target.readText())
        assertEquals(PublishPhase.TARGET_DURABLE, writer.read()!!.phase)
    }

    // ---- Channel dispatch (DatabaseBridge): routing, owner binding, mapping.

    private fun dispatchArgs(stage: File, target: File, journal: File, hash: String, op: String = "op-dispatch", creationOp: String? = null): Map<String, Any> =
        mapOf(
            "op" to op, "stage" to stage.path, "target" to target.path,
            "expectedHash" to hash, "epoch" to 1L, "journal" to journal.path,
        ).let { base ->
            if (creationOp == null) base else base + ("creationOp" to creationOp)
        }

    /** Write-if-absent creation-scope record for a dispatch target. */
    private fun ensureDispatchRecord(target: File): String {
        val root = CreationScopeRecord.root(app).apply { mkdirs() }
        val canonical = target.canonicalPath
        val file = CreationScopeRecord.fileFor(root, canonical)
        CreationScopeRecord.decode(if (file.isFile) file.readText() else null)?.let {
            return it.creationOperationId
        }
        val op = UUID.randomUUID().toString()
        file.writeText(
            CreationScopeRecord.encode(
                creationOperationId = op, logicalStore = canonical,
                stage = "$canonical.publish-stage", dbUuid = "db-test",
                creator = "test", operation = "test-op",
            ),
        )
        return op
    }

    /** Product database dir: the fixed personal namespace root. */
    private fun dbDir(): File =
        app.getDatabasePath("placeholder").parentFile!!.apply { mkdirs() }

    private fun dispatchTarget(name: String): File = File(dbDir(), name)

    @Test fun dispatch_refusesDetachedOwnerBeforeAnyIo() {
        val target = dispatchTarget("dispatch-detached.db")
        val stage = File(target.path + ".publish-stage").apply { writeText("x") }
        val journal = File(target.path + ".publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(dbDir()) {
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

    @Test fun dispatch_refusesRenamedJournalInSameDir() {
        // 같은 디렉터리라도 고정 이름이 아니면 고정 namespace가 아니다.
        val home = File(app.filesDir, "pub-scope-name").apply { mkdirs() }
        val stage = File(home, "stage.db").apply { writeText("x") }
        val target = File(home, "target.db")
        val renamed = File(home, "other.publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(home) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, renamed, hash), owner)
                fail("renamed journal must refuse")
            } catch (e: IllegalStateException) {
                assertEquals("publish_journal_scope", e.message)
            }
        }
        assertFalse(target.exists())
    }

    @Test fun dispatch_mapsJournalCorruptToTypedRefusal() {
        val target = dispatchTarget("dispatch-corrupt.db")
        val stage = File(target.path + ".publish-stage").apply { writeText("x") }
        val journal = File(target.path + ".publish-journal").apply { writeText("{broken") }
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(dbDir()) {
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
        val target = dispatchTarget("dispatch-confirm.db")
        val stage = File(target.path + ".publish-stage").apply { writeText("done") }
        val journal = File(target.path + ".publish-journal")
        val creationOp = ensureDispatchRecord(target)
        // Faithful post-publish state: the pair was linked, then the stage
        // alias was unlinked, so the lone target keeps the pair identity.
        val seamForHome = FakeSyscalls(dbDir())
        val stageId = seamForHome.stat(stage.path)!!
        val doneHash = MessageDigest.getInstance("SHA-256").digest("done".toByteArray()).joinToString("") { "%02x".format(it) }
        FilePublishPhaseWriter(journal, seamForHome).commit(
            PublishRecord("op-dispatch", stage.path, target.path, stageId.dev, stageId.ino,
                doneHash, 1, "link_then_unlink", PublishPhase.PUBLISHED),
        )
        Files.createLink(target.toPath(), stage.toPath())
        assertTrue(stage.delete())
        // Entry content differs from the stored one: re-entry with changed
        // evidence is refused before the published-confirm path.
        withSeam(dbDir()) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, "0".repeat(64), creationOp = creationOp), owner)
                fail("changed evidence must refuse")
            } catch (e: PublishRefused) {
                assertEquals(PublishRefusal.CONFLICT, e.code)
            }
        }
        // Ordinary later use changes the content (same inode): confirmed,
        // not rejected by the old stage hash.
        target.writeText("later-ordinary-use")
        withSeam(dbDir()) {
            assertEquals(
                "published",
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, doneHash, creationOp = creationOp), owner),
            )
            assertEquals("later-ordinary-use", target.readText())
            // Confirming again stays idempotent.
            assertEquals(
                "published",
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, doneHash, creationOp = creationOp), owner),
            )
            assertEquals("later-ordinary-use", target.readText())
        }
    }

    @Test fun dispatch_freshWithoutCreationOp_refuses() {
        // The channel never opens a personal publication without the genesis
        // creationOp: typed refusal, no mutation.
        // creationOp: typed refusal, no mutation.
        val target = dispatchTarget("dispatch-noop.db")
        val stage = File(target.path + ".publish-stage").apply { writeText("x") }
        val journal = File(target.path + ".publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        withSeam(dbDir()) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", dispatchArgs(stage, target, journal, hash), owner)
                fail("missing creationOp must refuse")
            } catch (e: PublishRefused) {
                assertEquals(PublishRefusal.CONFLICT, e.code)
            }
        }
        assertFalse(target.exists())
        assertFalse(journal.exists())
    }

    @Test fun dispatch_noBackupRoot_matchesRealDir() {
        // The Dart resolver must read exactly this directory (P2 rootFor).
        val root = DatabaseBridge.call(app, "dbNoBackupRoot", emptyMap<String, Any>(), owner) as String
        assertEquals(app.noBackupFilesDir.absolutePath, File(root).absolutePath)
        assertTrue(File(root).isDirectory)
    }

    @Test fun dispatch_refusesProgramRef() {
        // The channel path is personal-only: a program binding is rejected,
        // never inferred or silently dropped.
        val target = dispatchTarget("dispatch-ref.db")
        val stage = File(target.path + ".publish-stage").apply { writeText("x") }
        val journal = File(target.path + ".publish-journal")
        val hash = MessageDigest.getInstance("SHA-256").digest("x".toByteArray()).joinToString("") { "%02x".format(it) }
        val args = dispatchArgs(stage, target, journal, hash).toMutableMap()
        args["programRef"] = mapOf(
            "recoveryId" to "r",
            "sourceCheckId" to "c",
            "candidateEpoch" to "00000000-0000-4000-8000-000000000001",
        )
        withSeam(dbDir()) {
            try {
                DatabaseBridge.call(app, "dbPublishNoReplace", args, owner)
                fail("channel programRef must refuse")
            } catch (e: IllegalArgumentException) {
                assertEquals("publish_program_ref", e.message)
            }
        }
        assertFalse(target.exists())
        assertFalse(journal.exists())
    }

    // ---- Owner proof boundary (optlink-4.5 Owner proof③).

    private fun campaignLock(): Triple<java.io.RandomAccessFile, java.nio.channels.FileLock, HeldStateLock> {
        val lockFile = File(app.noBackupFilesDir, "campaign_owner.lock").apply {
            parentFile!!.mkdirs()
        }
        val handle = java.io.RandomAccessFile(lockFile, "rw")
        val lock = handle.channel.lock()
        return Triple(handle, lock, HeldStateLock(lockFile, handle, lock))
    }

    private fun stubAuth(
        ref: PublishProgramRef,
        op: String,
        epoch: Long,
        hash: String,
    ): ControlPublishAuthorization = object : ControlPublishAuthorization {
        override val programRef = ref
        override val operationId = op
        override val publicationEpoch = epoch
        override val stageSha256 = hash
    }

    @Test fun forControl_revalidatesLiveLock() {
        // Only the actually-held campaign lock builds a control proof; losing
        // it fails every gate.
        val (handle, lock, held) = campaignLock()
        try {
            val ref = ref()
            val target = File(controlDir, "held.db")
            val stage = stageFor(target, "held")
            val entry = entryFor(target, programRef = ref)
            val proof = PublishOwnerProofs.forControl(app, held, stubAuth(ref, entry.op, entry.epoch, entry.expectedHash))
            assertEquals("control", proof.ownerId)
            proof.checkHeld()
            assertEquals(
                PublishOutcome.Published,
                publishNoReplaceInternal(
                    entry, writerFor(target), proof,
                    listOf(dir, controlDir), io, dir, controlDir,
                    CreationScopeRecord.root(app), null,
                ),
            )
            lock.release()
            try {
                proof.checkHeld()
                fail("released lock must not check out")
            } catch (_: IllegalStateException) {
            }
        } finally {
            handle.close()
        }
    }

    @Test fun forControl_rejectsForeignLockPath() {
        // A held lock that is NOT the campaign owner lock cannot mint a
        // control proof, even though it is a real held lock.
        val lockFile = File(dir, "other.lock")
        val handle = java.io.RandomAccessFile(lockFile, "rw")
        val lock = handle.channel.lock()
        try {
            val held = HeldStateLock(lockFile, handle, lock)
            try {
                PublishOwnerProofs.forControl(app, held, stubAuth(ref(), "op", 1, "h"))
                fail("foreign lock must not mint a control proof")
            } catch (_: IllegalArgumentException) {
            }
        } finally {
            lock.release()
            handle.close()
        }
    }

    @Test fun ownerProof_sealedAgainstExternalImplementation() {
        // The proof type is sealed: only this module's private factories can
        // produce implementations, so no outside module can forge a no-op
        // proof. The public factory surface is exactly the two product
        // factories (control + original-creator): no bool/string/JSON path
        // creates authority.
        assertTrue(PublishOwnerProof::class.java.isSealed)
        assertEquals(
            setOf("forControl", "forOriginalCreator"),
            PublishOwnerProofs::class.java.declaredMethods.map { it.name }.toSet(),
        )
        // P2-1 (2회차): 하위 proof interface도 봉인되어야 한다. 공개 비봉인
        // 하위형은 다른 모듈이 직접 구현할 수 있어 상위 봉인을 우회한다.
        // 외부 모듈의 `object : ControlOwnerProof` 구현 시도가 컴파일 실패해야
        // 하며, 여기서는 공개 API 표면으로 그 보장을 값 단언한다.
        for (sub in listOf(
            ControlOwnerProof::class.java,
            PersonalOwnerProof::class.java,
        )) {
            assertTrue("not sealed: $sub", sub.isSealed)
            val permitted = sub.permittedSubclasses ?: emptyArray()
            assertTrue("no permitted impl: $sub", permitted.isNotEmpty())
            assertTrue(
                "external impl possible: $sub",
                permitted.all { java.lang.reflect.Modifier.isPrivate(it.modifiers) },
            )
        }
    }

    @Test fun productEntry_rejectsTestSeamProof() {
        // The product entry point never accepts the test-only recording
        // proof, even a live one: product authority comes only from the two
        // product proof kinds.
        val target = File(dir, "seam-target.db")
        val stage = stageFor(target, "x")
        val entry = entryFor(target, creationOp = "op-seam")
        try {
            NativeStorage.publishNoReplace(
                app, entry, writerFor(target),
                RecordingOwnerProofForTest(events = mutableListOf()),
            )
            fail("test seam must not authorize product publication")
        } catch (e: IllegalArgumentException) {
            assertEquals("publish_proof_kind", e.message)
        }
        assertFalse(target.exists())
    }

    @Test fun originalCreatorProof_bindsLiveRegistryOnly() {
        // The personal factory consults the live engine registry on every
        // check: a detached owner refuses before any I/O.
        val target = File(dir, "detached-target.db")
        val stage = stageFor(target, "x")
        val entry = entryFor(target)
        val proof = PublishOwnerProofs.forOriginalCreator(app, "gone-engine", target, null)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED),
            publishNoReplaceInternal(
                entry,
                FilePublishPhaseWriter(File(target.path + ".publish-journal"), io),
                proof,
                listOf(dir, controlDir),
                io,
                dir,
                controlDir,
                CreationScopeRecord.root(app),
                null,
            ),
        )
        assertFalse(target.exists())
        assertEquals("x", stage.readText())
    }

    // ---- Per-point hold rechecks (conditional agreement ① + ff7905b8).

    @Test fun checkPoints_fireInContractOrder() {
        val events = mutableListOf<String>()
        val fakeIo = FakeSyscalls(dir, events)
        val target = File(dir, "target.db")
        val stage = stageFor(target, "order")
        val entry = entryFor(target)
        val journal = File(target.path + ".publish-journal")
        val writer = FilePublishPhaseWriter(journal, fakeIo, RecordingFileOps(events))
        val proof = RecordingOwnerProofForTest(events = events)
        val faults = mutableListOf<String>()
        val outcome = publishNoReplaceInternal(entry, writer, proof, listOf(dir), fakeIo, dir, controlDir, CreationScopeRecord.root(app)) { faults.add(it) }
        assertEquals(PublishOutcome.Published, outcome)
        val d = dir.path
        assertEquals(
            listOf(
                "check", // entry
                "check", // pre-PLANNED-commit
                "write", "fileSync", "syncDir:$d", "rename", "syncDir:$d", // journal commit
                "check", // pre-link
                // link (real syscall, silent)
                "syncDir:$d", // target parent
                "check", // post-target-sync
                "check", // pre-TARGET_DURABLE-commit
                "write", "fileSync", "syncDir:$d", "rename", "syncDir:$d", // journal commit
                "check", // pre-unlink
                // unlink (silent)
                "syncDir:$d", // stage parent
                "check", // post-stage-sync
                "check", // pre-PUBLISHED-commit
                "write", "fileSync", "syncDir:$d", "rename", "syncDir:$d", // journal commit
            ),
            events,
        )
        assertEquals(
            listOf("link", "target_sync", "commit_target_durable", "unlink", "stage_sync", "commit_published"),
            faults,
        )
    }

    @Test fun detachedMidFlight_haltsWithJournalUnadvanced() {
        val events = mutableListOf<String>()
        val fakeIo = FakeSyscalls(dir, events)
        val target = File(dir, "target.db")
        val stage = stageFor(target, "halt")
        val entry = entryFor(target)
        val writer = FilePublishPhaseWriter(File(target.path + ".publish-journal"), fakeIo)
        val proof = RecordingOwnerProofForTest(events = events, live = true)
        // Detach right after the link: the next gate (post-target-sync
        // check) must halt instead of committing TARGET_DURABLE.
        val halted = publishNoReplaceInternal(entry, writer, proof, listOf(dir), fakeIo, dir, controlDir, CreationScopeRecord.root(app)) { point ->
            events.add("fault:$point")
            if (point == "link") proof.live = false
        }
        assertEquals(PublishOutcome.Refused(PublishRefusal.OWNER_DETACHED), halted)
        assertEquals(PublishPhase.PLANNED, writer.read()!!.phase)
        assertTrue(stage.exists())
        assertTrue(target.exists())
        // Both aliases are still ours; nothing was unlinked or advanced.
        assertEquals(2L, fakeIo.stat(stage.path)!!.nlink)
    }

    private fun ref(op: String = "rec-1") = PublishProgramRef(
        recoveryId = "recovery-$op",
        sourceCheckId = "check-$op",
        candidateEpoch = "00000000-0000-4000-8000-000000000001",
    )

    private fun entryWithRef(target: File, ref: PublishProgramRef): PublishEntry =
        entryFor(target, programRef = ref)

    private fun controlPublish(
        entry: PublishEntry,
        writer: PublishPhaseWriter,
        held: HeldStateLock,
        auth: ControlPublishAuthorization,
        fault: ((String) -> Unit)? = null,
    ): PublishOutcome = publishNoReplaceInternal(
        entry, writer, PublishOwnerProofs.forControl(app, held, auth),
        listOf(dir, controlDir), io, dir, controlDir, CreationScopeRecord.root(app), fault,
    )

    @Test fun journalRoundTrip_preservesProgramRef() {
        val target = File(dir, "target.db")
        val writer = writerFor(target)
        val record = PublishRecord("op-1", File(dir, "s.db").path, target.path, 11, 22, "ab".repeat(32), 9, "link_then_unlink", PublishPhase.TARGET_DURABLE, ref())
        writer.commit(record)
        assertEquals(record, writer.read())
        // v1 journals have no binding and read as null programRef.
        val rawV1 = writer.serialize(record.copy(programRef = null)).replace("\"format\":2", "\"format\":1").replace(",\"programRef\":null", "")
        val parsedV1 = writer.parse(rawV1)
        assertEquals(null, parsedV1.programRef)
        assertEquals(PublishPhase.TARGET_DURABLE, parsedV1.phase)
    }

    @Test fun changedProgramRef_rejects() {
        val (handle, lock, held) = campaignLock()
        try {
            val target = File(controlDir, "bound.db")
            val stage = stageFor(target, "v1")
            val entry = entryFor(target, programRef = ref())
            val writer = writerFor(target)
            val auth = stubAuth(ref(), entry.op, entry.epoch, entry.expectedHash)
            assertEquals(PublishOutcome.Published, controlPublish(entry, writer, held, auth))
            // Same op, different program binding: not a replay, a conflict.
            val changed = entry.copy(programRef = ref("other"))
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(changed, writer, held, auth),
            )
            assertEquals("v1", target.readText())
        } finally {
            lock.release()
            handle.close()
        }
    }

    @Test fun legacyJournalWithoutBinding_neverInferredAsPersonal() {
        // A v1 journal carries no programRef. A control re-entry (programRef
        // set) must refuse it; only the matching personal entry may resume.
        val target = File(dir, "legacy.db")
        val stage = stageFor(target, "legacy")
        val writer = writerFor(target)
        val personal = PublishEntry(UUID.randomUUID().toString(), stage.path, target.path, io.sha256(stage.path), 3)
        val record = PublishRecord(
            personal.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino,
            personal.expectedHash, 3, "link_then_unlink", PublishPhase.PLANNED, programRef = null,
        )
        // Hand-write a v1 journal (no programRef key at all).
        val rawV1 = writer.serialize(record).replace("\"format\":2", "\"format\":1").replace(",\"programRef\":null", "")
        File(target.path + ".publish-journal").writeText(rawV1)
        assertEquals(null, writer.read()!!.programRef)
        val control = personal.copy(programRef = ref())
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(control, writer))
        // Matching personal entry resumes normally.
        assertEquals(PublishOutcome.Published, publish(personal, writer))
        assertEquals("legacy", target.readText())
    }

    @Test fun legacyJournalOnControlTarget_neverResumedAsPersonal() {
        // P2-5: a binding-less old control record is preserved/refused, never
        // inferred personal. A null-ref personal entry on a control target is
        // a category error even when the journal itself has no binding.
        val target = File(controlDir, "legacy-control.db")
        val stage = stageFor(target, "legacy")
        val writer = writerFor(target)
        val personal = PublishEntry(UUID.randomUUID().toString(), stage.path, target.path, io.sha256(stage.path), 3)
        val record = PublishRecord(
            personal.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino,
            personal.expectedHash, 3, "link_then_unlink", PublishPhase.PLANNED, programRef = null,
        )
        val rawV1 = writer.serialize(record).replace("\"format\":2", "\"format\":1").replace(",\"programRef\":null", "")
        File(target.path + ".publish-journal").writeText(rawV1)
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(personal, writer))
        assertFalse(target.exists())
        assertEquals("legacy", stage.readText())
    }

    @Test fun issuedEpoch_isImmutableAcrossReentry() {
        val target = File(dir, "target.db")
        val stage = stageFor(target, "e")
        val entry = entryFor(target)
        val writer = writerFor(target)
        try {
            publish(entry, writer, fault = { if (it == "commit_target_durable") throw CrashSim() })
            fail("kill after target_durable")
        } catch (_: CrashSim) {
        }
        // A retry with a new entry epoch is not the same publication.
        val changed = entry.copy(epoch = entry.epoch + 1)
        assertEquals(PublishOutcome.Refused(PublishRefusal.CONFLICT), publish(changed, writer))
        assertEquals(PublishPhase.TARGET_DURABLE, writer.read()!!.phase)
    }

    // ---- Creation-scope record binding (optlink-4.9 fail-first).

    private fun recordFileFor(target: File): File =
        CreationScopeRecord.fileFor(
            CreationScopeRecord.root(app),
            target.canonicalPath,
        )

    private fun writePreparedRecord(target: File, op: String) {
        val root = CreationScopeRecord.root(app).apply { mkdirs() }
        val record = CreationScopeRecord.fileFor(root, target.canonicalPath)
        record.writeText(
            CreationScopeRecord.encode(
                creationOperationId = op,
                logicalStore = target.canonicalPath,
                stage = target.canonicalPath + ".publish-stage",
                dbUuid = "db-test",
                creator = "test",
                operation = "test-op",
            ),
        )
    }

    @Test fun freshPersonalPublishWithoutRecord_refuses() {
        // A fresh personal publication with no creation-scope record is not
        // an original creation — today it
        // publishes, after the fix it refuses before any mutation.
        val target = File(dir, "norecord.db")
        val stage = stageFor(target, "v")
        deleteRecord(target)
        assertFalse(recordFileFor(target).exists())
        val entry = entryFor(target, creationOp = "op-without-record")
        val proof = proofFor(entry)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publishNoReplaceInternal(
                entry, writerFor(target), proof,
                listOf(dir, controlDir), io, dir, controlDir,
                CreationScopeRecord.root(app), null,
            ),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
        assertFalse(recordFileFor(target).exists())
    }

    @Test fun freshPersonalPublishWithoutCreationOp_refuses() {
        // Null creationOp never opens a personal publication, even with the
        // claim matching (both null): the ground-truth record cannot match.
        val target = File(dir, "noop.db")
        val stage = stageFor(target, "v")
        deleteRecord(target)
        val entry = entryFor(target, creationOp = null)
        val proof = PublishOwnerProofs.forOriginalCreator(app, owner, target, null)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publishNoReplaceInternal(
                entry, writerFor(target), proof,
                listOf(dir, controlDir), io, dir, controlDir,
                CreationScopeRecord.root(app), null,
            ),
        )
        assertFalse(target.exists())
    }

    @Test fun reentryWithRecordDeleted_refuses() {
        // A journal without its creation-scope record is tampered or
        // incomplete: never resumed, everything preserved.
        val target = File(dir, "unrecorded.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target, creationOp = "op-wiped")
        val writer = writerFor(target)
        writePreparedRecord(target, "op-wiped")
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        assertTrue(recordFileFor(target).delete())
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publishNoReplaceInternal(
                entry, writer, proofFor(entry),
                listOf(dir, controlDir), io, dir, controlDir,
                CreationScopeRecord.root(app), null,
            ),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun personalProof_claimMismatch_refuses() {
        // The proof claim, the entry and the record must all agree: a claim
        // for a different creation op never publishes, even when entry and
        // record match. The aligned triple publishes.
        val target = File(dir, "claim-mismatch.db")
        val stage = stageFor(target, "v")
        writePreparedRecord(target, "op-entry")
        val entry = entryFor(target, creationOp = "op-entry")
        val proof = PublishOwnerProofs.forOriginalCreator(app, owner, target, "op-claim")
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publishNoReplaceInternal(
                entry, writerFor(target), proof,
                listOf(dir, controlDir), io, dir, controlDir,
                CreationScopeRecord.root(app), null,
            ),
        )
        assertFalse(target.exists())
        val alignedEntry = entryFor(target, creationOp = "op-entry")
        val alignedProof =
            PublishOwnerProofs.forOriginalCreator(app, owner, target, "op-entry")
        assertEquals(
            PublishOutcome.Published,
            publishNoReplaceInternal(
                alignedEntry, writerFor(target), alignedProof,
                listOf(dir, controlDir), io, dir, controlDir,
                CreationScopeRecord.root(app), null,
            ),
        )
    }

    // ---- Fixed-namespace scope classification (P2-2) + exact names (P2-4).

    @Test fun personalTarget_rejectsControlProof() {
        // A control proof on a personal target is a category error, even with
        // a matching authorization: the scope gate fires before any I/O.
        val (handle, lock, held) = campaignLock()
        try {
            val target = File(dir, "scope-personal.db")
            val stage = stageFor(target, "v")
            val entry = entryFor(target, programRef = ref())
            val writer = writerFor(target)
            val auth = stubAuth(ref(), entry.op, entry.epoch, entry.expectedHash)
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entry, writer, held, auth),
            )
            assertFalse(target.exists())
            assertEquals("v", stage.readText())
        } finally {
            lock.release()
            handle.close()
        }
    }

    @Test fun personalTarget_rejectsProgramRef() {
        // Caller null-claims decide nothing: a programRef on a personal
        // target refuses instead of publishing as control.
        val target = File(dir, "scope-ref.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target, programRef = ref())
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun controlTarget_rejectsPersonalProof() {
        // A null ref never opens a control publication, and a personal proof
        // never authorizes a control target.
        val target = File(controlDir, "scope-ctrl.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    @Test fun controlTarget_rejectsNullRefWithControlProof() {
        // Even with the genuine campaign lock held, an entry without binding
        // cannot publish a control target.
        val (handle, lock, held) = campaignLock()
        try {
            val target = File(controlDir, "scope-nullref.db")
            val stage = stageFor(target, "v")
            val entry = entryFor(target)
            val auth = stubAuth(ref(), entry.op, entry.epoch, entry.expectedHash)
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entry, writerFor(target), held, auth),
            )
            assertFalse(target.exists())
        } finally {
            lock.release()
            handle.close()
        }
    }

    @Test fun controlTarget_rejectsAuthMismatch() {
        // A different op, epoch or hash than the held plan projected is not
        // our publication: refused before any mutation, on fresh targets
        // (no journal to compare against) as well as on re-entry.
        val (handle, lock, held) = campaignLock()
        try {
            val target = File(controlDir, "scope-mismatch.db")
            val stage = stageFor(target, "v")
            val entry = entryFor(target, programRef = ref())
            val writer = writerFor(target)
            val good = stubAuth(ref(), entry.op, entry.epoch, entry.expectedHash)
            assertEquals(PublishOutcome.Published, controlPublish(entry, writer, held, good))
            // Re-entry mismatches (journal present).
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entry.copy(programRef = ref("other")), writerFor(target), held, good),
            )
            assertEquals("v", target.readText())
            // Fresh mismatches (no journal): the binding is checked against
            // the proof alone.
            val freshOp = File(controlDir, "scope-mismatch-op.db")
            stageFor(freshOp, "v")
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entryFor(freshOp, programRef = ref()).copy(op = "other-op"), writerFor(freshOp), held, good),
            )
            assertFalse(freshOp.exists())
            val freshEpoch = File(controlDir, "scope-mismatch-epoch.db")
            stageFor(freshEpoch, "v")
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entryFor(freshEpoch, programRef = ref()).copy(epoch = entry.epoch + 1), writerFor(freshEpoch), held, good),
            )
            assertFalse(freshEpoch.exists())
            val freshHash = File(controlDir, "scope-mismatch-hash.db")
            stageFor(freshHash, "v")
            assertEquals(
                PublishOutcome.Refused(PublishRefusal.CONFLICT),
                controlPublish(entryFor(freshHash, programRef = ref()).copy(expectedHash = "0".repeat(64)), writerFor(freshHash), held, good),
            )
            assertFalse(freshHash.exists())
        } finally {
            lock.release()
            handle.close()
        }
    }

    @Test fun wrongStageName_refusesBeforeMutation() {
        // The stage name is derived, never caller-chosen: an off-namespace
        // stage refuses even with correct content.
        val target = File(dir, "exact.db")
        val impostor = File(dir, "exact.db.wrong-stage").apply { writeText("v") }
        val entry = PublishEntry(
            UUID.randomUUID().toString(), impostor.path, target.path,
            io.sha256(impostor.path), 7,
        )
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publish(entry, writerFor(target)),
        )
        assertFalse(target.exists())
        assertFalse(File(target.path + ".publish-journal").exists())
    }

    @Test fun wrongJournalName_refusesBeforeMutation() {
        // The journal name is derived, never caller-chosen.
        val target = File(dir, "exact-journal.db")
        val stage = stageFor(target, "v")
        val entry = entryFor(target)
        val writer = FilePublishPhaseWriter(File(dir, "other.publish-journal"), io)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publish(entry, writer),
        )
        assertFalse(target.exists())
        assertEquals("v", stage.readText())
    }

    // ---- Link/unlink re-verification (P2-3).

    @Test fun swappedStageBetweenVerifyAndLink_neverLinks() {
        // Fault injection at the exact gap: the re-entry verification sees
        // the planned stage, but the alias behind the same path is swapped
        // before the link. The pre-link re-verification refuses STAGE_CHANGED
        // and no target alias is created.
        val target = File(dir, "swaplink.db")
        val stage = stageFor(target, "v1")
        val creationOp = ensureRecord(target)
        val entry = entryFor(target, creationOp = creationOp)
        val writer = writerFor(target)
        writer.commit(
            PublishRecord(entry.op, stage.path, target.path, 1, io.stat(stage.path)!!.ino, entry.expectedHash, 7, "link_then_unlink", PublishPhase.PLANNED),
        )
        var stats = 0
        val gapped = object : PublishSyscalls by io {
            override fun stat(path: String): PublishSyscalls.Identity? {
                val got = io.stat(path)
                if (path == stage.path && got != null) {
                    stats++
                    if (stats >= 2) return got.copy(ino = got.ino + 1000000L)
                }
                return got
            }
        }
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.STAGE_CHANGED),
            publishNoReplaceInternal(entry, writer, proofFor(entry), listOf(dir, controlDir), gapped, dir, controlDir, CreationScopeRecord.root(app), null),
        )
        assertFalse(target.exists())
        assertEquals("v1", stage.readText())
    }

    @Test fun swappedPairBetweenDurableAndUnlink_neverUnlinksForeignPair() {
        // Fault injection at the commit_target_durable gap: the whole pair is
        // swapped (same content, fresh inodes) after durability was recorded.
        // The unlink gate re-checks against the planned pair and refuses.
        val target = File(dir, "swapdurable.db")
        val stage = stageFor(target, "same-bytes")
        val entry = entryFor(target)
        val writer = writerFor(target)
        assertEquals(
            PublishOutcome.Refused(PublishRefusal.CONFLICT),
            publish(entry, writer, fault = { point ->
                if (point == "commit_target_durable") {
                    // Simulate a whole-pair swap (same content, fresh inodes)
                    // through the syscall seam: real files stay byte-identical
                    // so only the dev/ino re-check can tell.
                    val swapped = io.stat(stage.path)!!.ino + 1000000L
                    io.inoOverride = mapOf(stage.path to swapped, target.path to swapped)
                }
            }),
        )
        assertEquals(PublishPhase.TARGET_DURABLE, writer.read()!!.phase)
        assertEquals("same-bytes", target.readText())
        assertTrue(stage.exists())
    }

    @Test fun invalidProgramRefFormat_rejectsJournal() {
        val target = File(dir, "target.db")
        val writer = writerFor(target)
        val good = PublishRecord("op-1", "s", target.path, 1, 2, "ab".repeat(32), 9, "link_then_unlink", PublishPhase.PLANNED, ref())
        val raw = writer.serialize(good).replace("00000000-0000-4000-8000-000000000001", "")
        // Empty candidateEpoch is not a valid binding: the whole journal is corrupt.
        File(target.path + ".publish-journal").writeText(raw)
        try {
            writerFor(target).read()
            fail("invalid programRef must not read")
        } catch (_: PublishJournalCorrupt) {
        }
    }
}
