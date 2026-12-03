package com.fentanest.app_file_storage

import android.app.Application
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit.SECONDS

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

    @Test fun sqliteCloseWaitsForInFlightQueryGuardBeforeReleasingConnection() {
        val app = RuntimeEnvironment.getApplication()
        val db = app.getDatabasePath("standalone_reports.db")
        db.parentFile!!.mkdirs()
        val owner = "engine-close-race"
        fun call(method: String, args: Map<String, Any>) = DatabaseBridge.call(app, method, args, owner)
        fun release(token: String) = call("dbRelease", mapOf("token" to token))

        DatabaseBridge.attach(owner)
        val connection = call("dbConnect", mapOf("path" to db.path)) as String
        val sqlite = SQLiteDatabase.openOrCreateDatabase(db, null)
        val queryFinished = CountDownLatch(1)
        val deliverResult = CountDownLatch(1)
        val worker = Executors.newSingleThreadExecutor()
        val query = worker.submit<Int> {
            val write = call("dbWrite", mapOf("token" to connection)) as String
            try {
                val value = sqlite.rawQuery("SELECT 42", null).use {
                    assertTrue(it.moveToFirst())
                    it.getInt(0)
                }
                queryFinished.countDown()
                check(deliverResult.await(10, SECONDS))
                value
            } finally {
                release(write)
            }
        }
        try {
            assertTrue(queryFinished.await(10, SECONDS))
            sqlite.close()
            val held = DatabaseBridge.holders(owner)
            assertEquals(1, held["write_self"])
            assertEquals(1, held["connection_self"])

            deliverResult.countDown()
            assertEquals(42, query.get(10, SECONDS))
            release(connection)
            release(connection) // Retrying a lost release acknowledgment is idempotent.
            assertThrows(IllegalStateException::class.java) {
                call("dbWrite", mapOf("token" to connection))
            }
            val drain = call("dbDrain", mapOf("path" to db.path)) as String
            try {
                val exchange = call("dbExchange", mapOf("token" to drain)) as String
                release(exchange)
            } finally {
                release(drain)
            }
        } finally {
            deliverResult.countDown()
            worker.shutdown()
            assertTrue(worker.awaitTermination(10, SECONDS))
            if (sqlite.isOpen) sqlite.close()
            release(connection)
            assertEquals(0, DatabaseBridge.detach(owner))
        }
    }
    /** 2026-11-08 fold: the main FlutterEngine was destroyed while its Dart side had the personal DB open.
     * Detach is not a SQLite close ACK (the FFI helper isolate can still hold the handle and a transaction),
     * so its leases stay and exchange stays refused. A new engine still gets a shared connection (the
     * ordinary open path), the Busy diagnostic names the destroyed holder, and the late real close ACK
     * frees exchange again. */
    @Test fun destroyedEngineLeasesKeepExchangeClosedButNotOrdinaryConnections() {
        val app=RuntimeEnvironment.getApplication();val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
        DatabaseBridge.attach("engine-old");DatabaseBridge.attach("engine-new")
        val old=call("engine-old","dbConnect",mapOf("path" to db.path)) as String
        val oldWrite=call("engine-old","dbWrite",mapOf("token" to old)) as String
        assertEquals(2,DatabaseBridge.detach("engine-old"))
        // Exchange (file replacement) stays refused while the destroyed engine's handle may be open.
        val drain=call("engine-new","dbDrain",mapOf("path" to db.path)) as String
        try { call("engine-new","dbExchange",mapOf("token" to drain));fail("no exchange before the real close ACK") } catch (_: DatabaseCoordinator.Busy) {}
        val holders=DatabaseBridge.holders("engine-new")
        assertEquals(1,holders["connection_detached"]);assertEquals(1,holders["write_detached"])
        assertEquals(1,holders["drain_self"])
        call("engine-new","dbRelease",mapOf("token" to drain))
        // The new engine's ordinary open: shared connection + SQL write admission still work.
        val fresh=call("engine-new","dbConnect",mapOf("path" to db.path)) as String
        val write=call("engine-new","dbWrite",mapOf("token" to fresh)) as String
        call("engine-new","dbCheck",mapOf("token" to fresh))
        call("engine-new","dbRelease",mapOf("token" to write));call("engine-new","dbRelease",mapOf("token" to fresh))
        // Late real close ACK of the old handle frees exchange in the same process.
        call("engine-old","dbRelease",mapOf("token" to oldWrite));call("engine-old","dbRelease",mapOf("token" to old))
        val drain2=call("engine-new","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("engine-new","dbExchange",mapOf("token" to drain2)) as String
        call("engine-new","dbRelease",mapOf("token" to exchange));call("engine-new","dbRelease",mapOf("token" to drain2))
        assertEquals(0,DatabaseBridge.detach("engine-new"))
    }

    /** The rebuild destination is its own family: its folder/file/same-run temporaries are writable with
     * that lease, while another run, the personal DB body and files outside `backups/` stay outside it. */
    @Test fun rebuildBackupDestinationFamilyScopesOnlyItsOwnRun() {
        val app=RuntimeEnvironment.getApplication()
        val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        val backups=File(db.parentFile,"backups")
        val dest=File(backups,"pre-rebuild-run-1.db")
        val temporary=File(backups,"pre-rebuild-run-1.db.abc123.tmp")
        val otherRun=File(backups,"pre-rebuild-run-2.db")
        fun call(method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args)
        fun family(path:File)=call("dbResolve",mapOf("path" to path.path)) as Map<*,*>
        assertEquals(dest.path,family(dest)["family"])
        assertEquals(dest.path,family(temporary)["family"])
        assertNotEquals(dest.path,family(otherRun)["family"])
        val drain=call("dbDrain",mapOf("path" to dest.path)) as String
        val exchange=call("dbExchange",mapOf("token" to drain)) as String
        try {
            // The shared `backups/` directory resolves to the live destination lease.
            assertEquals(dest.path,family(backups)["family"])
            assertEquals(backups.canonicalPath,call("dbValidateFile",mapOf("path" to backups.path,"token" to exchange)))
            assertEquals(dest.canonicalPath,call("dbValidateFile",mapOf("path" to dest.path,"token" to exchange)))
            assertEquals(temporary.canonicalPath,call("dbValidateFile",mapOf("path" to temporary.path,"token" to exchange)))
            for(refused in listOf(otherRun,db,File(db.parentFile,"outside.db"),File(backups,"unrelated.db")))
                try { call("dbValidateFile",mapOf("path" to refused.path,"token" to exchange));fail("refused ${refused.name}") }
                catch(_:IllegalArgumentException){}
        } finally {
            call("dbRelease",mapOf("token" to exchange));call("dbRelease",mapOf("token" to drain))
        }
    }

    @Test fun detachedBackupExchangeCanBeReclaimedAfterItsBorrowedHandleCloses() {
        val app = RuntimeEnvironment.getApplication()
        val dest = File(app.getDatabasePath("standalone_reports.db").parentFile, "backups/pre-rebuild-run-reclaim.db")
        val old = "old-backup-engine"
        val next = "new-backup-engine"
        fun call(owner: String, method: String, args: Map<String, Any>) = DatabaseBridge.call(app, method, args, owner)
        fun release(owner: String, token: String) = call(owner, "dbRelease", mapOf("token" to token))
        val path = mapOf("path" to dest.path)
        val host = "aabbccdd"
        DatabaseBridge.attach(old)
        DatabaseBridge.attach(next)
        val drain = call(old, "dbDrain", path) as String
        val exchange = call(old, "dbExchange", mapOf("token" to drain)) as String
        val borrowed = call(old, "dbBorrow", mapOf("token" to exchange, "hostId" to host, "reservation" to 7)) as String
        call(old, "dbTag", mapOf("token" to borrowed, "hostId" to host, "sqliteId" to 5))
        var leaseOwner = old
        var borrowedReleased = false
        try {
            assertEquals(3, DatabaseBridge.detach(old))
            assertThrows(DatabaseCoordinator.Busy::class.java) { call(next, "dbDrain", path) }
            assertNull(call(next, "dbReclaimResult", path))
            val claim = call(next, "dbReclaimClaim", path) as Map<*, *>
            val claimId = claim["claimId"] as String
            try {
                assertEquals(1, (call(next, "dbDetachedOwners", path) as List<*>).size)
                val operation = path + mapOf("claimId" to claimId, "owner" to old)
                assertThrows(IllegalStateException::class.java) { call(next, "dbExchangeAdopt", operation) }
                assertEquals(0, call(next, "dbReclaimFinish", operation + mapOf("hostId" to "eeff0011", "closedIds" to listOf(5))))
                assertThrows(IllegalStateException::class.java) { call(next, "dbExchangeAdopt", operation) }
                assertEquals(1, call(next, "dbReclaimFinish", operation + mapOf("hostId" to host, "closedIds" to listOf(5))))
                borrowedReleased = true
                assertEquals(mapOf("drain" to drain, "exchange" to exchange), call(next, "dbExchangeAdopt", operation))
                leaseOwner = next
            } finally {
                call(next, "dbReclaimDone", mapOf("claimId" to claimId, "released" to 1))
            }
        } finally {
            if (!borrowedReleased) release(old, borrowed)
            release(leaseOwner, exchange)
            release(leaseOwner, drain)
            DatabaseBridge.detach(old)
            assertEquals(0, DatabaseBridge.detach(next))
        }
        DatabaseBridge.attach(next)
        try {
            val fresh = call(next, "dbDrain", path) as String
            try {
                assertTrue((call(old, "dbDetachedOwners", path) as List<*>).isEmpty())
            } finally {
                release(next, fresh)
            }
        } finally {
            assertEquals(0, DatabaseBridge.detach(next))
        }
    }

    @Test fun backupReclaimRejectsUnmanagedAndLinkedPaths() {
        val app = RuntimeEnvironment.getApplication()
        val root = app.getDatabasePath("standalone_reports.db").parentFile!!
        root.mkdirs()
        fun result(path: File) = DatabaseBridge.call(app, "dbReclaimResult", mapOf("path" to path.path))
        assertThrows(IllegalStateException::class.java) { result(File(root, "backups/other.db")) }
        assertThrows(IllegalStateException::class.java) { result(File(root, "other/pre-rebuild-run-1.db")) }
        val outside = File(app.cacheDir, "not-backups").apply { mkdirs() }
        java.nio.file.Files.createSymbolicLink(File(root, "backups").toPath(), outside.toPath())
        assertThrows(IllegalArgumentException::class.java) { result(File(root, "backups/pre-rebuild-run-1.db")) }
        assertTrue(outside.listFiles()!!.isEmpty())
    }

    @Test fun missingValidateTokenIsANamedErrorNotANullPointer() {
        val app=RuntimeEnvironment.getApplication()
        val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        val error=assertThrows(IllegalStateException::class.java) {
            DatabaseBridge.call(app,"dbValidateFile",mapOf("path" to db.path))
        }
        assertEquals("database_lease_missing",error.message)
    }

    @Test fun personalFamilyExchangeKeepsItsOwnScopeAndCannotWriteBackupFiles() {
        val app=RuntimeEnvironment.getApplication()
        val db=app.getDatabasePath("standalone_reports.db");db.parentFile!!.mkdirs()
        val backups=File(db.parentFile,"backups").apply { mkdirs() }
        val destination=File(backups,"pre-rebuild-run-1.db")
        fun call(method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args)
        val connection=call("dbConnect",mapOf("path" to db.path)) as String
        call("dbRelease",mapOf("token" to connection))
        val drain=call("dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("dbExchange",mapOf("token" to drain)) as String
        try {
            assertEquals(db.canonicalPath,call("dbValidateFile",mapOf("path" to db.path,"token" to exchange)))
            for(refused in listOf(destination,backups))
                try { call("dbValidateFile",mapOf("path" to refused.path,"token" to exchange));fail("refused ${refused.name}") }
                catch(_:IllegalArgumentException){}
        } finally {
            call("dbRelease",mapOf("token" to exchange));call("dbRelease",mapOf("token" to drain))
        }
    }
}
