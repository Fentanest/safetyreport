package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[24,28,29,33,35])
class DatabaseBridgeTest {
    @Test fun symlinkBelowDatabaseRootCannotBypassManagedConnectionScope() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        val elsewhere=File(app.cacheDir,"other.db").apply { writeText("keep") }
        java.nio.file.Files.createSymbolicLink(db.toPath(),elsewhere.toPath())
        try { DatabaseBridge.call(app,"dbResolve",mapOf("path" to db.path));fail() } catch (_: IllegalArgumentException) {}
        assertEquals("keep",elsewhere.readText())
    }
    @Test fun connectionCloseAckPrecedesExchangeAndProtectedFileMutation() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args)
        val a=call("dbConnect",mapOf("path" to db.path)) as String
        val write=call("dbWrite",mapOf("token" to a)) as String
        try { call("dbRelease",mapOf("token" to a));fail() } catch (_: IllegalStateException) {}
        call("dbRelease",mapOf("token" to write))
        val drain=call("dbDrain",mapOf("path" to db.path)) as String
        try { call("dbExchange",mapOf("token" to drain));fail() } catch (_: DatabaseCoordinator.Busy) {}
        call("dbRelease",mapOf("token" to a))
        val exchange=call("dbExchange",mapOf("token" to drain)) as String
        assertEquals(db.canonicalPath,call("dbValidateFile",mapOf("path" to db.path,"token" to exchange)))
        try { call("dbValidateFile",mapOf("path" to db.path));fail() } catch (_: Exception) {}
        try { call("dbValidateFile",mapOf("path" to File(db.parentFile,"community.db").path,"token" to exchange));fail() } catch (_: IllegalArgumentException) {}
        call("dbRelease",mapOf("token" to exchange));call("dbRelease",mapOf("token" to drain))
    }
}
