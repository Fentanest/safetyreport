package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** B단계 (c'): a destroyed engine's leases are released only after its own SQLite helper closed every
 * handle they cover. Native only accepts that for detached owners whose leases are all tied to a handle
 * id (or a handle-less activity guard); live engines are never touched. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[24,35])
class OrphanReclaimBridgeTest {
    private val app=RuntimeEnvironment.getApplication()
    private val db=app.getDatabasePath("standalone_reports.db").also { it.parentFile!!.mkdirs() }
    private val demo=app.getDatabasePath("standalone_reports_demo.db")
    private fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
    @Suppress("UNCHECKED_CAST") private fun detached(path:String=db.path)=call("x","dbDetachedOwners",mapOf("path" to path)) as List<Map<String,Any>>

    @Test fun onlyTheDetachedOwnersProvenLeasesAreReleasedAndExchangeThenWorks() {
        DatabaseBridge.attach("old");DatabaseBridge.attach("live")
        val oldConn=call("old","dbConnect",mapOf("path" to db.path)) as String
        call("old","dbTag",mapOf("token" to oldConn,"sqliteId" to 7))
        call("old","dbWrite",mapOf("token" to oldConn))
        val guard=call("old","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String
        val demoConn=call("old","dbConnect",mapOf("path" to demo.path)) as String
        call("old","dbTag",mapOf("token" to demoConn,"sqliteId" to 8))
        val liveConn=call("live","dbConnect",mapOf("path" to db.path)) as String
        call("live","dbTag",mapOf("token" to liveConn,"sqliteId" to 3))
        assertEquals(emptyList<Any>(),detached())
        try { call("x","dbReleaseDetached",mapOf("owner" to "old","path" to db.path));fail("attached owner must not be released") } catch (_: IllegalStateException) {}
        DatabaseBridge.detach("old")
        val listed=detached().single()
        assertEquals("old",listed["owner"]);assertEquals(listOf(7),listed["handles"]);assertEquals(true,listed["provable"])
        assertEquals(3,call("x","dbReleaseDetached",mapOf("owner" to "old","path" to db.path))) // write, guard, handle connection
        assertEquals(emptyList<Any>(),detached())
        // The live engine's lease and the other family's orphan are untouched.
        call("live","dbCheck",mapOf("token" to liveConn))
        assertEquals(listOf(8),detached(demo.path).single()["handles"])
        try { call("x","dbReleaseDetached",mapOf("owner" to "live","path" to db.path));fail() } catch (_: IllegalStateException) {}
        // Exchange is still refused while the live connection exists, then granted once it closes.
        val d=call("live","dbDrain",mapOf("path" to db.path)) as String
        try { call("live","dbExchange",mapOf("token" to d));fail() } catch (_: DatabaseCoordinator.Busy) {}
        call("live","dbRelease",mapOf("token" to liveConn))
        val ex=call("live","dbExchange",mapOf("token" to d)) as String
        call("live","dbRelease",mapOf("token" to ex));call("live","dbRelease",mapOf("token" to d))
        call("x","dbReleaseDetached",mapOf("owner" to "old","path" to demo.path))
        DatabaseBridge.detach("live")
        assertNotNull(guard)
    }

    @Test fun anOpenInFlightOrAFileExchangeKeepsTheOrphanFailClosed() {
        DatabaseBridge.attach("a");DatabaseBridge.attach("b")
        val untagged=call("a","dbConnect",mapOf("path" to db.path)) as String // died before dbTag
        DatabaseBridge.detach("a")
        assertEquals(false,detached().single()["provable"])
        try { call("x","dbReleaseDetached",mapOf("owner" to "a","path" to db.path));fail() } catch (_: IllegalStateException) {}
        call("a","dbRelease",mapOf("token" to untagged)) // only a real close ACK frees it
        val drain=call("b","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("b","dbExchange",mapOf("token" to drain)) as String
        DatabaseBridge.detach("b") // died mid file replacement: borrowed handles have no own lease
        assertEquals(false,detached().single()["provable"])
        try { call("x","dbReleaseDetached",mapOf("owner" to "b","path" to db.path));fail() } catch (_: IllegalStateException) {}
        call("b","dbRelease",mapOf("token" to exchange));call("b","dbRelease",mapOf("token" to drain))
        assertEquals(emptyList<Any>(),detached())
    }

    @Test fun aTagBelongsToTheEngineThatOpenedTheHandle() {
        DatabaseBridge.attach("c")
        val conn=call("c","dbConnect",mapOf("path" to db.path)) as String
        try { call("other","dbTag",mapOf("token" to conn,"sqliteId" to 1));fail() } catch (_: IllegalStateException) {}
        call("c","dbTag",mapOf("token" to conn,"sqliteId" to 1))
        try { call("c","dbTag",mapOf("token" to conn,"sqliteId" to 2));fail("tag is set once") } catch (_: IllegalStateException) {}
        assertEquals("c",call("c","dbOwner",emptyMap()))
        call("c","dbRelease",mapOf("token" to conn));DatabaseBridge.detach("c")
    }
}
