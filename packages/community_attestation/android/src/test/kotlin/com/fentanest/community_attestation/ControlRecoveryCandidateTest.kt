package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.StorageSystemCalls
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import android.content.Context
import android.content.ContextWrapper
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowSQLiteConnection
import java.io.File
import java.io.IOException
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryCandidateTest {
    private lateinit var root:File;private lateinit var owner:CampaignOwnerLock;private lateinit var io:ControlRecoveryIo;private lateinit var journal:ControlRecoveryJournal;private lateinit var plan:RecoveryPlan
    @Before fun setup() {
        installStorageHostIo();root=Files.createTempDirectory("recovery-unpublished-").toFile();val app=object:ContextWrapper(RuntimeEnvironment.getApplication()){override fun getApplicationContext():Context=this;override fun getNoBackupFilesDir()=root}
        owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        io=ControlRecoveryIo(app,root){owner.storageProof().check()};journal=ControlRecoveryJournal(io)
        File(root,"campaign_control_v1.db").writeText("preserved-original-family")
        val facts=RecoveryContinuity(2,uuid(),uuid(),"InProgress",uuid())
        plan=RecoveryPlan.planned(io.inventory(),facts,RecoveryOrigin.CONTROL);journal.commit(plan)
        // Fixture only: prepare a real archived family. Production archive/publish entry awaits OWNER port.
        Files.move(File(root,"campaign_control_v1.db").toPath(),File(root,"campaign_control_v1.db.corrupt.${plan.archiveOperation}").toPath())
        plan=plan.copy(phase=RecoveryJournalPhase.ARCHIVED);journal.commit(plan)
    }
    @After fun cleanup(){(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}

    @Test fun stagePublishesSingleFileUnderAndroidTruncateDefault() {
        ShadowSQLiteConnection.setDefaultJournalMode("TRUNCATE")
        val probe = File(root, "truncate-mode-probe.db")
        SQLiteDatabase.openOrCreateDatabase(probe, null).use { db ->
            db.disableWriteAheadLogging()
            db.rawQuery("PRAGMA journal_mode", null).use {
                assertTrue(it.moveToFirst())
                assertEquals("truncate", it.getString(0))
            }
            db.execSQL("CREATE TABLE probe(value INTEGER)")
        }
        val probeJournal = File(probe.path + "-journal")
        assertTrue(probeJournal.isFile)
        assertEquals(0L, probeJournal.length())

        val artifact = ControlRecoveryCandidate(io, journal, uuid()).stage(plan)
        assertEquals(plan.candidateEpoch, artifact.candidateEpoch)
        assertFalse(File(root, artifact.stageBasename + "-journal").exists())
        assertFalse(File(root, ControlPublishNames.TARGET).exists())
    }

    @Test fun archivedStageResumesWithSameBytesAfterSqliteRetiresTruncateJournal() {
        val stage = File(root, plan.stageBasename)
        SQLiteDatabase.openOrCreateDatabase(stage, null).use { db ->
            db.disableWriteAheadLogging()
            db.rawQuery("PRAGMA journal_mode=TRUNCATE", null).use {
                assertTrue(it.moveToFirst())
                assertEquals("truncate", it.getString(0))
            }
            CampaignLedger.forRecoveryStage(db, uuid(), { 1L }, { 1L }, { true }, plan)
        }
        val rollback = File(stage.path + "-journal")
        assertTrue(rollback.isFile)
        assertEquals(0L, rollback.length())
        val original = File(root, "campaign_control_v1.db.corrupt.${plan.archiveOperation}")
        val before = HostPublishSyscalls.sha256(stage.path)
        val originalHash = HostPublishSyscalls.sha256(original.path)
        val identity = HostPublishSyscalls.stat(stage.path)

        val artifact = ControlRecoveryCandidate(io, journal, uuid()).stage(plan)

        assertEquals(before, artifact.sha256)
        assertEquals(identity, HostPublishSyscalls.stat(stage.path))
        assertEquals(originalHash, HostPublishSyscalls.sha256(original.path))
        assertEquals(plan, journal.read())
        assertFalse(rollback.exists())
        assertFalse(File(root, ControlPublishNames.TARGET).exists())
    }

    @Test fun unverifiedSidecarsStayUntouchedBesideCompleteArchivedStage() {
        val stage = File(root, plan.stageBasename)
        val artifact = ControlRecoveryCandidate(io, journal, uuid()).stage(plan)
        val rollback = File(stage.path + "-journal")
        rollback.writeBytes(byteArrayOf(42))
        assertThrows(Exception::class.java) { ControlRecoveryCandidate(io, journal, uuid()).stage(plan) }
        assertArrayEquals(byteArrayOf(42), rollback.readBytes())
        Files.delete(rollback.toPath())

        for (suffix in listOf("-wal", "-shm")) {
            val sidecar = File(stage.path + suffix)
            assertTrue(sidecar.createNewFile())
            assertThrows(Exception::class.java) { ControlRecoveryCandidate(io, journal, uuid()).stage(plan) }
            assertTrue(sidecar.isFile)
            Files.delete(sidecar.toPath())
        }

        val other = File(root, "another-empty-file")
        assertTrue(other.createNewFile())
        Files.createLink(rollback.toPath(), other.toPath())
        assertThrows(Exception::class.java) { ControlRecoveryCandidate(io, journal, uuid()).stage(plan) }
        assertTrue(Files.isSameFile(rollback.toPath(), other.toPath()))
        assertEquals(artifact.sha256, HostPublishSyscalls.sha256(stage.path))
        assertEquals(plan, journal.read())
        assertFalse(File(root, ControlPublishNames.TARGET).exists())
    }

    @Test fun populatedColdRollbackJournalBesideCompleteStageIsPreservedAndRefused() {
        val stage = File(root, plan.stageBasename)
        val artifact = ControlRecoveryCandidate(io, journal, uuid()).stage(plan)
        val identity = HostPublishSyscalls.stat(stage.path)
        val original = File(root, "campaign_control_v1.db.corrupt.${plan.archiveOperation}")
        val originalBytes = original.readBytes()
        val cold = ByteArray(512)
        val rollback = File(stage.path + "-journal").apply { writeBytes(cold) }

        assertThrows(Exception::class.java) { ControlRecoveryCandidate(io, journal, uuid()).stage(plan) }

        assertArrayEquals(cold, rollback.readBytes())
        assertEquals(artifact.sha256, HostPublishSyscalls.sha256(stage.path))
        assertEquals(identity, HostPublishSyscalls.stat(stage.path))
        assertArrayEquals(originalBytes, original.readBytes())
        assertEquals(plan, journal.read())
        assertFalse(File(root, ControlPublishNames.TARGET).exists())
    }

    @Test fun secondInterruptionDuringPartialStageRemovalLeavesMainForReentry() {
        // File state left by the first interruption during SQLite creation.
        val stage = File(root, plan.stageBasename).apply { writeBytes(ByteArray(0)) }
        val rollback = File(stage.path + "-journal").apply { writeBytes(ByteArray(512)) }
        val original = File(root, "campaign_control_v1.db.corrupt.${plan.archiveOperation}")
        val originalBytes = original.readBytes()
        val realIo = checkNotNull(NativeStorage.systemCallsForTest)
        var interrupted = false
        NativeStorage.systemCallsForTest = object : StorageSystemCalls by realIo {
            override fun remove(file: File) {
                if (file == rollback) {
                    interrupted = true
                    throw IOException("interrupted before rollback journal removal")
                }
                realIo.remove(file)
            }
        }
        try {
            assertThrows(Exception::class.java) { ControlRecoveryCandidate(io, journal, uuid()).stage(plan) }
        } finally {
            NativeStorage.systemCallsForTest = realIo
        }
        assertTrue(interrupted)
        assertTrue(stage.isFile)
        assertTrue(rollback.isFile)
        assertEquals(plan, journal.read())

        val artifact = ControlRecoveryCandidate(io, journal, uuid()).stage(plan)
        assertEquals(plan.recoveryId, artifact.recoveryId)
        assertEquals(plan.candidateEpoch, artifact.candidateEpoch)
        assertEquals(artifact.sha256, HostPublishSyscalls.sha256(stage.path))
        assertArrayEquals(originalBytes, original.readBytes())
        assertEquals(plan, journal.read())
        assertFalse(rollback.exists())
        assertFalse(File(root, ControlPublishNames.TARGET).exists())
    }

    @Test fun stageIsFullyCommittedClosedAndSyncedWithThePlannedEpochAndOriginalFence() {
        var opened = false
        io.cutForTest = { step ->
            if (step == "candidate_opened") {
                opened = true
                for (suffix in listOf("-wal", "-shm")) {
                    assertFalse(File(root, plan.stageBasename + suffix).exists())
                }
            }
        }
        val artifact=ControlRecoveryCandidate(io,journal,uuid()).stage(plan)
        assertTrue(opened)
        assertEquals(plan.candidateEpoch,artifact.candidateEpoch);assertTrue(artifact.size>0);assertTrue(Regex("[0-9a-f]{64}").matches(artifact.sha256))
        assertFalse(File(root,"campaign_control_v1.db").exists())
        SQLiteDatabase.openDatabase(File(root,artifact.stageBasename).path,null,SQLiteDatabase.OPEN_READONLY).use {db ->
            val c=db.rawQuery("SELECT body FROM control WHERE id='1'",null).use {it.moveToFirst();ControlRecoveryJson.objectFrom(it.getString(0).toByteArray())}
            assertEquals(plan.candidateEpoch,c.text("ledgerEpoch"));assertEquals("Recovering",c.text("health"));assertEquals("InProgress",c.text("resetState"))
            assertEquals(plan.continuity!!.bound,c.text("boundDbUuid"));assertEquals(plan.continuity!!.resetTarget,c.text("resetTargetUuid"))
            for(table in CampaignLedger.tables.filter {it!="control"})db.rawQuery("SELECT count(*) FROM $table",null).use {it.moveToFirst();assertEquals(table,0L,it.getLong(0))}
        }
        assertEquals("preserved-original-family",File(root,"campaign_control_v1.db.corrupt.${plan.archiveOperation}").readText())
    }
    @Test fun exactOwnedUnpublishedPartialRebuildsButACompleteStageIsReused() {
        File(root,plan.stageBasename).writeText("partial-stage")
        val first=ControlRecoveryCandidate(io,journal,uuid()).stage(plan)
        val second=ControlRecoveryCandidate(io,journal,uuid()).stage(plan)
        assertEquals(first,second);assertEquals(plan,journal.read())
    }
    @Test fun canonicalAppearanceOrChangedArchivePreventsAnyRebuildOrOverwrite() {
        val canonical=File(root,"campaign_control_v1.db");canonical.writeText("newly appeared authoritative bytes")
        assertThrows(Exception::class.java){ControlRecoveryCandidate(io,journal,uuid()).stage(plan)}
        assertEquals("newly appeared authoritative bytes",canonical.readText());assertFalse(File(root,plan.stageBasename).exists())
        canonical.delete();File(root,"campaign_control_v1.db.corrupt.${plan.archiveOperation}").appendText("changed")
        assertThrows(Exception::class.java){ControlRecoveryCandidate(io,journal,uuid()).stage(plan)};assertFalse(File(root,plan.stageBasename).exists())
    }
    @Test fun aDifferentCompleteStageOrExistingLedgerCannotBeSeededAsThisCandidate() {
        val stage=File(root,plan.stageBasename)
        SQLiteDatabase.openOrCreateDatabase(stage,null).use {db ->db.disableWriteAheadLogging();CampaignLedger(db,uuid(),{1000L},{1000L})}
        val before=stage.readBytes()
        assertThrows(Exception::class.java){ControlRecoveryCandidate(io,journal,uuid()).stage(plan)}
        assertArrayEquals(before,stage.readBytes())
        SQLiteDatabase.create(null).use {db ->
            val original=CampaignLedger(db,uuid(),{1000L},{1000L});val originalBody=original.v2Read("control","1")!!.toString()
            assertThrows(ControlError::class.java){CampaignLedger.forRecoveryStage(db,uuid(),{1000L},{1000L},{true},plan)}
            assertEquals(originalBody,original.v2Read("control","1")!!.toString())
        }
    }
    @Test fun actualCloseFailurePoisonsTheBuilderAndCannotAdvanceOrPublish() {
        val builder=ControlRecoveryCandidate(io,journal,uuid());var held:SQLiteDatabase?=null
        builder.closeForTest={held=it;throw IOException("close acknowledgment unavailable")}
        try {
            assertThrows(Exception::class.java){builder.stage(plan)}
            assertThrows(ControlError::class.java){builder.stage(plan)}
            assertEquals(plan,journal.read());assertFalse(File(root,"campaign_control_v1.db").exists())
        }finally {held?.close()}
    }
}
