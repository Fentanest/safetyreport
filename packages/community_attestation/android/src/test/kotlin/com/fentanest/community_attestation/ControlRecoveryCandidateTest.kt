package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import android.content.Context
import android.content.ContextWrapper
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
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
    @Test fun stageIsFullyCommittedClosedAndSyncedWithThePlannedEpochAndOriginalFence() {
        val artifact=ControlRecoveryCandidate(io,journal,uuid()).stage(plan)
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
