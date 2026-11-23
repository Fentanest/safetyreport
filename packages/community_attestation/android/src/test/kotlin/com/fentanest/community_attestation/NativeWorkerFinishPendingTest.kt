package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.SQLiteMode
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Real original serial queue: finish is saved at the closed-worker pending boundary. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
class NativeWorkerFinishPendingTest {
    @Test fun savedClosedWorkerFinishWaitsForQueuedWorkAndOnlySamePacketCanRetry() {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val session=NativeCompletionSession.worker(uuid())
        val root=ledger.v2.attach(session.engineId,session)
        val notice=session.currentBinding()!!.put("protocol",2).put("producer","dartRoot").put("sessionId",session.sessionId).put("completionId",uuid()).put("ownerRevision",17L)
        assertEquals("OwnedScopeClosed",session.finishOwnedScope(notice).text("disposition"))
        val packet=obj("outcome" to "executed","completion" to obj("sessionId" to session.sessionId,"engineId" to session.engineId,"runId" to session.runId,
            "completionId" to notice.text("completionId"),"ownerRevision" to 17L,"control" to "closed"))
        val original=canonical(packet)
        fun stored(name:String):String?=NativeCompletionSession::class.java.getDeclaredField(name).apply {isAccessible=true}.get(session)?.let {canonical(it)}
        val firstStarted=CountDownLatch(1);val startFinish=CountDownLatch(1);val tailStarted=CountDownLatch(1);val releaseTail=CountDownLatch(1)
        val pending=CompletableFuture<String>();val tail=CompletableFuture<Unit>();val retried=CompletableFuture<JSONObject>()
        try {
            session.submit {
                firstStarted.countDown();startFinish.await(10,TimeUnit.SECONDS)
                try {session.workerFinish(packet);pending.complete("unexpected success")}catch(e:ControlError){pending.complete(e.code)}
            }
            assertTrue(firstStarted.await(10,TimeUnit.SECONDS))
            session.submit {
                tailStarted.countDown();releaseTail.await(10,TimeUnit.SECONDS)
                try {
                    assertEquals(original,stored("finishPayload"));assertNull(stored("finishReply"))
                    try {session.workerFinish(packet);fail("changed packet replaced saved finish")}catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
                    assertEquals(original,stored("finishPayload"));tail.complete(Unit)
                }catch(e:Throwable){tail.completeExceptionally(e)}
            }
            assertEquals(2,session.pendingCalls);startFinish.countDown()
            assertEquals("CompletionPending",pending.get(10,TimeUnit.SECONDS));assertTrue(tailStarted.await(10,TimeUnit.SECONDS))
            assertEquals(original,stored("finishPayload"));assertNull(stored("finishReply"))
            // The caller mutates its own object after the error. Native retained
            // an immutable value copy; another packet cannot take over the finish.
            packet.put("outcome","not_eligible");releaseTail.countDown();tail.get(10,TimeUnit.SECONDS)
            session.submit {try{retried.complete(session.workerFinish(JSONObject(original)))}catch(e:Throwable){retried.completeExceptionally(e)}}
            val reply=retried.get(10,TimeUnit.SECONDS)
            assertEquals("closed",reply.text("control"));assertEquals(notice.text("completionId"),reply.text("completionId"));assertEquals(original,stored("finishPayload"))
            assertEquals(canonical(reply),canonical(session.workerFinish(JSONObject(original))))
            try{session.workerFinish(packet);fail("changed cached finish was accepted")}catch(e:ControlError){assertEquals("CompletionMismatch",e.code)}
            assertEquals(original,stored("finishPayload"));assertTrue(session.scopeClosed);assertTrue(root.closed)
            assertEquals(0,ledger.v2Count("request_stream"));assertEquals(0,ledger.v2Count("request_producer"))
        }finally {startFinish.countDown();releaseTail.countDown();session.serial.shutdownNow();session.serial.awaitTermination(10,TimeUnit.SECONDS);db.close()}
    }
}
