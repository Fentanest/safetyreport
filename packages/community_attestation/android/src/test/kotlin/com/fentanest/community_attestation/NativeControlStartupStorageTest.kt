package com.fentanest.community_attestation

import android.content.Context
import android.content.ContextWrapper
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.os.Build
import com.fentanest.app_file_storage.NativeFileLocks
import com.fentanest.app_file_storage.NativeStorage
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import org.robolectric.shadows.ShadowApplication
import java.io.File
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[24,28,29,33,35],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeControlStartupStorageTest {
    @Before fun setup(){installStorageHostIo();ShadowApplication.setProcessName(RuntimeEnvironment.getApplication().packageName);reset()}
    private fun reset() {
        for(name in listOf("instance","owner","failed")) {
            val field=CampaignControl::class.java.getDeclaredField(name).apply{isAccessible=true}
            if(name=="instance")(field.get(null) as? CampaignLedger)?.db?.close()
            if(name=="owner") {
                val owner=field.get(null)
                if(owner!=null) {
                    val d=owner.javaClass.getDeclaredField("descriptor").apply{isAccessible=true}.get(owner) as NativeFileLocks.Handle
                    d.close() // fixture-only process death; product owner has no release API
                }
            }
            field.set(null,null)
        }
        CampaignControl.afterOpenForTest=null;CampaignControl.closeForTest=null
    }
    @After fun cleanup(){reset();clearStorageHostIo()}
    private fun supported():Boolean=Build.VERSION.SDK_INT>=28
    @Test fun unsupportedProcessHasNoDirectoryLockOrSqliteAccess() {
        val app=RuntimeEnvironment.getApplication();var touched=0
        val spy=object:ContextWrapper(app) {
            override fun getApplicationContext():Context=this
            override fun getNoBackupFilesDir():File {touched++;throw AssertionError("unexpected IO")}
        }
        ShadowApplication.setProcessName("other-process")
        val error=assertThrows(ControlError::class.java){CampaignControl.get(spy)}
        assertEquals("UnsupportedProcess",error.code);assertEquals(0,touched)
    }
    @Test fun unknownOwnerCannotCreateFreshDatabase() {
        if(!supported())return
        val app=RuntimeEnvironment.getApplication();val db=File(app.noBackupFilesDir,"campaign_control_v1.db")
        NativeFileLocks.acquire(db.parentFile!!,"campaign_owner.lock").use {
            assertThrows(ControlError::class.java){CampaignControl.get(app)}
            assertFalse(db.exists())
        }
    }
    @Test fun interruptedManifestRemainsPreservedFaultBeforeAnySqliteOpen() {
        if(!supported())return
        val app=RuntimeEnvironment.getApplication();val db=File(app.noBackupFilesDir,"campaign_control_v1.db")
        db.writeText("preserve corrupt main");File(db.path+"-wal").writeText("preserve WAL")
        NativeFileLocks.acquire(db.parentFile!!,"campaign_owner.lock").use {lock ->
            val q=NativeStorage.quarantineFiles(app,db.path);var stopped=false
            NativeStorage.withIoFaultForTest({point,_->if(point=="quarantine_prepared"){stopped=true;throw IOException("halt")}}) {assertThrows(Exception::class.java){q.quarantineForOwner(lock.stateProof())}}
            assertTrue(stopped)
        }
        var opens=0;CampaignControl.afterOpenForTest={opens++}
        val before=db.parentFile!!.listFiles()!!.filter {it.isFile}.associate {it.name to it.readBytes().toList()}
        val error=assertThrows(ControlError::class.java){CampaignControl.get(app)}
        assertEquals("Fault",error.code);assertEquals(0,opens)
        assertEquals(before,db.parentFile!!.listFiles()!!.filter {it.isFile}.associate {it.name to it.readBytes().toList()})
        assertEquals("preserve corrupt main",db.readText());assertEquals("preserve WAL",File(db.path+"-wal").readText())
    }
    @Test fun closeFailureBlocksQuarantineAndSecondOpen() {
        if(!supported())return
        val app=RuntimeEnvironment.getApplication();val db=File(app.noBackupFilesDir,"campaign_control_v1.db")
        SQLiteDatabase.openOrCreateDatabase(db,null).use {connection ->CampaignLedger(connection,uuid(),{1000L},{1000L});connection.execSQL("CREATE TABLE keep(v TEXT)");connection.execSQL("INSERT INTO keep VALUES('original')")}
        val bytes=db.readBytes();var opens=0;var opened:SQLiteDatabase?=null
        CampaignControl.afterOpenForTest={opened=it;opens++;throw SQLiteDatabaseCorruptException("injected after open")}
        CampaignControl.closeForTest={opened=it;throw IOException("no close ACK")}
        try {
            assertThrows(ControlError::class.java){CampaignControl.get(app)}
            assertEquals(0,opens);assertArrayEquals(bytes,db.readBytes())
            assertFalse(db.parentFile!!.listFiles()!!.any{it.name.contains(".quarantine-")})
            assertThrows(ControlError::class.java){CampaignControl.get(app)};assertEquals(0,opens)
        }finally{opened?.close()}
    }    @Test fun corruptOrUnsupportedExistingControlNeverBecomesAnUncheckedFreshLedger() {
        if(!supported())return
        val app=RuntimeEnvironment.getApplication();val path=File(app.noBackupFilesDir,"campaign_control_v1.db")
        for(kind in listOf("not_sqlite","bad_json","future_schema","missing_control")) {
            reset();path.parentFile!!.listFiles()!!.filter {it.name.startsWith(path.name)}.forEach {it.delete()}
            if(kind=="not_sqlite")path.writeText("synthetic-corrupt-control")
            else SQLiteDatabase.openOrCreateDatabase(path,null).use {connection ->
                if(kind=="missing_control")connection.execSQL("CREATE TABLE unrelated(value INTEGER)")
                else {
                    CampaignLedger(connection,uuid(),{1000L},{1000L})
                    val body=if(kind=="bad_json")"{invalid-json" else obj("schemaVersion" to 999,"ledgerEpoch" to uuid(),"resetState" to "Ready").toString()
                    connection.execSQL("UPDATE control SET body=? WHERE id='1'",arrayOf(body))
                }
            }
            val bytes=path.readBytes();var opens=0;CampaignControl.afterOpenForTest={opens++}
            repeat(2) {assertEquals("Fault",assertThrows(ControlError::class.java){CampaignControl.get(app)}.code)}
            assertEquals(0,opens);assertArrayEquals(bytes,path.readBytes());assertFalse(path.parentFile!!.listFiles()!!.any {it.name.contains(".corrupt.") || it.name.contains(".quarantine-")})
        }
    }

}
