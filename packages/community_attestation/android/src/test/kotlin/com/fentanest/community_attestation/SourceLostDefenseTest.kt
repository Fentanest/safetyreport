package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode

/** ENGINE-ORPHAN §5 source-lost disposition — one INDEPENDENT test per defense line (review P2-2).
 *
 * Each test builds a root that is eligible through the real ledger calls (purpose-bound bootstrap tickets:
 * beginBootstrap Granted → bootstrapActualEnd Ended, consumed and ACKed, session detached), then adds exactly ONE
 * fact that only the named defense rejects, asserts the root is kept, removes the fact and asserts the same root
 * is then disposed (positive control: no other line was holding it). The host tests prove the real paths; these
 * pin each line on its own, so removing any single line fails its test. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class SourceLostDefenseTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var session:NativeCompletionSession
    private lateinit var root:CampaignAttachment
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});session=NativeCompletionSession.engine();root=ledger.v2.attach(session.engineId,session)}
    @After fun close(){session.serial.shutdownNow();db.close()}

    private fun call(method:String,args:JSONObject,producer:String="dartRoot")=ledger.v2.call(root,method,args,producer)
    /** One original consumer owns the whole bootstrap (begin and end must name the same owner). */
    private val consumer=uuid()
    private fun ticket(lane:String):JSONObject {
        val status=call("status",obj("protocol" to 2))
        return call("issueIntentTicket",obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to root.rootId,
            "lane" to lane,"producer" to "dartRoot","producerCapability" to root.capabilities.getValue("dartRoot"),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),
            "intentNonce" to uuid(),"consumerOwner" to consumer,"purpose" to "bootstrap")).getJSONObject("ticket")
    }
    private fun run(lane:String,method:String,payload:JSONObject,consumption:String,ack:Boolean=true):JSONObject {
        val t=ticket(lane)
        val next=call("status",obj("protocol" to 2)).getJSONObject("lanes").getJSONObject(lane).number("nextSeq")
        val staged=call("stageRequest",obj("ticket" to t,"expectedNext" to next,"command" to obj("businessMethod" to method,"payload" to payload)))
        val reply=call("executeRequest",obj("handle" to staged.getJSONObject("handle")))
        call("consumeRequest",obj("handle" to staged.getJSONObject("handle"),"consumption" to consumption))
        if(ack)call("ackRequest",obj("handle" to staged.getJSONObject("handle")))
        return reply.getJSONObject("reply").getJSONObject("result")
    }
    /** Real eligible root: the original bootstrap was granted and actually ended, both via purpose tickets; the end's
     * ACK reply was lost (its terminal receipt stays — the same cut the rootgc host test closes). */
    private fun eligibleRoot() {
        val granted=run("work","beginBootstrap",JSONObject(),"metadata_registered")
        assertEquals("Granted",granted.text("code"))
        assertEquals("Ended",run("settle","bootstrapActualEnd",obj("capability" to granted.text("capability")),"cleanup_confirmed",ack=false).text("code"))
        assertNotNull("terminal receipt kept for the lost ACK",ledger.v2Read("operation_receipt","${root.rootId}:settle"))
        markDetached(true)
    }
    /** Only the detached state (sealDetached would also queue the disposition on the serial and race the assertion). */
    private fun markDetached(value:Boolean)=NativeCompletionSession::class.java.getDeclaredField("detached").apply {isAccessible=true}.setBoolean(session,value)
    private fun dispose()=ledger.v2.sourceLostDispositionFor(session.engineId)
    private fun streamKept()=ledger.v2Read("request_stream",root.rootId)!=null
    private fun tx(body:()->Unit)=ledger.v2Transaction {body()}
    private fun keptThenDisposed(apply:()->Unit,undo:()->Unit) {
        eligibleRoot()
        apply()
        assertFalse(dispose()); assertTrue("root kept while the one fact holds",streamKept())
        undo()
        assertTrue("positive control: only that line held it",dispose()); assertFalse(streamKept())
    }

    @Test fun baselineEligibleRootIsDisposed() { eligibleRoot(); assertTrue(dispose()); assertFalse(streamKept()) }

    @Test fun liveSessionIsNeverDisposed() { eligibleRoot(); markDetached(false); assertFalse(dispose()); assertTrue(streamKept()) }

    @Test fun callbackInFlightKeepsTheRoot() =
        keptThenDisposed({root.callbacksInFlight=1},{root.callbacksInFlight=0})

    @Test fun bootstrapRowStillNamingThisEngineKeepsTheRoot() {
        var before:JSONObject?=null
        keptThenDisposed({tx {val c=ledger.v2Read("control","1")!!;before=JSONObject(c.toString())
            ledger.v2Write("control","1",c.put("bootstrap",obj("engineId" to session.engineId,"id" to uuid())))}},
            {tx {ledger.v2Write("control","1",before!!)}})
    }

    @Test fun liveResourceOfThisEngineKeepsTheRoot() {
        for(table in listOf("participant","permit","barrier")) {
            setup()
            val id=uuid()
            val row=when(table) {
                "participant"->obj("id" to id,"engineId" to session.engineId,"state" to "Reserved","covered" to false)
                "permit"->obj("id" to id,"engineId" to session.engineId,"state" to "Granted","kind" to "business_write")
                else->obj("id" to id,"engineId" to session.engineId,"state" to "Held","origin" to "unknown","actualReleaseConfirmed" to false,"deadlineElapsedMs" to Long.MAX_VALUE)
            }
            keptThenDisposed({tx {ledger.v2Write(table,id,row)}},{tx {ledger.v2Delete(table,id)}})
            close()
        }
    }

    @Test fun stagedButUnexecutedHeadKeepsTheRoot() {
        val id="${root.rootId}:settle"
        keptThenDisposed({tx {ledger.v2Write("request_head",id,obj("seq" to 99))}},{tx {ledger.v2Delete("request_head",id)}})
    }

    @Test fun nonTerminalBootstrapReceiptKeepsTheRoot() {
        val id="${root.rootId}:settle"
        var before:JSONObject?=null
        keptThenDisposed({tx {val r=ledger.v2Read("operation_receipt",id)!!;before=JSONObject(r.toString())
            ledger.v2Write("operation_receipt",id,r.put("result",JSONObject(r.getJSONObject("result").toString()).put("code","Busy")))}},
            {tx {ledger.v2Write("operation_receipt",id,before!!)}})
    }

    @Test fun unackedUnlabelledCancelCacheKeepsTheRoot() {
        val id="${root.rootId}:dartRoot"
        var before:JSONObject?=null
        keptThenDisposed({tx {val p=ledger.v2Read("request_producer",id)!!;before=JSONObject(p.toString())
            p.getJSONObject("work").put("unassignedCancel",obj("acked" to false,"ticket" to obj("lane" to "work")))
            ledger.v2Write("request_producer",id,p)}},
            {tx {ledger.v2Write("request_producer",id,before!!)}})
    }
}
