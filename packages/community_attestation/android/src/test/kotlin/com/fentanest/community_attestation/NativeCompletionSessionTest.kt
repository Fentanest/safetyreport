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
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeCompletionSessionTest {
    private lateinit var db:SQLiteDatabase
    private lateinit var ledger:CampaignLedger
    private lateinit var session:NativeCompletionSession
    private lateinit var root:CampaignAttachment
    private val database=uuid()
    @Before fun setup() {
        db=SQLiteDatabase.create(null);ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});session=NativeCompletionSession.worker(uuid());root=ledger.v2.attach(session.engineId,session)
        val b=call("beginBootstrap");call("bootstrapDbVerified","capability" to b.text("capability"),"dbUuid" to database)
    }
    @After fun cleanup(){session.serial.shutdownNow();db.close()}
    private fun call(method:String,vararg fields:Pair<String,Any?>)=ledger.v2.nativeRequest(root,method,obj(*fields))
    private fun notice():JSONObject=JSONObject(session.currentBinding()!!.toString()).put("protocol",2).put("producer","dartRoot").put("sessionId",session.sessionId).put("completionId",uuid()).put("ownerRevision",7L)
    private fun finish(notice:JSONObject,control:String="closed")=obj("outcome" to "executed","completion" to obj("sessionId" to session.sessionId,"engineId" to session.engineId,"runId" to session.runId,
        "completionId" to notice.text("completionId"),"ownerRevision" to notice.number("ownerRevision"),"control" to control))
    private fun error(code:String,action:()->Unit){try {action();fail("expected $code")}catch(e:ControlError){assertEquals(code,e.code)}}
    @Test fun sameWorkerBindingInReadyAndStatusClosureReplyLossCachesAndFinishRequiresMatchingId() {
        val status=ledger.v2.call(root,"status",obj("protocol" to 2))
        assertEquals(canonical(session.describe()),canonical(status.getJSONObject("completionSession")))
        assertEquals(canonical(session.describe()),canonical(session.ready("community-upload-wake-v3").getJSONObject("completionSession")))
        val packet=notice();val ack=session.finishOwnedScope(packet)
        assertEquals("OwnedScopeClosed",ack.text("disposition"));assertEquals(0,ledger.v2Count("request_stream"));assertEquals(0,ledger.v2Count("request_producer"))
        assertEquals(canonical(ack),canonical(session.finishOwnedScope(JSONObject(packet.toString()))))
        error("CompletionMismatch"){session.finishOwnedScope(JSONObject(packet.toString()).put("ownerRevision",8L))}
        error("CompletionMismatch"){session.workerFinish(finish(packet).apply {getJSONObject("completion").put("completionId",uuid())})}
        val result=session.workerFinish(finish(packet));assertEquals("closed",result.text("control"));assertEquals(canonical(result),canonical(session.workerFinish(finish(packet))))
        error("Foreign"){session.assertOrdinary("status",obj("protocol" to 2))}
    }
    @Test fun booleanCrossSessionAndLiveResourcesDoNotCloseRoot() {
        error("CompletionRequired"){session.workerFinish(obj("outcome" to "executed","resourcesEnded" to true))}
        val packet=notice()
        error("CompletionMismatch"){session.finishOwnedScope(JSONObject(packet.toString()).put("sessionId",uuid()))}
        assertFalse(session.closing)
        val parent=call("enterOrCoalesceDriver","dbUuid" to database).text("handle");call("enterUnit","handle" to parent)
        error("CompletionPending"){session.finishOwnedScope(packet)}
        assertEquals(1,ledger.v2Count("request_stream"));assertEquals(1,ledger.v2Count("participant"))
        error("CompletionPending"){session.assertOrdinary("issueIntentTicket",obj("lane" to "work"))}
        call("end","handle" to parent)
        assertEquals("OwnedScopeClosed",session.finishOwnedScope(packet).text("disposition"))
        assertEquals(0,ledger.v2Count("participant"))
    }
    @Test fun neverAttachedWorkerReadyAndUnusedFinishHaveNoControlBindingAndCannotStartLater() {
        val unused=NativeCompletionSession.worker(uuid())
        try {
            assertTrue(unused.ready("community-upload-wake-v3").isNull("controlBinding"));assertNull(unused.boundLedger);assertFalse(unused.rootWasEverAttached)
            error("CompletionUnavailable"){unused.finishOwnedScope(JSONObject(notice().toString()).put("sessionId",unused.sessionId))}
            val completion=obj("outcome" to "not_eligible","completion" to obj("sessionId" to unused.sessionId,"engineId" to unused.engineId,"runId" to unused.runId,
                "completionId" to uuid(),"ownerRevision" to 0L,"control" to "unused"))
            assertEquals("unused",unused.workerFinish(completion).text("control"));assertNull(unused.boundLedger)
            error("Foreign"){unused.assertOrdinary("status",obj("protocol" to 2))}
        }finally {unused.serial.shutdownNow()}
    }
    @Test fun sharedSerialCannotOvertakeAcceptedNativeWorkAndSourceCannotCollectItsLiveReservation() {
        val started=CountDownLatch(1);val release=CountDownLatch(1);val finished=CompletableFuture<String>();val packet=notice();var parent:String?=null
        session.submit {started.countDown();release.await();parent=call("enterOrCoalesceDriver","dbUuid" to database).text("handle")}
        assertTrue(started.await(10,TimeUnit.SECONDS))
        session.submit {try {session.finishOwnedScope(packet);finished.complete("closed")}catch(e:ControlError){finished.complete(e.code)}}
        assertFalse(finished.isDone);release.countDown();assertEquals("CompletionPending",finished.get(10,TimeUnit.SECONDS))
        call("end","handle" to parent!!);assertEquals("OwnedScopeClosed",session.finishOwnedScope(packet).text("disposition"))
    }
}
