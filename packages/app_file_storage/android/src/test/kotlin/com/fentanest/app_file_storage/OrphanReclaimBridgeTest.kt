package com.fentanest.app_file_storage

import android.app.Application
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** B2-1: a destroyed engine's leases come back only for the SQLite handles a helper receipt proves closed
 * (that connection and the writes taken on it). Activity guards, opens in flight and drain/exchange stay held.
 * One reclaim per family across engines; a claimant that dies hands over the same operation id. */
@RunWith(RobolectricTestRunner::class)
@Config(manifest=Config.NONE,application=Application::class,sdk=[24,35])
class OrphanReclaimBridgeTest {
    private val app=RuntimeEnvironment.getApplication()
    private val db=app.getDatabasePath("standalone_reports.db").also { it.parentFile!!.mkdirs() }
    private val demo=app.getDatabasePath("standalone_reports_demo.db")
    private val h1="0123456789abcdef0123456789abcdef"
    private val h2="fedcba9876543210fedcba9876543210"
    private fun call(owner:String,method:String,args:Map<String,Any>)=DatabaseBridge.call(app,method,args,owner)
    @Suppress("UNCHECKED_CAST") private fun detached(path:String=db.path)=call("x","dbDetachedOwners",mapOf("path" to path)) as List<Map<String,Any>>
    @Suppress("UNCHECKED_CAST") private fun claim(owner:String,path:String=db.path)=call(owner,"dbReclaimClaim",mapOf("path" to path)) as Map<String,Any>
    private fun finish(claimant:String,claimId:Any,target:String,host:String,ids:List<Int>,path:String=db.path)=
        call(claimant,"dbReclaimFinish",mapOf("claimId" to claimId,"owner" to target,"path" to path,"hostId" to host,"closedIds" to ids)) as Int
    private fun handle(owner:String,id:Int,host:String=h1,path:String=db.path):String =
        (call(owner,"dbConnect",mapOf("path" to path)) as String).also { call(owner,"dbTag",mapOf("token" to it,"hostId" to host,"sqliteId" to id)) }

    @Test fun onlyTheReceiptsProvenHandlesComeBackAndTheActivityGuardKeepsExchangeClosed() {
        DatabaseBridge.attach("old");DatabaseBridge.attach("live");DatabaseBridge.attach("me")
        val writer=handle("old",7)
        val txn=call("old","dbWrite",mapOf("token" to writer)) as String
        call("old","dbTag",mapOf("token" to txn,"role" to "txn"))
        call("old","dbWrite",mapOf("token" to writer)) // a guard whose purpose never reached native (still under the handle)
        val guard=call("old","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String // may cover a raw worker
        val guardWrite=call("old","dbWrite",mapOf("token" to guard)) as String
        val otherFamily=handle("old",8,path=demo.path)
        val live=handle("live",3)
        DatabaseBridge.detach("old")
        val row=detached().single()
        assertEquals(listOf(mapOf("host" to h1,"id" to 7)),row["handles"]);assertEquals(false,row["provable"])
        @Suppress("UNCHECKED_CAST") val remaining=row["remaining"] as Map<String,Any>
        assertEquals(2,remaining["activity"])
        val c=claim("me")
        assertEquals(0,finish("me",c["claimId"]!!,"old",h2,listOf(7))) // another helper's receipt proves nothing here
        assertEquals(3,finish("me",c["claimId"]!!,"old",h1,listOf(7))) // the handle + its two writes
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!,"released" to 3))
        @Suppress("UNCHECKED_CAST") val after=detached().single()
        assertEquals(emptyList<Any>(),after["handles"])
        // The activity guard still holds: no file exchange until its own worker really closes.
        call("live","dbRelease",mapOf("token" to live))
        val d=call("me","dbDrain",mapOf("path" to db.path)) as String
        try { call("me","dbExchange",mapOf("token" to d));fail("activity still protects a possible raw worker") } catch (_: DatabaseCoordinator.Busy) {}
        call("old","dbRelease",mapOf("token" to guardWrite));call("old","dbRelease",mapOf("token" to guard)) // late real close
        val ex=call("me","dbExchange",mapOf("token" to d)) as String
        call("me","dbRelease",mapOf("token" to ex));call("me","dbRelease",mapOf("token" to d))
        // The other family's orphan was never touched by this family's receipt.
        assertEquals(listOf(mapOf("host" to h1,"id" to 8)),detached(demo.path).single()["handles"])
        val c2=claim("me",demo.path);finish("me",c2["claimId"]!!,"old",h1,listOf(8),demo.path);call("me","dbReclaimDone",mapOf("claimId" to c2["claimId"]!!))
        assertNotNull(otherFamily)
        DatabaseBridge.detach("live");DatabaseBridge.detach("me")
    }

    @Test fun oneClaimPerFamilyAcrossEnginesAndADeadClaimantHandsOverTheSameOperation() {
        DatabaseBridge.attach("e1");DatabaseBridge.attach("e2");DatabaseBridge.attach("gone")
        val first=claim("e1")
        try { claim("e2");fail("one reclaim per family") } catch (_: DatabaseCoordinator.Busy) {}
        val other=claim("e2",demo.path) // another family is independent
        call("e2","dbReclaimDone",mapOf("claimId" to other["claimId"]!!))
        call("e1","dbReclaimDone",mapOf("claimId" to first["claimId"]!!,"released" to 2))
        @Suppress("UNCHECKED_CAST") val result=call("e2","dbReclaimResult",mapOf("path" to db.path)) as Map<String,Any>
        assertEquals(first["operationId"],result["operationId"]);assertEquals(2,result["released"])
        // A waiter that only took the claim to end it (ran nothing) keeps that result for later waiters.
        val waiter=claim("e2");call("e2","dbReclaimDone",mapOf("claimId" to waiter["claimId"]!!,"released" to -1))
        @Suppress("UNCHECKED_CAST") val kept=call("e2","dbReclaimResult",mapOf("path" to db.path)) as Map<String,Any>
        assertEquals(first["operationId"],kept["operationId"]);assertEquals(2,kept["released"])
        assertEquals(1,kept["revision"]);assertEquals(2,kept["releasedTotal"])
        // A later empty run raises the revision but never lowers the running total.
        val empty=claim("e2");call("e2","dbReclaimDone",mapOf("claimId" to empty["claimId"]!!,"released" to 0))
        @Suppress("UNCHECKED_CAST") val later=call("e2","dbReclaimResult",mapOf("path" to db.path)) as Map<String,Any>
        assertEquals(2,later["revision"]);assertEquals(0,later["released"]);assertEquals(2,later["releasedTotal"])
        // The claimant engine dies mid-reclaim: the claim is taken over with the same operation id; the old claim id is stale.
        val dying=claim("gone")
        DatabaseBridge.attach("gone") // still alive: no takeover
        try { claim("e1");fail() } catch (_: DatabaseCoordinator.Busy) {}
        DatabaseBridge.detach("gone")
        val taken=claim("e1")
        assertEquals(dying["operationId"],taken["operationId"]);assertEquals(true,taken["takeover"])
        try { finish("gone",dying["claimId"]!!,"nobody",h1,listOf(1));fail("stale claim") } catch (_: IllegalStateException) {}
        call("e1","dbReclaimDone",mapOf("claimId" to taken["claimId"]!!))
        assertNotEquals(first["operationId"],claim("e1")["operationId"]) // a fresh claim gets a fresh operation
        DatabaseBridge.detach("e1");DatabaseBridge.detach("e2")
    }

    @Test fun liveOwnersOpensInFlightAndExchangesAreNeverReleasedByAReceipt() {
        DatabaseBridge.attach("live2");DatabaseBridge.attach("inflight");DatabaseBridge.attach("ex");DatabaseBridge.attach("me")
        val live=handle("live2",1)
        val c=claim("me")
        try { finish("me",c["claimId"]!!,"live2",h1,listOf(1));fail("live owner") } catch (_: IllegalStateException) {}
        val untagged=call("inflight","dbConnect",mapOf("path" to db.path)) as String // died before dbTag
        DatabaseBridge.detach("inflight")
        assertEquals(0,finish("me",c["claimId"]!!,"inflight",h1,listOf(1,2,3)))
        @Suppress("UNCHECKED_CAST") val r=(detached().single()["remaining"] as Map<String,Any>)
        assertEquals(1,r["open_in_flight"])
        call("inflight","dbRelease",mapOf("token" to untagged))
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        call("live2","dbRelease",mapOf("token" to live))
        val d=call("ex","dbDrain",mapOf("path" to db.path)) as String
        val e=call("ex","dbExchange",mapOf("token" to d)) as String
        DatabaseBridge.detach("ex")
        val c3=claim("me")
        assertEquals(0,finish("me",c3["claimId"]!!,"ex",h1,listOf(1)))
        call("me","dbReclaimDone",mapOf("claimId" to c3["claimId"]!!))
        call("ex","dbRelease",mapOf("token" to e));call("ex","dbRelease",mapOf("token" to d))
        assertEquals(emptyList<Any>(),detached())
        DatabaseBridge.detach("live2");DatabaseBridge.detach("me")
    }

    /** B2-2: a managed raw worker's guard comes back only when its helper reports that worker closed/exited/
     * cancelled; a plain (unmanaged) activity guard and other hosts' workers stay held. */
    @Test fun aManagedRawWorkersGuardComesBackOnlyOnItsHelpersWorkerReceipt() {
        DatabaseBridge.attach("rw");DatabaseBridge.attach("me")
        val worker=call("rw","dbConnect",mapOf("path" to db.path,"role" to "activity","hostId" to h1,"workerId" to 5)) as String
        val workerWrite=call("rw","dbWrite",mapOf("token" to worker)) as String
        call("rw","dbTag",mapOf("token" to workerWrite,"role" to "activity"))
        val plain=call("rw","dbConnect",mapOf("path" to db.path,"role" to "activity")) as String // unmanaged guard
        DatabaseBridge.detach("rw")
        val row=detached().single()
        assertEquals(listOf(mapOf("host" to h1,"id" to 5)),row["workers"]);assertEquals(false,row["provable"])
        @Suppress("UNCHECKED_CAST") assertEquals(1,(row["remaining"] as Map<String,Any>)["activity"])
        val c=claim("me")
        fun fin(host:String,workers:List<Int>)=call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "rw","path" to db.path,
            "hostId" to host,"closedIds" to emptyList<Int>(),"closedWorkers" to workers)) as Int
        assertEquals(0,fin(h2,listOf(5)))  // another helper cannot prove this worker
        assertEquals(0,fin(h1,listOf(6)))  // not this worker
        assertEquals(2,fin(h1,listOf(5)))  // the worker guard + its write
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        val d=call("me","dbDrain",mapOf("path" to db.path)) as String
        try { call("me","dbExchange",mapOf("token" to d));fail("the plain guard still protects") } catch (_: DatabaseCoordinator.Busy) {}
        call("rw","dbRelease",mapOf("token" to plain))
        val ex=call("me","dbExchange",mapOf("token" to d)) as String
        call("me","dbRelease",mapOf("token" to ex));call("me","dbRelease",mapOf("token" to d))
        assertNotNull(worker)
        DatabaseBridge.detach("me")
    }

    @Test fun aTagBelongsToTheEngineThatOpenedTheHandleAndNamesItsHelper() {
        DatabaseBridge.attach("c")
        val conn=call("c","dbConnect",mapOf("path" to db.path)) as String
        try { call("other","dbTag",mapOf("token" to conn,"hostId" to h1,"sqliteId" to 1));fail() } catch (_: IllegalStateException) {}
        try { call("c","dbTag",mapOf("token" to conn,"hostId" to "../x","sqliteId" to 1));fail() } catch (_: IllegalArgumentException) {}
        call("c","dbTag",mapOf("token" to conn,"hostId" to h1,"sqliteId" to 1))
        try { call("c","dbTag",mapOf("token" to conn,"hostId" to h1,"sqliteId" to 2));fail("tag is set once") } catch (_: IllegalStateException) {}
        assertEquals("c",call("c","dbOwner",emptyMap()))
        call("c","dbRelease",mapOf("token" to conn));DatabaseBridge.detach("c")
    }
}
