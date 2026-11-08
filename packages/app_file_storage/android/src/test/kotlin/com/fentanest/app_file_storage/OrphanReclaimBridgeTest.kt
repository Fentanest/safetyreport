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
        val txn=call("old","dbWrite",mapOf("token" to oldConn)) as String
        call("old","dbTag",mapOf("token" to txn,"role" to "txn"))
        val cursorGuard=call("old","dbWrite",mapOf("token" to oldConn)) as String
        call("old","dbTag",mapOf("token" to cursorGuard,"role" to "cursor","sqliteId" to 7,"cursorId" to 3))
        val demoConn=call("old","dbConnect",mapOf("path" to demo.path)) as String
        call("old","dbTag",mapOf("token" to demoConn,"sqliteId" to 8))
        val liveConn=call("live","dbConnect",mapOf("path" to db.path)) as String
        call("live","dbTag",mapOf("token" to liveConn,"sqliteId" to 3))
        assertEquals(emptyList<Any>(),detached())
        try { call("x","dbReleaseDetached",mapOf("owner" to "old","path" to db.path));fail("attached owner must not be released") } catch (_: IllegalStateException) {}
        DatabaseBridge.detach("old")
        val listed=detached().single()
        assertEquals("old",listed["owner"]);assertEquals(listOf(7),listed["handles"]);assertEquals(true,listed["provable"])
        assertEquals(listOf(mapOf("handle" to 7,"cursor" to 3)),listed["cursors"]);assertEquals(0,listed["activity"])
        assertEquals(3,call("x","dbReleaseDetached",mapOf("owner" to "old","path" to db.path))) // txn, cursor, handle connection
        assertEquals(0,call("x","dbReleaseDetached",mapOf("owner" to "old","path" to db.path))) // a second reclaim releases nothing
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
    }

    @Test fun anActivityGuardOrAnUnexplainedWriteKeepsTheOrphanFailClosed() {
        DatabaseBridge.attach("act");DatabaseBridge.attach("stmt")
        val handle=call("act","dbConnect",mapOf("path" to db.path)) as String
        call("act","dbTag",mapOf("token" to handle,"sqliteId" to 1))
        val guard=call("act","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String // may cover a raw worker
        val guardWrite=call("act","dbWrite",mapOf("token" to guard)) as String
        call("act","dbTag",mapOf("token" to guardWrite,"role" to "activity"))
        DatabaseBridge.detach("act")
        val row=detached().single()
        assertEquals(false,row["provable"]);assertEquals(2,row["activity"])
        try { call("x","dbReleaseDetached",mapOf("owner" to "act","path" to db.path));fail() } catch (_: IllegalStateException) {}
        call("act","dbRelease",mapOf("token" to guardWrite));call("act","dbRelease",mapOf("token" to guard));call("act","dbRelease",mapOf("token" to handle))
        // A write guard whose purpose never reached native (e.g. a cursor whose id was not tagged yet).
        val conn=call("stmt","dbConnect",mapOf("path" to db.path)) as String
        call("stmt","dbTag",mapOf("token" to conn,"sqliteId" to 2))
        val w=call("stmt","dbWrite",mapOf("token" to conn)) as String
        DatabaseBridge.detach("stmt")
        assertEquals(false,detached().single()["provable"])
        try { call("x","dbReleaseDetached",mapOf("owner" to "stmt","path" to db.path));fail() } catch (_: IllegalStateException) {}
        call("stmt","dbRelease",mapOf("token" to w));call("stmt","dbRelease",mapOf("token" to conn))
        assertEquals(emptyList<Any>(),detached())
    }

    @Test fun oneReclaimPerFamilyAcrossEnginesAndAClaimDiesWithItsEngine() {
        DatabaseBridge.attach("e1");DatabaseBridge.attach("e2")
        val c1=call("e1","dbReclaimClaim",mapOf("path" to db.path)) as String
        try { call("e2","dbReclaimClaim",mapOf("path" to db.path));fail("one reclaim per family") } catch (_: DatabaseCoordinator.Busy) {}
        val other=call("e2","dbReclaimClaim",mapOf("path" to demo.path)) as String // another family is independent
        call("e1","dbReclaimDone",mapOf("token" to c1))
        val c2=call("e2","dbReclaimClaim",mapOf("path" to db.path)) as String
        DatabaseBridge.detach("e2") // engine gone mid-reclaim: its claims go too (they are not leases)
        call("e1","dbReclaimDone",mapOf("token" to (call("e1","dbReclaimClaim",mapOf("path" to db.path)) as String)))
        call("e1","dbReclaimDone",mapOf("token" to (call("e1","dbReclaimClaim",mapOf("path" to demo.path)) as String)))
        assertNotEquals(c2,other)
        DatabaseBridge.detach("e1")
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
