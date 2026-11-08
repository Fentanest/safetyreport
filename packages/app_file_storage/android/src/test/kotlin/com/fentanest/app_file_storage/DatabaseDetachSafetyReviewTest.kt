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
class DatabaseDetachSafetyReviewTest {
    @Test fun detachMustNotGrantExchangeBeforeSqliteCloseAck() {
        val app=RuntimeEnvironment.getApplication()
        val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
        val conn=call("old","dbConnect",mapOf("path" to db.path)) as String
        val write=call("old","dbWrite",mapOf("token" to conn)) as String
        val sqlite=SQLiteDatabase.openOrCreateDatabase(db,null)
        sqlite.execSQL("CREATE TABLE t(v INTEGER)")
        sqlite.beginTransaction()
        sqlite.execSQL("INSERT INTO t VALUES(41)")
        var drain:String?=null;var exchange:String?=null
        try {
            assertEquals(2,DatabaseBridge.detach("old"))
            assertTrue(sqlite.isOpen)
            assertTrue(sqlite.inTransaction())
            drain=call("new","dbDrain",mapOf("path" to db.path)) as String
            try {
                exchange=call("new","dbExchange",mapOf("token" to drain)) as String
                assertEquals(db.canonicalPath,call("new","dbValidateFile",mapOf("path" to db.path,"token" to exchange)))
                fail("Exchange/file mutation was authorized while old SQLite handle and transaction remain open")
            } catch (_:DatabaseCoordinator.Busy) { /* Required until actual SQL-close ACK */ }
        } finally {
            if(exchange!=null) call("new","dbRelease",mapOf("token" to exchange))
            if(drain!=null) call("new","dbRelease",mapOf("token" to drain))
            sqlite.endTransaction();sqlite.close()
            call("old","dbRelease",mapOf("token" to write));call("old","dbRelease",mapOf("token" to conn))
        }
    }
}
