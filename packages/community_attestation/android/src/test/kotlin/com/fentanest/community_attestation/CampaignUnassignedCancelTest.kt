package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.*
import org.junit.Assert.*
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CyclicBarrier
import java.util.concurrent.TimeUnit

/** Real protocol and SQLite arbitration; no Dart collector/source verdict is manufactured. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class CampaignUnassignedCancelTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var session:NativeCompletionSession
    private lateinit var root:CampaignAttachment
    @Before fun setup(){db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});session=NativeCompletionSession.engine();root=ledger.v2.attach(session.engineId,session)}
    @After fun close(){session.serial.shutdownNow();db.close()}
    private fun call(method:String,args:JSONObject,producer:String="dartRoot")=ledger.v2.call(root,method,args,producer)
    private fun issueArgs(lane:String="work",producer:String="dartRoot"):JSONObject {
        val status=call("status",obj("protocol" to 2),producer)
        return obj("protocol" to 2,"ledgerEpoch" to status.text("ledgerEpoch"),"processEpoch" to ledger.processEpoch,"rootId" to root.rootId,
            "lane" to lane,"producer" to producer,"producerCapability" to root.capabilities.getValue(producer),"intentOrdinal" to status.getJSONObject("nextIntentOrdinal").number(lane),"intentNonce" to uuid(),"consumerOwner" to uuid())
    }
    private fun issue(args:JSONObject=issueArgs())=call("issueIntentTicket",args,args.text("producer")).getJSONObject("ticket")
    private fun cancel(ticket:JSONObject,phase:String="cancel")=call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to phase),ticket.text("producer"))
    private fun state(ticket:JSONObject)=ledger.v2Read("request_producer","${root.rootId}:${ticket.text("producer")}")!!.getJSONObject(ticket.text("lane"))
    private fun error(code:String,body:()->Unit){try{body();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    private fun stage(ticket:JSONObject):JSONObject {
        val next=call("status",obj("protocol" to 2)).getJSONObject("lanes").getJSONObject(ticket.text("lane")).number("nextSeq")
        return call("stageRequest",obj("ticket" to ticket,"expectedNext" to next,"command" to obj("businessMethod" to "beginBootstrap","payload" to JSONObject())),ticket.text("producer"))
    }
    private fun notice()=session.currentBinding()!!.put("protocol",2).put("producer","dartRoot").put("sessionId",session.sessionId).put("completionId",uuid()).put("ownerRevision",1L)
    private fun <T> serial(body:()->T):T {val result=CompletableFuture<T>();session.submit {try{result.complete(body())}catch(e:Throwable){result.completeExceptionally(e)}};return result.get(10,TimeUnit.SECONDS)}
    private fun cursor()=ledger.v2Read("request_stream",root.rootId)!!.toString()
    // Contract ENGINE-ORPHAN 5.1.3 (optlink-4.9): unlabelled retire/cancel sets the monotone
    // retiredUnknownLatch on this row, so byte-invariance below compares latch-stripped rows
    // and asserts the latch separately instead of freezing the old no-latch bytes.
    private fun cursorSansLatches()=JSONObject(cursor()).apply {remove("nonBootstrapUse");remove("retiredUnknownLatch")}.toString()
    @Test fun actualStopThenLostIssueReplayCancellationAndAckCloseOriginalRoot() {
        val args=issueArgs();val ticket=issue(args);val stream=cursorSansLatches();val epoch=ledger.processEpoch
        serial {session.stopAdmission()}
        assertTrue(session.closing);assertTrue(root.admissionClosed);assertFalse(session.detached)
        assertEquals(canonical(ticket),canonical(issue(JSONObject(args.toString())))) // original issue reply was lost
        error("CompletionPending"){issue(issueArgs())}
        error("CompletionPending"){issue(JSONObject(args.toString()).put("consumerOwner",uuid()))}
        error("CompletionPending"){stage(ticket)}
        val cancelled=cancel(ticket);assertEquals("Cancelled",cancelled.text("disposition"));assertFalse(cancelled.flag("grant"));assertTrue(cancelled.flag("accepted"))
        assertFalse(state(ticket).has("current"));assertFalse(state(ticket).getJSONObject("unassignedCancel").flag("acked"))
        val closure=notice();error("CompletionPending"){session.finishOwnedScope(closure)}
        assertEquals(canonical(cancelled),canonical(cancel(ticket))) // cancel response lost, same ticket/phase
        assertEquals("Acked",cancel(ticket,"ack").text("disposition"));assertTrue(state(ticket).getJSONObject("unassignedCancel").flag("acked"))
        assertEquals(stream,cursorSansLatches());assertTrue(ledger.v2Read("request_stream",root.rootId)!!.optBoolean("retiredUnknownLatch"));assertEquals(epoch,ledger.processEpoch)
        assertEquals("OwnedScopeClosed",session.finishOwnedScope(closure).text("disposition"))
        assertEquals(0,ledger.v2Count("request_stream"));assertEquals(0,ledger.v2Count("request_producer"));assertEquals(0,ledger.v2Count("request_head"));assertEquals(0,ledger.v2Count("operation_receipt"))
    }
    @Test fun earlyAckAndBothRollbackCutsKeepEntireOriginalState() {
        val ticket=issue();val initial=state(ticket).toString()
        error("InvalidTransition"){cancel(ticket,"ack")};assertEquals(initial,state(ticket).toString())
        ledger.v2.beforeUnassignedCommitForTest={throw ControlError("StorageWait")}
        error("StorageWait"){cancel(ticket)};assertEquals(initial,state(ticket).toString())
        ledger.v2.beforeUnassignedCommitForTest=null;val cancelReply=cancel(ticket);val pending=state(ticket).toString()
        ledger.v2.beforeUnassignedCommitForTest={throw ControlError("StorageWait")}
        error("StorageWait"){cancel(ticket,"ack")};assertEquals(pending,state(ticket).toString())
        assertEquals(canonical(cancelReply),canonical(cancel(ticket)))
        ledger.v2.beforeUnassignedCommitForTest=null
        val ack=cancel(ticket,"ack");assertEquals(canonical(ack),canonical(cancel(ticket,"ack"))) // ACK reply lost
        assertEquals(canonical(cancelReply),canonical(cancel(ticket))) // phase advance preserves cancel reply
    }
    @Test fun assignedAndExecutedWinnersNeverLoseTheirHeadOrResult() {
        for(execute in listOf(false,true)) {
            val ticket=issue();val handle=stage(ticket).getJSONObject("handle")
            if(execute)call("executeRequest",obj("handle" to handle))
            val table=if(execute)"operation_receipt" else "request_head";val before=ledger.v2Read(table,"${root.rootId}:work")!!.toString();val producer=state(ticket).toString();val stream=cursor()
            error("InvalidTransition"){cancel(ticket)};error("InvalidTransition"){cancel(ticket,"ack")}
            assertEquals(before,ledger.v2Read(table,"${root.rootId}:work")!!.toString());assertEquals(producer,state(ticket).toString());assertEquals(stream,cursor())
            if(!execute)assertEquals("Cancelled",call("cancelUnaccepted",obj("handle" to handle)).text("disposition"))
            call("consumeRequest",obj("handle" to handle,"consumption" to "observed"));call("ackRequest",obj("handle" to handle))
        }
    }
    @Test fun otherProducersHeadAndReceiptRemainByteIdentical() {
        for(execute in listOf(false,true)) {
            val other=issue(issueArgs(producer="nativeDispatcher"));val handle=stage(other).getJSONObject("handle")
            if(execute)call("executeRequest",obj("handle" to handle),"nativeDispatcher")
            val table=if(execute)"operation_receipt" else "request_head";val before=ledger.v2Read(table,"${root.rootId}:work")!!.toString();val otherBefore=state(other).toString();val stream=cursorSansLatches()
            val own=issue();cancel(own);cancel(own,"ack")
            assertEquals(before,ledger.v2Read(table,"${root.rootId}:work")!!.toString());assertEquals(otherBefore,state(other).toString());assertEquals(stream,cursorSansLatches())
            if(!execute)call("cancelUnaccepted",obj("handle" to handle),"nativeDispatcher")
            call("consumeRequest",obj("handle" to handle,"consumption" to "observed"),"nativeDispatcher");call("ackRequest",obj("handle" to handle),"nativeDispatcher")
        }
    }
    @Test fun pendingBlocksOnlyOriginalProducerLaneAndNextSuccessfulIssueCollectsCache() {
        val ticket=issue();cancel(ticket)
        val nextArgs=issueArgs();error("InvalidTransition"){issue(nextArgs)}
        val other=issue(issueArgs(producer="nativeDispatcher"));val settle=issue(issueArgs(lane="settle"))
        cancel(ticket,"ack")
        error("Gap"){issue(JSONObject(nextArgs.toString()).put("intentOrdinal",99L))}
        assertEquals("Cancelled",cancel(ticket).text("disposition"))
        val next=issue(nextArgs);assertFalse(state(next).has("unassignedCancel"))
        error("Retired"){cancel(ticket)};error("Retired"){cancel(ticket,"ack")}
        assertEquals("RetiredMine",stage(ticket).text("disposition"));assertTrue(state(next).has("current"))
        for(t in listOf(next,other,settle)){cancel(t);cancel(t,"ack")}
    }
    @Test fun everySignedIdentityFieldAndSessionIsAuthenticatedBeforeCacheReplay() {
        val ticket=issue();cancel(ticket);cancel(ticket,"ack")
        for(field in listOf("consumerOwner","intentNonce","producerCapability","intentTicket")) {
            val original=ticket.getString(field)
            val changed=JSONObject(ticket.toString()).put(field,if(field=="intentTicket")original.dropLast(1)+(if(original.last()=='a')"b" else "a") else uuid())
            error("IntentOwnerMismatch"){cancel(changed)};error("IntentOwnerMismatch"){cancel(changed,"ack")}
        }
        for(field in listOf("processEpoch","ledgerEpoch"))error("Stale"){cancel(JSONObject(ticket.toString()).put(field,uuid()))}
        error("Foreign"){cancel(JSONObject(ticket.toString()).put("rootId",uuid()))}
        error("IntentOwnerMismatch"){call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to "cancel"),"nativeDispatcher")}
        val otherSession=NativeCompletionSession.engine();val other=ledger.v2.attach(otherSession.engineId,otherSession)
        try {error("Foreign"){ledger.v2.call(other,"cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to "ack"))}}finally{otherSession.serial.shutdownNow()}
        for(phase in listOf("cancel","ack")) {
            error("Invalid"){call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to phase,"handle" to ticket))}
            error("Invalid"){call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to phase,"extra" to true))}
        }
        error("Invalid"){call("cancelUnaccepted",obj("ticket" to ticket,"unassignedPhase" to "other"))}
        session.sealDetached();error("Foreign"){cancel(ticket,"ack")}
    }
    @Test fun originalNativeResourcesStillPinAfterTicketAck() {
        val b=ledger.v2.nativeRequest(root,"beginBootstrap",JSONObject());val database=uuid()
        ledger.v2.nativeRequest(root,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to database))
        val driver=ledger.v2.nativeRequest(root,"enterOrCoalesceDriver",obj("dbUuid" to database)).text("handle")
        ledger.v2.nativeRequest(root,"enterUnit",obj("handle" to driver))
        val permit=ledger.v2.nativeRequest(root,"beginWrite",obj("handle" to driver,"dbUuid" to database)).text("permitId")
        ledger.v2.nativeRequest(root,"enterWrite",obj("permitId" to permit))
        val ticket=issue();serial{session.stopAdmission()};cancel(ticket);cancel(ticket,"ack")
        val closure=notice();error("CompletionPending"){session.finishOwnedScope(closure)}
        assertEquals("InUse",ledger.v2Read("permit",permit)!!.text("state"))
        ledger.v2.nativeRequest(root,"actualTxnEnd",obj("permitId" to permit));ledger.v2.nativeRequest(root,"end",obj("handle" to driver))
        assertEquals("OwnedScopeClosed",session.finishOwnedScope(closure).text("disposition"))
    }
    @Test fun markerOverflowRollsBackCurrentRetirementAndCancellationTogether() {
        val ticket=issue();val id="${root.rootId}:dartRoot";val row=ledger.v2Read("request_producer",id)!!.put("padding","")
        row.put("padding","a".repeat(16384-row.toString().toByteArray().size));ledger.v2Transaction {ledger.v2Write("request_producer",id,row)}
        val before=ledger.v2Read("request_producer",id)!!.toString()
        error("CapacityWait"){cancel(ticket)};assertEquals(before,ledger.v2Read("request_producer",id)!!.toString());assertTrue(state(ticket).has("current"));assertFalse(state(ticket).has("unassignedCancel"))
    }
    @Test fun fourSlotsAndRepeatedCancellationStayBoundedWithNoSequenceOrBusinessRows() {
        val stream=cursorSansLatches()
        repeat(128) {
            val tickets=listOf("dartRoot","nativeDispatcher").flatMap {producer ->listOf("work","settle").map {lane ->issue(issueArgs(lane,producer))}}
            tickets.forEach {cancel(it)}
            assertEquals(4,tickets.count {!state(it).getJSONObject("unassignedCancel").flag("acked")})
            tickets.forEach {cancel(it,"ack")}
            assertEquals(2,ledger.v2Count("request_producer"));assertEquals(0,ledger.v2Count("request_head"));assertEquals(0,ledger.v2Count("operation_receipt"));assertEquals(stream,cursorSansLatches())
            assertTrue(ledger.v2Read("request_stream",root.rootId)!!.optBoolean("retiredUnknownLatch"))
            for(producer in listOf("dartRoot","nativeDispatcher"))assertTrue(ledger.v2Read("request_producer","${root.rootId}:$producer")!!.toString().toByteArray().size<8192)
        }
    }
    @Test fun inconsistentAssignedStateNeverBecomesCancellationProof() {
        val ticket=issue();val id="${root.rootId}:dartRoot";val row=ledger.v2Read("request_producer",id)!!;row.getJSONObject("work").put("assignedSeq",1L)
        ledger.v2Transaction {ledger.v2Write("request_producer",id,row)}
        error("UnknownDisposition"){cancel(ticket)};assertTrue(state(ticket).has("current"));assertFalse(state(ticket).has("unassignedCancel"))
    }
    @Test fun actualSharedTransactionArbitratesConcurrentStageAndCancel() {
        val pool=java.util.concurrent.Executors.newFixedThreadPool(2)
        try {repeat(32) {
            val ticket=issue();val start=CyclicBarrier(2)
            val staged=pool.submit<JSONObject> {start.await();stage(ticket)}
            val cancelled=pool.submit<String> {start.await();try{cancel(ticket).text("disposition")}catch(e:ControlError){e.code}}
            val result=staged.get(10,TimeUnit.SECONDS);val disposition=cancelled.get(10,TimeUnit.SECONDS)
            if(disposition=="Cancelled") {
                assertEquals("RetiredMine",result.text("disposition"));assertEquals(0,ledger.v2Count("request_head"));cancel(ticket,"ack")
            } else {
                assertEquals("InvalidTransition",disposition);assertEquals("PreparedMine",result.text("disposition"));val handle=result.getJSONObject("handle")
                call("cancelUnaccepted",obj("handle" to handle));call("consumeRequest",obj("handle" to handle,"consumption" to "observed"));call("ackRequest",obj("handle" to handle))
            }
            assertFalse(state(ticket).has("current"));assertEquals(0,ledger.v2Count("operation_receipt"))
        }}finally{pool.shutdownNow()}
    }
}
