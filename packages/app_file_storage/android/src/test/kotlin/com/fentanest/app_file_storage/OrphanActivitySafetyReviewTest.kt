package com.fentanest.app_file_storage

import android.app.Application
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[35])
class OrphanActivitySafetyReviewTest {
    @Suppress("UNCHECKED_CAST")
    @Test fun anActivityCanProtectASeparateSqliteHandleSoItIsNotAProofOfClosure() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
        DatabaseBridge.attach("old-activity")
        val guard=call("old-activity","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String
        val write=call("old-activity","dbWrite",mapOf("token" to guard)) as String
        val seed=SQLiteDatabase.openOrCreateDatabase(db,null)
        seed.execSQL("CREATE TABLE IF NOT EXISTS t(v INTEGER)");seed.close()
        val secondary=SQLiteDatabase.openDatabase(db.path,null,SQLiteDatabase.OPEN_READONLY)
        secondary.rawQuery("SELECT COUNT(*) FROM t",null).use { assertTrue(it.moveToFirst()) }
        try {
            DatabaseBridge.detach("old-activity")
            val row=(call("new","dbDetachedOwners",mapOf("path" to db.path)) as List<Map<String,Any>>).single()
            assertTrue(secondary.isOpen)
            assertEquals(emptyList<Int>(),row["handles"])
            assertEquals("activity lease may cover PlateGroupSql's independent SQLite worker",false,row["provable"])
        } finally {
            secondary.close();call("old-activity","dbRelease",mapOf("token" to write));call("old-activity","dbRelease",mapOf("token" to guard))
        }
    }
    @Test fun exchangeMustStayClosedUntilTheActivitysSecondarySqliteActuallyCloses() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
        DatabaseBridge.attach("old-secondary")
        val guard=call("old-secondary","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String
        val write=call("old-secondary","dbWrite",mapOf("token" to guard)) as String
        val seed=SQLiteDatabase.openOrCreateDatabase(db,null)
        seed.execSQL("CREATE TABLE IF NOT EXISTS t(v INTEGER)");seed.close()
        val secondary=SQLiteDatabase.openDatabase(db.path,null,SQLiteDatabase.OPEN_READONLY)
        secondary.rawQuery("SELECT COUNT(*) FROM t",null).use { assertTrue(it.moveToFirst()) }
        var drain:String?=null;var exchange:String?=null
        try {
            DatabaseBridge.detach("old-secondary")
            // The owner's main sqflite helper has no handles to close; this activity covers a different worker.
            try {call("new","dbReleaseDetached",mapOf("owner" to "old-secondary","path" to db.path))} catch (_:IllegalStateException) {}
            assertTrue(secondary.isOpen)
            drain=call("new","dbDrain",mapOf("path" to db.path)) as String
            try {
                exchange=call("new","dbExchange",mapOf("token" to drain)) as String
                assertEquals(db.canonicalPath,call("new","dbValidateFile",mapOf("path" to db.path,"token" to exchange)))
                fail("file exchange was authorized before the activity worker's actual SQLite close ACK")
            } catch (_:DatabaseCoordinator.Busy) {}
        } finally {
            if(exchange!=null)call("new","dbRelease",mapOf("token" to exchange))
            if(drain!=null)call("new","dbRelease",mapOf("token" to drain))
            secondary.close();call("old-secondary","dbRelease",mapOf("token" to write));call("old-secondary","dbRelease",mapOf("token" to guard))
        }
    }
}
