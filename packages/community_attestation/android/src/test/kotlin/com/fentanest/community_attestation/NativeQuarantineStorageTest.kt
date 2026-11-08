package com.fentanest.community_attestation

import com.fentanest.app_file_storage.NativeStorage
import com.fentanest.app_file_storage.NativeFileLocks
import android.database.sqlite.SQLiteDatabase
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.io.File
import java.io.IOException

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28,29,33,35],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeQuarantineStorageTest {
    @Before fun setup(){installStorageHostIo()}
    @After fun cleanup(){clearStorageHostIo()}
    private val suffixes=listOf("","-wal","-shm","-journal")
    private fun seed():Pair<File,Map<String,ByteArray>> {
        val app=RuntimeEnvironment.getApplication();val source=File(app.cacheDir,"source-${uuid()}.db")
        val writer=SQLiteDatabase.openOrCreateDatabase(source,null)
        val target=File(app.noBackupFilesDir,"campaign_control_v1.db")
        try {
            writer.enableWriteAheadLogging();writer.rawQuery("PRAGMA wal_autocheckpoint=0",null).use{it.moveToFirst()}
            writer.execSQL("CREATE TABLE payload(id INTEGER PRIMARY KEY,v TEXT)")
            writer.execSQL("INSERT INTO payload VALUES(8,'committed WAL row')")
            assertTrue(File(source.path+"-wal").length()>32)
            for(suffix in suffixes)if(File(source.path+suffix).exists())File(source.path+suffix).copyTo(File(target.path+suffix))
        }finally{writer.close()}
        // A journal sibling is also preserved, not interpreted as SQLite data.
        File(target.path+"-journal").writeBytes(byteArrayOf(1,2,3))
        return target to suffixes.associateWith {File(target.path+it).readBytes()}
    }
    @Test fun everyInterruptedFileMoveResumesTheWholeClosedFamilyBeforeFreshOpen() {
        for(stop in suffixes) {
            val (db,before)=seed();val app=RuntimeEnvironment.getApplication()
            NativeFileLocks.acquire(db.parentFile!!,"campaign_owner.lock").use {lock ->
                val files=NativeStorage.quarantineFiles(app,db.path);var fired=false
                NativeStorage.withIoFaultForTest({point,path->
                    if(!fired&&point=="quarantine_moved"&&path.path==db.path+stop){fired=true;throw IOException("move boundary")}
                }) {assertThrows(Exception::class.java){files.quarantineForOwner(lock.stateProof())}}
                assertTrue(fired);files.resumeForOwner(lock.stateProof());files.resumeForOwner(lock.stateProof())
                assertEquals("clean_with_archive",files.inspectBeforeOpen().status)
                for(suffix in suffixes) {
                    assertFalse(File(db.path+suffix).exists())
                    val evidence=db.parentFile!!.listFiles()!!.single{it.name.startsWith(db.name+suffix+".corrupt.")}
                    assertArrayEquals(before[suffix],evidence.readBytes())
                }
                // Reconstitute a separate SQLite family and read the real WAL row.
                val restored=File(app.cacheDir,"restored.db")
                for(suffix in listOf("","-wal","-shm")) {
                    val evidence=db.parentFile!!.listFiles()!!.single{it.name.startsWith(db.name+suffix+".corrupt.")}
                    evidence.copyTo(File(restored.path+suffix),overwrite=true)
                }
                SQLiteDatabase.openDatabase(restored.path,null,SQLiteDatabase.OPEN_READONLY).use {sql ->
                    sql.rawQuery("SELECT id,v FROM payload",null).use {r->assertTrue(r.moveToFirst());assertEquals(8,r.getInt(0));assertEquals("committed WAL row",r.getString(1))}
                }
                restored.delete();File(restored.path+"-wal").delete();File(restored.path+"-shm").delete()
            }
            // Separate fixture operation; never remove evidence in product code.
            db.parentFile!!.listFiles()!!.filter{it.name.startsWith(db.name)}.forEach{it.delete()}
        }
    }
    @Test fun unknownOwnerOrCorruptManifestCannotMoveOrAuthorizeFreshDatabase() {
        val (db,before)=seed();val app=RuntimeEnvironment.getApplication();val lock=NativeFileLocks.acquire(db.parentFile!!,"campaign_owner.lock")
        val proof=lock.stateProof();lock.close();val files=NativeStorage.quarantineFiles(app,db.path)
        assertThrows(Exception::class.java){files.quarantineForOwner(proof)}
        for((suffix,bytes) in before)assertArrayEquals(bytes,File(db.path+suffix).readBytes())
        NativeFileLocks.acquire(db.parentFile!!,"campaign_owner.lock").use {valid ->
            val marker=File(db.path+".quarantine-11111111-1111-4111-8111-111111111111.manifest.json.new").apply{writeText("half")}
            assertThrows(Exception::class.java){files.resumeForOwner(valid.stateProof())}
            assertEquals("half",marker.readText());for((suffix,bytes) in before)assertArrayEquals(bytes,File(db.path+suffix).readBytes())
        }
    }
}
