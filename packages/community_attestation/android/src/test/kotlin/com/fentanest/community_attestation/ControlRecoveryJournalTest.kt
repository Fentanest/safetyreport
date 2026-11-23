package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import android.content.Context
import android.content.ContextWrapper
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.io.IOException
import java.nio.file.Files

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
class ControlRecoveryJournalTest {
    private lateinit var root:File;private lateinit var owner:CampaignOwnerLock;private lateinit var io:ControlRecoveryIo;private lateinit var journal:ControlRecoveryJournal
    @Before fun setup() {
        installStorageHostIo();root=Files.createTempDirectory("native-recovery-journal-").toFile();val app=object:ContextWrapper(RuntimeEnvironment.getApplication()){override fun getApplicationContext():Context=this;override fun getNoBackupFilesDir()=root}
        owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
        io=ControlRecoveryIo(app,root){owner.storageProof().check()};journal=ControlRecoveryJournal(io)
        File(root,"campaign_control_v1.db").writeText("original-preserved-source")
    }
    @After fun cleanup() {
        (owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close() // fixture teardown only, never product recovery proof
        root.deleteRecursively();clearStorageHostIo()
    }
    private fun plan()=RecoveryPlan.planned(io.inventory(),null,RecoveryOrigin.NONE)
    @Test fun actualCheckedWriteRoundTripsAndRejectsOperationOrApprovalRegression() {
        val p=plan();journal.commit(p);assertEquals(p,journal.read())
        journal.commit(p.copy(phase=RecoveryJournalPhase.ARCHIVED));assertEquals(RecoveryJournalPhase.ARCHIVED,journal.read()!!.phase)
        assertThrows(ControlError::class.java){journal.commit(p)}
        assertThrows(ControlError::class.java){journal.commit(plan())}
        assertEquals("original-preserved-source",File(root,"campaign_control_v1.db").readText())
    }
    @Test fun onlyAnIntactPlannedNewWithUnchangedOriginalSetCanBecomeTheJournal() {
        val p=plan();io.cutForTest={if(it=="journal_before_rename")throw IOException("cut")}
        assertThrows(IOException::class.java){journal.commit(p)}
        assertFalse(File(root,"campaign_control_recovery_v1.json").exists())
        io.cutForTest=null;assertEquals(p,journal.read());assertEquals(p.candidateEpoch,journal.read()!!.candidateEpoch)
        assertFalse(File(root,"campaign_control_recovery_v1.json.new").exists())
    }
    @Test fun partialNewOrChangedSourceOrUnauthorizedStageNeverPromotes() {
        val p=plan();val fresh=File(root,"campaign_control_recovery_v1.json.new")
        // TORN-WRITES: a strict prefix is an uncommitted write — never promoted (no base appears), removed.
        fresh.writeText("{\"format\":1,");assertNull(journal.read());assertFalse(fresh.exists());assertFalse(File(root,"campaign_control_recovery_v1.json").exists())
        fresh.writeText(p.json().toString());File(root,p.stageBasename).writeText("");assertThrows(ControlError::class.java){journal.read()}
        File(root,p.stageBasename).delete();File(root,"campaign_control_v1.db").appendText("changed")
        assertThrows(ControlError::class.java){journal.read()};assertTrue(fresh.exists())
    }
    @Test fun halfWriteAndActualOwnerLossFailWithoutTouchingOriginalFamily() {
        val p=plan();io.cutForTest={if(it=="journal_half_write")throw IOException("partial write")}
        assertThrows(IOException::class.java){journal.commit(p)};io.cutForTest=null
        // TORN-WRITES: the half-written `.new` is an uncommitted write — no plan, removed (it used to end as a Fault).
        assertNull(journal.read());assertFalse(File(root,"campaign_control_recovery_v1.json.new").exists())
        assertEquals("original-preserved-source",File(root,"campaign_control_v1.db").readText())
        assertTrue(File(root,"campaign_owner.lock").renameTo(File(root,"displaced-owner.lock")));File(root,"campaign_owner.lock").writeText("")
        assertThrows(IllegalStateException::class.java){journal.commit(p)}
    }
    @Test fun strictParserRejectsDuplicateEscapedKeyUnsupportedFieldsAndInvalidUtf8() {
        for(raw in listOf("{\"x\":1,\"x\":2}","{\"x\":1,\"\\u0078\":2}","{\"x\":01}","{\"x\":1.0}","{\"x\":true,}","{\"x\":1} trailing"))assertThrows(Exception::class.java){ControlRecoveryJson.objectFrom(raw.toByteArray())}
        assertThrows(Exception::class.java){ControlRecoveryJson.objectFrom(byteArrayOf(0xc3.toByte(),0x28))}
        val p=plan();File(root,"campaign_control_recovery_v1.json").writeText(p.json().put("unchecked",true).toString())
        assertThrows(ControlError::class.java){journal.read()}
    }
}
