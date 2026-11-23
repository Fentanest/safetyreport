package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import com.fentanest.app_file_storage.NativeFileLocks
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.nio.file.Files

/** P3-8: storage reads distinguish IO failures from typed/programming errors.
 * Fail-first: malformed journal currently yields a storage_io fault reply. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class ControlRecoveryCatchTest {
    private class World:AutoCloseable {
        val base=RuntimeEnvironment.getApplication();val root=Files.createTempDirectory("native-recovery-catch-").toFile()
        val app=object:ContextWrapper(base) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir()=root
            override fun getFilesDir()=File(root,"files").also {it.mkdirs()}
            override fun getDatabasePath(name:String)=File(root,"databases/$name")
            override fun getSharedPreferences(name:String,mode:Int)=base.getSharedPreferences("crc-$name",mode)
        }
        val owner:CampaignOwnerLock;val io:ControlRecoveryIo
        init {
            installStorageHostIo();owner=CampaignOwnerLock(File(root,"campaign_owner.lock")){Files.readAttributes(it.toPath(),java.nio.file.attribute.BasicFileAttributes::class.java).fileKey().toString()}
            io=ControlRecoveryIo(app,root){owner.storageProof().check()}
        }
        fun observe():JSONObject {
            val session=NativeCompletionSession.engine()
            try {
                val coordinator=ControlRecoveryCoordinator(app,owner) {null}
                return coordinator.call(session,ControlRecoveryRequest(RecoveryAction.OBSERVE,obj("protocol" to 2)))
            } finally {session.serial.shutdownNow()}
        }
        override fun close(){
            try {(owner.javaClass.getDeclaredField("descriptor").apply {isAccessible=true}.get(owner) as NativeFileLocks.Handle).close()}catch(_:Exception){}
            root.deleteRecursively();clearStorageHostIo()
        }
    }

    @Test fun storageMappingKeepsCausesApart() {
        assertEquals(RecoveryReason.STORAGE_IO,mapStorageFailure(java.io.IOException("cut"),RecoveryReason.STORAGE_IO,mapControlError=false))
        assertEquals(RecoveryReason.LIVE_FAULT,mapStorageFailure(android.database.SQLException("db"),RecoveryReason.LIVE_FAULT,mapControlError=true))
        assertEquals(RecoveryReason.LIVE_FAULT,mapStorageFailure(java.sql.SQLException("sql"),RecoveryReason.LIVE_FAULT,mapControlError=false))
        try {mapStorageFailure(ControlError("Fault"),RecoveryReason.STORAGE_IO,mapControlError=false);fail("ControlError must propagate on the storage path")}catch(e:ControlError){assertEquals("Fault",e.code)}
        try {mapStorageFailure(ControlError("Fault"),RecoveryReason.LIVE_FAULT,mapControlError=true)}catch(_:ControlError){fail("live corrupt signal must map, not throw")}
        try {mapStorageFailure(IllegalArgumentException("bug"),RecoveryReason.STORAGE_IO,mapControlError=false);fail("bugs must not be storage_io")}catch(_:IllegalArgumentException){}
        try {mapStorageFailure(IllegalArgumentException("bug"),RecoveryReason.LIVE_FAULT,mapControlError=true);fail("bugs must not be live_fault")}catch(_:IllegalArgumentException){}
        try {mapStorageFailure(org.json.JSONException("bug"),RecoveryReason.STORAGE_IO,mapControlError=false);fail("bugs must not be storage_io")}catch(_:org.json.JSONException){}
    }
    @Test fun malformedJournalPropagatesTypedErrorInsteadOfStorageIo() {
        World().use {w ->
            File(w.root,"campaign_control_recovery_v1.json").writeText("not json{{{")
            try {w.observe();fail("expected ControlError, not a storage_io fault reply")}
            catch(e:ControlError){assertEquals("Fault",e.code)}
        }
    }
    @Test fun liveCorruptLedgerReportsLiveFaultInsteadOfThrowing() {
        World().use {w ->
            val db=SQLiteDatabase.openOrCreateDatabase(File(w.root,"campaign_control_v1.db"),null)
            try {
                val ledger=CampaignLedger(db,uuid(),{1000L},{1000L})
                val c=ledger.v2Read("control","1")!!
                ledger.v2Transaction {ledger.v2Write("control","1",c.put("schemaVersion",999))}
                val session=NativeCompletionSession.engine()
                try {
                    val coordinator=ControlRecoveryCoordinator(w.app,w.owner) {ledger}
                    val reply=coordinator.call(session,ControlRecoveryRequest(RecoveryAction.OBSERVE,obj("protocol" to 2)))
                    assertEquals("live_fault",reply.text("reason"))
                } finally {session.serial.shutdownNow()}
            } finally {db.close()}
        }
    }
    @Test fun unreadableJournalNamespaceIsNotLabeledStorageIo() {
        World().use {w ->
            File(w.root,"campaign_control_recovery_v1.json").mkdir()
            try {w.observe();fail("expected an error, never a storage_io fault reply")}
            catch(e:ControlError){/* typed journal fault propagates instead of storage_io */}
        }
    }
}
