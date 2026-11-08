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

    /** B2-3: an open in flight is reserved first (pending:host:rid in the same dbConnect); the ordinary-open
     * guard shares that reservation (scope:host:rid). A reservation receipt returns both; a pending tag becomes
     * a handle tag only from the same helper. */
    @Test fun reservationsMakeOpensInFlightAndTheOrdinaryOpenGuardProvable() {
        DatabaseBridge.attach("op");DatabaseBridge.attach("me")
        val guard=call("op","dbConnect",mapOf("path" to db.path,"role" to "activity","hostId" to h1,"scopeReservation" to 4)) as String
        val guardWrite=call("op","dbWrite",mapOf("token" to guard)) as String
        val pending=call("op","dbConnect",mapOf("path" to db.path,"role" to "pending","hostId" to h1,"reservation" to 4)) as String
        val other=call("op","dbConnect",mapOf("path" to db.path,"role" to "pending","hostId" to h1,"reservation" to 9)) as String
        try { call("op","dbTag",mapOf("token" to other,"hostId" to h2,"sqliteId" to 3));fail("another helper cannot claim this open") } catch (_: IllegalStateException) {}
        call("op","dbTag",mapOf("token" to other,"hostId" to h1,"sqliteId" to 3)) // reply arrived: pending -> handle
        DatabaseBridge.detach("op")
        val row=detached().single()
        assertEquals(listOf(mapOf("host" to h1,"id" to 4)),row["reservations"]);assertEquals(listOf(mapOf("host" to h1,"id" to 3)),row["handles"])
        assertEquals(true,row["provable"])
        val c=claim("me")
        val released=call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "op","path" to db.path,"hostId" to h1,
            "closedIds" to listOf(3),"closedReservations" to listOf(4))) as Int
        assertEquals(4,released) // scope guard + its write, the pending open, the handle
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        assertEquals(emptyList<Any>(),detached())
        assertNotNull(guardWrite);assertNotNull(pending)
        DatabaseBridge.detach("me")
    }

    /** B2-3: a dead engine mid file exchange. Its borrowed handles are recorded under the exchange; only when
     * their receipt has returned them is the exchange handed over (not released) to the reclaiming engine,
     * which recovers the exchange record in that protected scope and then releases it normally. */
    @Test fun aDeadExchangeIsHandedOverOnlyAfterItsBorrowedHandlesAreProvenClosed() {
        DatabaseBridge.attach("ex");DatabaseBridge.attach("me");DatabaseBridge.attach("other")
        val drain=call("ex","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("ex","dbExchange",mapOf("token" to drain)) as String
        val borrowed=call("ex","dbBorrow",mapOf("token" to exchange,"hostId" to h1,"reservation" to 7)) as String
        call("ex","dbTag",mapOf("token" to borrowed,"hostId" to h1,"sqliteId" to 11))
        val borrowed2=call("ex","dbBorrow",mapOf("token" to exchange,"hostId" to h1,"reservation" to 8)) as String // reply never came
        val c=claim("me")
        try { call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path));fail("live owner") } catch (_: IllegalStateException) {}
        DatabaseBridge.detach("ex")
        val row=detached().single()
        assertEquals(true,row["exchange"]);assertEquals(2,row["borrowed"]);assertEquals(false,row["provable"])
        try { call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path));fail("borrowed handles still open") } catch (_: IllegalStateException) {}
        assertEquals(1,call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path,"hostId" to h1,"closedIds" to listOf(11))))
        try { call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path));fail("reservation 8 not settled") } catch (_: IllegalStateException) {}
        assertEquals(1,call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path,"hostId" to h1,"closedIds" to emptyList<Int>(),"closedReservations" to listOf(8))))
        @Suppress("UNCHECKED_CAST") val tokens=call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "ex","path" to db.path)) as Map<String,String>
        assertEquals(drain,tokens["drain"]);assertEquals(exchange,tokens["exchange"])
        // Still exclusive for everyone else while the reclaiming engine recovers the exchange record.
        try { call("other","dbConnect",mapOf("path" to db.path));fail("handover keeps the scope exclusive") } catch (_: DatabaseCoordinator.Busy) {}
        assertEquals(db.canonicalPath,call("me","dbValidateFile",mapOf("path" to db.path,"token" to tokens["exchange"]!!)))
        call("me","dbRelease",mapOf("token" to tokens["exchange"]!!));call("me","dbRelease",mapOf("token" to tokens["drain"]!!))
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        call("other","dbRelease",mapOf("token" to (call("other","dbConnect",mapOf("path" to db.path)) as String))) // admission resumed
        assertEquals(emptyList<Any>(),detached())
        assertNotNull(borrowed2)
        DatabaseBridge.detach("me");DatabaseBridge.detach("other")
    }

    @Test fun aRawActivityInsideAnExchangeIsRecordedAndBlocksTheHandoverUntilItsWorkerIsProven() {
        DatabaseBridge.attach("rx");DatabaseBridge.attach("me")
        val drain=call("rx","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("rx","dbExchange",mapOf("token" to drain)) as String
        call("rx","dbBorrow",mapOf("token" to exchange,"role" to "activity","hostId" to h1,"workerId" to 4))
        val plain=call("rx","dbBorrow",mapOf("token" to exchange,"role" to "activity")) as String // no helper identity
        DatabaseBridge.detach("rx")
        val row=detached().single()
        assertEquals(listOf(mapOf("host" to h1,"id" to 4)),row["workers"]);assertEquals(2,row["borrowed"]);assertEquals(false,row["provable"])
        val c=claim("me")
        fun adopt()=call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "rx","path" to db.path))
        try { adopt();fail("running raw worker under the exchange") } catch (_: IllegalStateException) {}
        assertEquals(1,call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "rx","path" to db.path,"hostId" to h1,
            "closedIds" to emptyList<Int>(),"closedWorkers" to listOf(4))))
        try { adopt();fail("an unprovable borrowed record stays: fail-closed") } catch (_: IllegalStateException) {}
        assertEquals(0,call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "rx","path" to db.path,"hostId" to h1,
            "closedIds" to listOf(1,2,3),"closedWorkers" to listOf(1,2,3),"closedReservations" to listOf(1,2,3))))
        try { adopt();fail("still held") } catch (_: IllegalStateException) {}
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        // Cleanup for the shared bridge state: the owner comes back and releases what only it can release.
        DatabaseBridge.attach("rx")
        call("rx","dbRelease",mapOf("token" to plain));call("rx","dbRelease",mapOf("token" to exchange));call("rx","dbRelease",mapOf("token" to drain))
        assertEquals(emptyList<Any>(),detached())
        DatabaseBridge.detach("rx");DatabaseBridge.detach("me")
    }

    @Test fun aClaimantThatDiesHoldingAHandedOverExchangeIsHandedOverAgain() {
        // Astra 7절 7: the engine that took a dead exchange over dies before its recovery completed.
        DatabaseBridge.attach("x");DatabaseBridge.attach("a");DatabaseBridge.attach("b")
        val drain=call("x","dbDrain",mapOf("path" to db.path)) as String
        val exchange=call("x","dbExchange",mapOf("token" to drain)) as String
        DatabaseBridge.detach("x")
        val ca=claim("a")
        @Suppress("UNCHECKED_CAST") val toA=call("a","dbExchangeAdopt",mapOf("claimId" to ca["claimId"]!!,"owner" to "x","path" to db.path)) as Map<String,String>
        assertEquals(mapOf("drain" to drain,"exchange" to exchange),toA)
        call("a","dbReclaimDone",mapOf("claimId" to ca["claimId"]!!,"released" to 0)) // recovery refused: a keeps the scope
        assertEquals("a holds it now, alive: nothing detached",emptyList<Any>(),detached())
        try { call("b","dbConnect",mapOf("path" to db.path));fail("the held scope keeps admission closed") } catch (_: DatabaseCoordinator.Busy) {}
        val cb=claim("b")
        try { call("b","dbExchangeAdopt",mapOf("claimId" to cb["claimId"]!!,"owner" to "a","path" to db.path));fail("live claimant") } catch (_: IllegalStateException) {}
        call("b","dbReclaimDone",mapOf("claimId" to cb["claimId"]!!))
        DatabaseBridge.detach("a") // the claimant's engine is destroyed
        val row=detached().single()
        assertEquals("a",row["owner"]);assertEquals(true,row["exchange"]);assertEquals(0,row["borrowed"])
        val cb2=claim("b")
        @Suppress("UNCHECKED_CAST") val toB=call("b","dbExchangeAdopt",mapOf("claimId" to cb2["claimId"]!!,"owner" to "a","path" to db.path)) as Map<String,String>
        assertEquals(toA,toB) // the same leases, never released in between
        call("b","dbRelease",mapOf("token" to toB["exchange"]!!));call("b","dbRelease",mapOf("token" to toB["drain"]!!)) // recovered
        call("b","dbReclaimDone",mapOf("claimId" to cb2["claimId"]!!,"released" to 2))
        call("b","dbRelease",mapOf("token" to (call("b","dbConnect",mapOf("path" to db.path)) as String))) // admission resumed
        assertEquals(emptyList<Any>(),detached())
        DatabaseBridge.detach("b")
    }

    @Test fun fileQueueBarrierTheOwnerStaysAttachedUntilItsQueuedFileWorkHasFinished() {
        DatabaseBridge.attach("pub");DatabaseBridge.attach("me")
        val drain=call("pub","dbDrain",mapOf("path" to db.path)) as String
        call("pub","dbExchange",mapOf("token" to drain))
        val queue=java.util.concurrent.Executors.newSingleThreadExecutor()
        val publishing=java.util.concurrent.CountDownLatch(1);val release=java.util.concurrent.CountDownLatch(1)
        queue.execute { publishing.countDown();release.await() } // an exchange's file publish already queued
        assertTrue(publishing.await(5,java.util.concurrent.TimeUnit.SECONDS))
        val reported=java.util.concurrent.atomic.AtomicInteger(-2)
        DatabaseBridge.detachAfterQueue(queue,"pub") { reported.set(it) } // engine destroyed now
        queue.shutdown()
        assertEquals("still attached: no reclaim while its file work runs",emptyList<Any>(),detached())
        val c=claim("me")
        try { call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "pub","path" to db.path));fail("attached") } catch (_: IllegalStateException) {}
        release.countDown()
        assertTrue(queue.awaitTermination(5,java.util.concurrent.TimeUnit.SECONDS))
        assertEquals(2,reported.get())
        assertEquals(true,detached().single()["exchange"])
        @Suppress("UNCHECKED_CAST") val tokens=call("me","dbExchangeAdopt",mapOf("claimId" to c["claimId"]!!,"owner" to "pub","path" to db.path)) as Map<String,String>
        call("me","dbRelease",mapOf("token" to tokens["exchange"]!!));call("me","dbRelease",mapOf("token" to tokens["drain"]!!))
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        assertEquals(emptyList<Any>(),detached())
        DatabaseBridge.detach("me")
    }

    /** Reviewer(sol) b24-62b8e296 P2: an exited helper's evidence may be dropped only when native confirms no lease
     * names its host — whatever the owner's state — nobody waits at a file-queue barrier and no claim runs. */
    @Test fun referencedHostsNameEveryLeaseHostAndTheBarrierAndClaimsHoldTheEvidenceGc() {
        @Suppress("UNCHECKED_CAST") fun refs()=call("x","dbReferencedHosts",emptyMap()) as Map<String,Any>
        @Suppress("UNCHECKED_CAST") fun hosts()=(refs()["hosts"] as List<String>).toSet()
        DatabaseBridge.attach("gc");DatabaseBridge.attach("live");DatabaseBridge.attach("me")
        val h=handle("gc",1,h1)
        val pending=call("live","dbConnect",mapOf("path" to db.path,"role" to "pending","hostId" to h2,"reservation" to 3)) as String
        assertEquals("an attached owner's handle and a live open in flight both name their helper",setOf(h1,h2),hosts())
        assertEquals(0,refs()["detaching"])
        val queue=java.util.concurrent.Executors.newSingleThreadExecutor()
        val release=java.util.concurrent.CountDownLatch(1);val running=java.util.concurrent.CountDownLatch(1)
        queue.execute { running.countDown();release.await() } // file work the engine already queued
        assertTrue(running.await(5,java.util.concurrent.TimeUnit.SECONDS))
        DatabaseBridge.detachAfterQueue(queue,"gc") // engine destroyed now; detach waits behind that work
        queue.shutdown()
        assertEquals("still attached: not listed as detached",emptyList<Any>(),detached())
        assertEquals("waiting at its barrier: no evidence may be dropped",1,refs()["detaching"])
        assertTrue(h1 in hosts())
        release.countDown()
        assertTrue(queue.awaitTermination(5,java.util.concurrent.TimeUnit.SECONDS))
        assertEquals(0,refs()["detaching"])
        assertTrue("detached now, its lease still names the helper",h1 in hosts())
        val claimsBefore=refs()["claims"] as Int // the bridge is process-wide: other tests' claims may remain
        val c=claim("me")
        assertEquals("a running claim holds the GC",claimsBefore+1,refs()["claims"])
        assertEquals(1,finish("me",c["claimId"]!!,"gc",h1,listOf(1)))
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!,"released" to 1))
        assertEquals(setOf(h2),hosts())
        assertEquals(claimsBefore,refs()["claims"])
        call("live","dbRelease",mapOf("token" to pending))
        assertEquals(emptySet<String>(),hosts())
        assertNotNull(h)
        DatabaseBridge.detach("live");DatabaseBridge.detach("me")
    }

    @Test fun aDeadDrainWithoutExchangeIsReleasedByFinish() {
        DatabaseBridge.attach("dr");DatabaseBridge.attach("me")
        val drain=call("dr","dbDrain",mapOf("path" to db.path)) as String
        DatabaseBridge.detach("dr")
        assertEquals(true,detached().single()["drainOnly"])
        val c=claim("me")
        assertEquals(1,call("me","dbReclaimFinish",mapOf("claimId" to c["claimId"]!!,"owner" to "dr","path" to db.path,"hostId" to h1,"closedIds" to emptyList<Int>())))
        call("me","dbReclaimDone",mapOf("claimId" to c["claimId"]!!))
        call("me","dbRelease",mapOf("token" to (call("me","dbConnect",mapOf("path" to db.path)) as String)))
        assertNotNull(drain)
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
