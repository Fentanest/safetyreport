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
class ControlRecoveryProbeTest {
    private lateinit var root:File;private lateinit var owner:CampaignOwnerLock;private lateinit var io:ControlRecoveryIo;private val main get()=File(root,"campaign_control_v1.db")
    @Before fun setup(){installStorageHostIo();root=Files.createTempDirectory("recovery-probe-").toFile();val app=object:ContextWrapper(RuntimeEnvironment.getApplication()){override fun getApplicationContext():Context=this;override fun getNoBackupFilesDir()=root};owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()};io=ControlRecoveryIo(app,root){owner.storageProof().check()}}
    @After fun cleanup(){(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close();root.deleteRecursively();clearStorageHostIo()}
    private fun original(db:SQLiteDatabase):CampaignLedger=CampaignLedger(db,uuid(),{1000L},{1000L})
    @Test fun committedWalLatestTargetIsReadFromTheCopyWithoutCheckpointingOrChangingOriginalBytes() {
        SQLiteDatabase.openOrCreateDatabase(main,null).use {db ->
            assertTrue(db.enableWriteAheadLogging());val ledger=original(db)
            db.rawQuery("PRAGMA wal_checkpoint(TRUNCATE)",null).use {it.moveToFirst();assertEquals(0L,it.getLong(0))}
            val d=uuid();val target=uuid();val c=ledger.v2Read("control","1")!!.put("boundDbUuid",d).put("resetState","InProgress").put("resetTargetUuid",target)
            db.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(c.toString()))
            assertTrue(File(main.path+"-wal").length()>32)
            val before=io.inventory();val found=ControlRecoveryProbe(io).inspect()
            assertEquals(RecoveryProbeKind.HEALTHY,found.kind);assertEquals(target,found.continuity!!.resetTarget);assertEquals(d,found.continuity!!.bound);assertEquals("InProgress",found.continuity!!.resetState);assertEquals(before,io.inventory())
        }
    }
    @Test fun resourceSemanticCorruptionKeepsReadableContinuityWithoutConstructingOrMigratingTheSource() {
        SQLiteDatabase.openOrCreateDatabase(main,null).use {db ->val l=original(db);db.execSQL("INSERT INTO participant VALUES('broken','{invalid')");val expected=l.v2Read("control","1")!!.text("ledgerEpoch");val before=io.inventory();val found=ControlRecoveryProbe(io).inspect();assertEquals(RecoveryProbeKind.CONTROL_ONLY,found.kind);assertEquals(expected,found.continuity!!.ledgerEpoch);assertEquals(before,io.inventory());db.rawQuery("SELECT body FROM participant WHERE id='broken'",null).use {it.moveToFirst();assertEquals("{invalid",it.getString(0))}}
    }
    @Test fun duplicateMissingFutureOrWrongControlIdentityIsNeverReadableContinuity() {
        for(kind in listOf("duplicate","missing","future","other_id")) {
            main.delete();SQLiteDatabase.openOrCreateDatabase(main,null).use {db ->
                db.disableWriteAheadLogging();val l=original(db);val c=l.v2Read("control","1")!!
                when(kind){"duplicate"->db.execSQL("UPDATE control SET body=?",arrayOf(c.toString().dropLast(1)+",\"resetState\":\"Ready\"}"));"missing"->{c.remove("resetState");db.execSQL("UPDATE control SET body=?",arrayOf(c.toString()))};"future"->{c.put("schemaVersion",99);db.execSQL("UPDATE control SET body=?",arrayOf(c.toString()))};else->db.execSQL("UPDATE control SET id='other'")}
            }
            val before=io.inventory();val result=ControlRecoveryProbe(io).inspect();assertEquals(kind,RecoveryProbeKind.FAULT,result.kind);assertNull(result.continuity);assertEquals(before,io.inventory())
        }
    }
    @Test fun emptyShapeIsOnlyARequestForTheActualSourceNeverFirstCreationOrApproval() {
        main.writeText("");val empty=ControlRecoveryProbe(io).inspect();assertEquals(RecoveryProbeKind.NEEDS_SOURCE,empty.kind);assertEquals("zero_bytes",empty.emptyShape);assertNull(empty.continuity)
        main.delete();SQLiteDatabase.openOrCreateDatabase(main,null).use {it.disableWriteAheadLogging();it.execSQL("DROP TABLE IF EXISTS android_metadata")}
        val catalog=ControlRecoveryProbe(io).inspect();assertEquals(RecoveryProbeKind.NEEDS_SOURCE,catalog.kind);assertEquals("literal_catalog_tables_zero",catalog.emptyShape)
    }
    @Test fun actualCopyOrCloseFailureCannotBecomeAValidSnapshotOrTouchTheSource() {
        SQLiteDatabase.openOrCreateDatabase(main,null).use {it.disableWriteAheadLogging();original(it)}
        val before=io.inventory();io.cutForTest={if(it=="probe_after_copy")throw IOException("copy acknowledgment failed")}
        assertEquals(RecoveryProbeKind.FAULT,ControlRecoveryProbe(io).inspect().kind);io.cutForTest=null;assertEquals(before,io.inventory())
        val probe=ControlRecoveryProbe(io);var held:SQLiteDatabase?=null;probe.closeForTest={held=it;throw IOException("close acknowledgment failed")}
        try {assertThrows(Exception::class.java){probe.inspect()};assertEquals(before,io.inventory())}finally {held?.close()}
    }
}
