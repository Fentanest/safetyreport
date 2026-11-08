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
    /** 2026-11-08 fold: back on the first screen destroyed the main FlutterEngine while its Dart side
     * still had the personal DB open. The new engine in the same process then waited on that dead engine's
     * connection lease forever (every open needs the exchange lease) until the process was killed. */
    @Test fun destroyedEngineLeasesDoNotBlockTheNextEngineInTheSameProcess() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
        // Old main engine: open connection + an in-flight write, then the engine is destroyed (no Dart dbRelease).
        val old=call("engine-old","dbConnect",mapOf("path" to db.path)) as String
        call("engine-old","dbWrite",mapOf("token" to old))
        // Before detach the new engine's open (drain -> exchange) is refused: this was the stuck state.
        val first=call("engine-new","dbDrain",mapOf("path" to db.path)) as String
        try { call("engine-new","dbExchange",mapOf("token" to first));fail("dead engine lease must block until detach") } catch (_: DatabaseCoordinator.Busy) {}
        call("engine-new","dbRelease",mapOf("token" to first))
        assertEquals(2,DatabaseBridge.detach("engine-old"))
        // After detach the same process recovers without a restart.
        val drain=call("engine-new","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("engine-new","dbExchange",mapOf("token" to drain)) as String
        call("engine-new","dbRelease",mapOf("token" to exchange));call("engine-new","dbRelease",mapOf("token" to drain))
        val again=call("engine-new","dbConnect",mapOf("path" to db.path)) as String
        call("engine-new","dbRelease",mapOf("token" to again))
        // Detaching an engine never touches another live engine's lease.
        val live=call("engine-new","dbConnect",mapOf("path" to db.path)) as String
        assertEquals(0,DatabaseBridge.detach("engine-gone"))
        call("engine-new","dbCheck",mapOf("token" to live))
        call("engine-new","dbRelease",mapOf("token" to live))
    }
}
