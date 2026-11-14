package com.fentanest.community_attestation

import android.database.sqlite.SQLiteDatabase
import android.os.Looper
import io.flutter.plugin.common.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.LooperMode
import org.robolectric.annotation.SQLiteMode
import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Actual native serial + channel producer. Controlled transport is not actual Dart source evidence. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[28],manifest=Config.NONE)
@SQLiteMode(SQLiteMode.Mode.NATIVE)
@LooperMode(LooperMode.Mode.PAUSED)
class NativeCompletionProgressProducerTest {
    private class Messenger:BinaryMessenger {
        val handlers=mutableMapOf<String,BinaryMessenger.BinaryMessageHandler>();val events=mutableListOf<JSONObject>()
        var mode="Received";var original:JSONObject?=null
        override fun send(channel:String,message:ByteBuffer?){error("callback required")}
        override fun send(channel:String,message:ByteBuffer?,callback:BinaryMessenger.BinaryReply?) {
            val call=StandardMethodCodec.INSTANCE.decodeMethodCall(message!!.duplicate().apply {flip()});check(call.method=="completionProgress")
            val e=JSONObject(call.arguments as Map<*,*>);check(controlV2Matches(controlV2Schemas.getJSONObject("completionProgressEvent"),e));events.add(e)
            val disposition=if(e.has("terminalResult"))mode else "Received"
            if(disposition=="HANG")return
            if(disposition=="ResultReceived") {
                val packet=original ?: error("no original packet")
                check(e.getJSONObject("terminalResult").text("packetDigest")==digest(canonical(packet)))
                check(e.getJSONObject("terminalResult").getJSONObject("reply").text("completionId")==packet.getJSONObject("completion").text("completionId"))
            }
            val ack=obj("kind" to "completionProgressAck","protocol" to 2,"sessionId" to e.get("sessionId"),"engineId" to e.get("engineId"),"runId" to e.get("runId"),"revision" to e.get("revision"),"disposition" to disposition)
            callback!!.reply(StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(codec(ack)).apply {flip()})
        }
        override fun setMessageHandler(channel:String,handler:BinaryMessenger.BinaryMessageHandler?){if(handler==null)handlers.remove(channel)else handlers[channel]=handler}
        fun invoke(method:String,args:JSONObject):JSONObject {
            val request=StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method,codec(args))).apply {flip()};val replies=LinkedBlockingQueue<ByteBuffer>()
            handlers.getValue("com.fentanest.mysafetyreport/campaign_control_v2").onMessage(request){replies.add(it!!.apply {flip()})}
            val end=System.nanoTime()+TimeUnit.SECONDS.toNanos(10)
            while(System.nanoTime()<end){shadowOf(Looper.getMainLooper()).idle();replies.poll(5,TimeUnit.MILLISECONDS)?.let {return JSONObject(StandardMethodCodec.INSTANCE.decodeEnvelope(it) as Map<*,*>)}}
            error("actual channel reply timeout")
        }
    }
    private class World:AutoCloseable {
        val db=SQLiteDatabase.create(null);val ledger=CampaignLedger(db,uuid(),{1000L},{1000000L});val session=NativeCompletionSession.worker(uuid());val messenger=Messenger()
        val channel:CampaignControlChannel
        val notice:JSONObject
        init {
            CampaignControl.completionContext.set(session)
            channel=try{CampaignControlChannel(RuntimeEnvironment.getApplication(),messenger).also {it.ledgerForTest={ledger}}}finally{CampaignControl.completionContext.remove()}
            messenger.invoke("status",obj("protocol" to 2));bookkeeping();shadowOf(Looper.getMainLooper()).idle()
            notice=session.currentBinding()!!.put("protocol",2).put("producer","dartRoot").put("sessionId",session.sessionId).put("completionId",uuid()).put("ownerRevision",3L)
        }
        fun packet()=obj("outcome" to "not_eligible","completion" to obj("sessionId" to session.sessionId,"engineId" to session.engineId,"runId" to session.runId,"completionId" to notice.text("completionId"),"ownerRevision" to 3L,"control" to "closed"))
        fun bookkeeping(){val done=CompletableFuture<Unit>();session.submitBookkeeping {done.complete(Unit)};done.get(10,TimeUnit.SECONDS)}
        override fun close(){shadowOf(Looper.getMainLooper()).idle();channel.detach();session.serial.shutdown();session.serial.awaitTermination(5,TimeUnit.SECONDS);db.close()}
    }
    @Test fun rootAlreadyClosedSavedFinishPendingRealTailProgressThenCommittedResultSurvivesLoss()=World().use {w ->
        assertEquals("OwnedScopeClosed",w.messenger.invoke("finishOwnedScope",w.notice).text("disposition"));w.bookkeeping();shadowOf(Looper.getMainLooper()).idle()
        assertTrue(w.session.scopeClosed);assertTrue(w.session.root!!.closed);assertEquals(0,w.ledger.v2Count("request_stream"))
        w.messenger.events.clear();val before=w.session.completionProgressSnapshot().number("revision")
        val packet=w.packet();w.messenger.original=JSONObject(packet.toString());val starts=CountDownLatch(1);val begin=CountDownLatch(1);val tailStarts=CountDownLatch(1);val release=CountDownLatch(1)
        val first=CompletableFuture<String>();val next=CompletableFuture<JSONObject>();val calls=AtomicInteger()
        try {
            w.session.submit {starts.countDown();begin.await(10,TimeUnit.SECONDS);calls.incrementAndGet();try{w.session.workerFinish(packet);first.complete("unexpected success")}catch(e:ControlError){first.complete(e.code)}}
            assertTrue(starts.await(10,TimeUnit.SECONDS));w.session.submit {tailStarts.countDown();release.await(10,TimeUnit.SECONDS)};begin.countDown()
            assertEquals("CompletionPending",first.get(10,TimeUnit.SECONDS));assertTrue(tailStarts.await(10,TimeUnit.SECONDS));shadowOf(Looper.getMainLooper()).idle()
            assertTrue(w.messenger.events.isEmpty());assertEquals(before,w.session.completionProgressSnapshot().number("revision"))
            w.session.submit {calls.incrementAndGet();try{next.complete(w.session.workerFinish(JSONObject(packet.toString())))}catch(e:Throwable){next.completeExceptionally(e)}}
            w.messenger.mode="HANG";release.countDown();val droppedRpcReply=next.get(10,TimeUnit.SECONDS);w.bookkeeping();shadowOf(Looper.getMainLooper()).idle()
            val terminal=w.messenger.events.last {it.has("terminalResult")};val rev=terminal.number("revision")
            assertEquals(canonical(droppedRpcReply),canonical(terminal.getJSONObject("terminalResult").getJSONObject("reply")));assertTrue(w.session.completionProgressSnapshot().flag("resultDeliveryPending"))
            w.messenger.mode="Received";shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(250));assertTrue(w.session.completionProgressSnapshot().flag("resultDeliveryPending"))
            assertEquals(rev,w.messenger.events.last().number("revision"));assertEquals(2,calls.get())
            w.messenger.mode="ResultReceived";shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofMillis(1000));assertFalse(w.session.completionProgressSnapshot().flag("resultDeliveryPending"))
            assertEquals(rev,w.session.completionProgressSnapshot().number("terminalRevision"));assertEquals(2,calls.get())
            assertEquals(0,w.ledger.v2Count("request_stream"));assertEquals(0,w.ledger.v2Count("request_producer"))
        }finally {begin.countDown();release.countDown()}
    }
    @Test fun failedCompletionAttemptsAndTheirDequeuesGenerateNoProgressOrFinishTimer()=World().use {w ->
        val a=w.session.root!!;val b=w.ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject());val d=uuid()
        w.ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to b.text("capability"),"dbUuid" to d))
        val parent=w.ledger.v2.nativeRequest(a,"enterOrCoalesceDriver",obj("dbUuid" to d)).text("handle");w.ledger.v2.nativeRequest(a,"enterUnit",obj("handle" to parent))
        try{w.messenger.invoke("finishOwnedScope",w.notice);fail()}catch(e:FlutterException){assertEquals("CompletionPending",e.code)}
        w.bookkeeping();shadowOf(Looper.getMainLooper()).idle();w.messenger.events.clear();val rev=w.session.completionProgressSnapshot().number("revision")
        repeat(3) {
            val result=CompletableFuture<String>();w.session.submit {try{w.session.workerFinish(w.packet());result.complete("unexpected success")}catch(e:ControlError){result.complete(e.code)}}
            assertEquals("CompletionPending",result.get(10,TimeUnit.SECONDS));w.bookkeeping();shadowOf(Looper.getMainLooper()).idle()
        }
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(30))
        assertEquals(rev,w.session.completionProgressSnapshot().number("revision"));assertTrue(w.messenger.events.isEmpty());assertTrue(w.session.completionProgressSnapshot().isNull("terminalRevision"))
    }
    @Test fun firstPendingAttemptIsArmedBeforeActualOriginalResourceDecrease()=World().use {w ->
        val a=w.session.root!!;val boot=w.ledger.v2.nativeRequest(a,"beginBootstrap",JSONObject());val d=uuid()
        w.ledger.v2.nativeRequest(a,"bootstrapDbVerified",obj("capability" to boot.text("capability"),"dbUuid" to d))
        val parent=w.ledger.v2.nativeRequest(a,"enterOrCoalesceDriver",obj("dbUuid" to d)).text("handle")
        w.ledger.v2.nativeRequest(a,"enterUnit",obj("handle" to parent))
        try{w.messenger.invoke("finishOwnedScope",w.notice);fail()}catch(e:FlutterException){assertEquals("CompletionPending",e.code)}
        assertTrue(w.session.completionProgressSnapshot().flag("armed"));w.bookkeeping();shadowOf(Looper.getMainLooper()).idle();w.messenger.events.clear()
        val before=w.session.completionProgressSnapshot().number("revision")
        w.ledger.v2.nativeRequest(a,"end",obj("handle" to parent));shadowOf(Looper.getMainLooper()).idle()
        assertTrue(w.messenger.events.isNotEmpty());assertTrue(w.session.completionProgressSnapshot().number("revision")>before)
        assertEquals("OwnedScopeClosed",w.messenger.invoke("finishOwnedScope",JSONObject(w.notice.toString())).text("disposition"))
        assertEquals(0,w.ledger.v2Count("request_stream"))
    }
}
